import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'v2_protocol_framing.dart';

/// Maximum file/frame payload eligible for the small-frame slab tier (64 KB).
const int daphqSmallFramePayloadBytes = 64 * 1024;

/// Default Windows Winsock `SO_SNDBUF` target for bulk transfer data workers.
/// Windows defaults to a tiny 64 KB send buffer; raising `SO_SNDBUF` to 4 MB
/// avoids TCP window starvation on high-BDP 5GHz/Wi-Fi 6E/2.5GbE links while
/// leaving OS `SO_RCVBUF` auto-tuning (and all Android/Linux buffers) untouched.
const int daphqWindowsDataSendBufferBytes = 4 * 1024 * 1024;

/// Applies safe, OS-verified kernel socket tuning for bulk data-worker sockets.
///
/// - Always enables `TCP_NODELAY` (prevents 40–200 ms Nagle delayed-ACK stalls
///   on small-file bursts and final partial packets while 1–4 MB contiguous
///   writes still trigger full NIC TSO/GSO coalescing).
/// - On Windows ONLY, requests a larger `SO_SNDBUF` via Winsock `SOL_SOCKET`
///   (`0xFFFF`) / `SO_SNDBUF` (`0x1001`). Never overrides `SO_RCVBUF`, and
///   never touches Linux/Android `SO_SNDBUF`/`SO_RCVBUF` so kernel Dynamic
///   Right-Sizing (TCP auto-tuning) is never disabled or clamped to `rmem_max`.
void tuneTransferDataSocket(
  Socket socket, {
  int windowsSendBufferBytes = daphqWindowsDataSendBufferBytes,
}) {
  try {
    socket.setOption(SocketOption.tcpNoDelay, true);
  } catch (_) {}

  if (Platform.isWindows && windowsSendBufferBytes > 0) {
    try {
      const int winsockSolSocket = 0xFFFF;
      const int winsockSoSndBuf = 0x1001;
      socket.setRawOption(
        RawSocketOption.fromInt(
          winsockSolSocket,
          winsockSoSndBuf,
          windowsSendBufferBytes,
        ),
      );
    } catch (_) {}
  }
}

/// Flush-safe rotating frame buffer pool for a v2 sender worker (and optional
/// shared tiny-file prefetcher).
///
/// Guarantees that NO buffer handed to `Socket.add(...)` can ever be reused
/// until its owning flush finishes:
/// - `acquire(frameLen)` leases a buffer NOT in `activeBank` or `inflightBank`.
/// - `markQueued(buf)` moves a leased buffer into `activeBank` right after
///   `socket.add(sublistView(buf, 0, frameLen))`.
/// - `rotateToInflight()` moves `activeBank` into `inflightBank` right before
///   starting an async `socket.flush()`.
/// - `releaseInflight()` returns `inflightBank` to the free slabs ONLY AFTER
///   the in-flight `flush()` future completes.
/// - `releaseActive()` returns `activeBank` after a synchronous final flush.
/// - `discardLeased(buf)` returns a buffer whose read aborted before `add()`.
///
/// Uses two bounded slab tiers (`smallSlabBytes` for `<= 64 KB` files and
/// `largeSlabBytes` for bulk chunks) so tiny-file folders never allocate
/// 2–4 MB slabs per small file.
class SenderFrameBufferPool {
  SenderFrameBufferPool({
    required this.largeSlabBytes,
    this.smallSlabBytes = daphqSmallFramePayloadBytes + daphqFrameHeaderSize,
    this.maxSmallSlabs = 72,
    this.maxLargeSlabs = 8,
    ListQueue<Uint8List>? sharedSmallSlabs,
  }) : _freeSmall = sharedSmallSlabs ?? ListQueue<Uint8List>(),
       _ownsSmallSlabs = sharedSmallSlabs == null;

  final int largeSlabBytes;
  final int smallSlabBytes;
  final int maxSmallSlabs;
  final int maxLargeSlabs;

  final ListQueue<Uint8List> _freeSmall;
  final bool _ownsSmallSlabs;
  final ListQueue<Uint8List> _freeLarge = ListQueue<Uint8List>();
  final List<Uint8List> _activeBank = <Uint8List>[];
  final List<Uint8List> _inflightBank = <Uint8List>[];

  int _allocations = 0;
  int _reuses = 0;

  int get allocations => _allocations;
  int get reuses => _reuses;
  int get activeBankCount => _activeBank.length;
  int get inflightBankCount => _inflightBank.length;
  int get freeSmallCount => _freeSmall.length;
  int get freeLargeCount => _freeLarge.length;

  /// Acquires a buffer with capacity `>= minBytes` guaranteed disjoint from
  /// both `activeBank` and `inflightBank`.
  Uint8List acquire(int minBytes) {
    if (minBytes <= smallSlabBytes) {
      if (_freeSmall.isNotEmpty) {
        _reuses++;
        return _freeSmall.removeFirst();
      }
      _allocations++;
      return Uint8List(smallSlabBytes);
    }

    if (minBytes <= largeSlabBytes) {
      if (_freeLarge.isNotEmpty) {
        _reuses++;
        return _freeLarge.removeFirst();
      }
      _allocations++;
      return Uint8List(largeSlabBytes);
    }

    // Oversized frame outside standard slab tiers: allocate exact length and
    // do not retain permanently.
    _allocations++;
    return Uint8List(minBytes);
  }

  /// Marks [buffer] as queued into the socket's pending write queue.
  void markQueued(Uint8List buffer) {
    _activeBank.add(buffer);
  }

  /// Moves all queued buffers into the in-flight flush bank right before
  /// calling `socket.flush()`.
  void rotateToInflight() {
    if (_activeBank.isEmpty) return;
    _inflightBank.addAll(_activeBank);
    _activeBank.clear();
  }

  /// Returns all in-flight buffers to the free slabs strictly AFTER `flush()`
  /// has completed.
  void releaseInflight() {
    if (_inflightBank.isEmpty) return;
    for (final buf in _inflightBank) {
      _returnToFree(buf);
    }
    _inflightBank.clear();
  }

  /// Returns all active-bank buffers after a blocking final flush completes.
  void releaseActive() {
    if (_activeBank.isEmpty) return;
    for (final buf in _activeBank) {
      _returnToFree(buf);
    }
    _activeBank.clear();
  }

  /// Returns a buffer that was acquired but never queued to the socket (e.g.
  /// aborted before `socket.add`).
  void discardLeased(Uint8List buffer) {
    _returnToFree(buffer);
  }

  void _returnToFree(Uint8List buf) {
    if (buf.length == smallSlabBytes) {
      if (_freeSmall.length < maxSmallSlabs) {
        _freeSmall.addLast(buf);
      }
    } else if (buf.length == largeSlabBytes) {
      if (_freeLarge.length < maxLargeSlabs) {
        _freeLarge.addLast(buf);
      }
    }
  }

  /// Drops all pooled references owned by this worker so GC reclaims memory
  /// immediately after a transfer finishes or aborts.
  void clear() {
    if (_ownsSmallSlabs) {
      _freeSmall.clear();
    }
    _freeLarge.clear();
    _activeBank.clear();
    _inflightBank.clear();
  }
}

/// Bounded tiered payload buffer pool shared across v2 receiver workers.
///
/// Eliminates per-frame `Uint8List(payloadLen)` allocations when frames span
/// multiple TCP packets. Uses `ByteBuffer` identity tracking so releasing a
/// non-pooled slice (e.g. a contiguous `Socket.listen` fast-path view) is a
/// safe O(1) no-op, and buffers are strictly returned only after disk writes
/// complete or a session aborts.
class ReceiverPayloadBufferPool {
  static const List<int> _tierSizes = <int>[
    64 * 1024,
    512 * 1024,
    1024 * 1024,
    2 * 1024 * 1024,
    4 * 1024 * 1024,
  ];

  ReceiverPayloadBufferPool({
    this.maxPooledBytes = 16 * 1024 * 1024,
  }) : _freeByTier = List<ListQueue<Uint8List>>.generate(
         _tierSizes.length,
         (_) => ListQueue<Uint8List>(),
       );

  final int maxPooledBytes;
  final List<ListQueue<Uint8List>> _freeByTier;
  final Map<Uint8List, ({Uint8List backing, int tierIndex})> _checkedOut =
      Map<Uint8List, ({Uint8List backing, int tierIndex})>.identity();

  int _pooledBytes = 0;
  int _allocations = 0;
  int _reuses = 0;

  int get pooledBytes => _pooledBytes;
  int get checkedOutCount => _checkedOut.length;
  int get allocations => _allocations;
  int get reuses => _reuses;

  int _tierForSize(int size) {
    for (var i = 0; i < _tierSizes.length; i++) {
      if (size <= _tierSizes[i]) return i;
    }
    return -1;
  }

  /// Acquires a view of exact length [length] backed by a pooled tier buffer
  /// when [length] fits within the tiered slab ceiling (`<= 4 MB`).
  Uint8List acquire(int length) {
    final tier = _tierForSize(length);
    if (tier < 0) {
      _allocations++;
      return Uint8List(length);
    }

    final bucket = _freeByTier[tier];
    final Uint8List backing;
    if (bucket.isNotEmpty) {
      backing = bucket.removeFirst();
      _pooledBytes -= backing.length;
      _reuses++;
    } else {
      backing = Uint8List(_tierSizes[tier]);
      _allocations++;
    }
    final Uint8List view = backing.length == length
        ? backing
        : Uint8List.sublistView(backing, 0, length);
    _checkedOut[view] = (backing: backing, tierIndex: tier);
    return view;
  }

  /// Returns the backing buffer for [view] to the pool if [view] originated
  /// from [acquire]. Safe no-op for non-pooled buffers or duplicate releases.
  void release(Uint8List view) {
    final entry = _checkedOut.remove(view);
    if (entry == null) return;
    if (_pooledBytes + entry.backing.length <= maxPooledBytes) {
      _freeByTier[entry.tierIndex].addLast(entry.backing);
      _pooledBytes += entry.backing.length;
    }
  }

  /// Drops all cached and tracked references at session end/abort.
  void clear() {
    for (final bucket in _freeByTier) {
      bucket.clear();
    }
    _checkedOut.clear();
    _pooledBytes = 0;
  }
}

/// Adaptive receiver flow-control watermarks chosen by file-size density and
/// platform RAM budget.
class ReceiverWatermarks {
  const ReceiverWatermarks({
    required this.readerHighWaterMarkBytes,
    required this.readerLowWaterMarkBytes,
    required this.maxPendingWriteBytes,
    required this.outOfOrderFallbackBytes,
  });

  final int readerHighWaterMarkBytes;
  final int readerLowWaterMarkBytes;
  final int maxPendingWriteBytes;
  final int outOfOrderFallbackBytes;
}

/// Computes safe, file-density-aware stream counts, chunk sizes, and receiver
/// watermarks so tiny-file trees (`node_modules`) never experience runaway
/// buffering stalls while large multi-GB transfers saturate high-speed links.
class TransferTuningProfile {
  TransferTuningProfile._();

  /// Scales parallel stream count down for tiny transfers when
  /// [adaptiveStreamScaling] is enabled so a single small file skips 3 extra
  /// TCP/TLS handshakes, while capping general transfers at 4 streams.
  static int resolveSenderStreams({
    required int requestedStreams,
    required int totalSizeBytes,
    required int nonEmptyFileCount,
    required bool adaptiveStreamScaling,
  }) {
    final int clamped = requestedStreams.clamp(1, 4);
    if (!adaptiveStreamScaling || clamped <= 1) return clamped;
    if (totalSizeBytes <= 0) return 1;
    if (totalSizeBytes < 2 * 1024 * 1024 && nonEmptyFileCount <= 4) {
      return 1;
    }
    if (totalSizeBytes < 8 * 1024 * 1024 && nonEmptyFileCount <= 16) {
      return clamped > 2 ? 2 : clamped;
    }
    return clamped;
  }

  /// Picks an optimal v2 chunk size compatible with legacy v2/v3.0 peers
  /// (`daphqMaxFramePayloadBytes == 8 MB`).
  static int resolveSenderChunkSize({
    required int totalSizeBytes,
    required int nonEmptyFileCount,
    required bool isDesktop,
  }) {
    final int avgFileSize =
        nonEmptyFileCount > 0 ? totalSizeBytes ~/ nonEmptyFileCount : 0;
    if (isDesktop &&
        totalSizeBytes >= 256 * 1024 * 1024 &&
        avgFileSize >= 8 * 1024 * 1024) {
      return 4 * 1024 * 1024;
    }
    if (totalSizeBytes >= 32 * 1024 * 1024) {
      return 2 * 1024 * 1024;
    }
    return 1024 * 1024;
  }

  /// Selects receiver `BufferedSocketReader` and write-budget watermarks based
  /// on average file size and device class:
  /// - Tiny-file dense trees (`avg < 256 KB` or `>= 200` files with `avg < 1 MB`)
  ///   strictly preserve the tight v3.1.0 `4 MB / 2 MB` + `16 MB` budget to
  ///   prevent sender-ahead stalls on Android FUSE / Windows Defender.
  /// - Large bulk transfers (`avg >= 2 MB` and `total >= 32 MB`) scale up to
  ///   `8 MB / 4 MB` + `32 MB` on Desktop (`6 MB / 3 MB` + `24 MB` on Android)
  ///   to keep high-speed 5GHz / Wi-Fi 6 / multi-GbE pipes smoothly fed.
  static ReceiverWatermarks resolveReceiverWatermarks({
    required int totalExpectedBytes,
    required int nonEmptyFileCount,
    required bool isDesktop,
  }) {
    final int avgFileSize =
        nonEmptyFileCount > 0 ? totalExpectedBytes ~/ nonEmptyFileCount : 0;
    final bool isTinyDense = avgFileSize < 256 * 1024 ||
        (nonEmptyFileCount >= 200 && avgFileSize < 1024 * 1024);

    if (isTinyDense) {
      return const ReceiverWatermarks(
        readerHighWaterMarkBytes: 4 * 1024 * 1024,
        readerLowWaterMarkBytes: 2 * 1024 * 1024,
        maxPendingWriteBytes: 16 * 1024 * 1024,
        outOfOrderFallbackBytes: 2 * 1024 * 1024,
      );
    }

    final bool isLargeBulk =
        avgFileSize >= 2 * 1024 * 1024 && totalExpectedBytes >= 32 * 1024 * 1024;
    if (isLargeBulk) {
      if (isDesktop) {
        return const ReceiverWatermarks(
          readerHighWaterMarkBytes: 8 * 1024 * 1024,
          readerLowWaterMarkBytes: 4 * 1024 * 1024,
          maxPendingWriteBytes: 32 * 1024 * 1024,
          outOfOrderFallbackBytes: 4 * 1024 * 1024,
        );
      }
      return const ReceiverWatermarks(
        readerHighWaterMarkBytes: 6 * 1024 * 1024,
        readerLowWaterMarkBytes: 3 * 1024 * 1024,
        maxPendingWriteBytes: 24 * 1024 * 1024,
        outOfOrderFallbackBytes: 3 * 1024 * 1024,
      );
    }

    return const ReceiverWatermarks(
      readerHighWaterMarkBytes: 4 * 1024 * 1024,
      readerLowWaterMarkBytes: 2 * 1024 * 1024,
      maxPendingWriteBytes: 16 * 1024 * 1024,
      outOfOrderFallbackBytes: 2 * 1024 * 1024,
    );
  }
}
