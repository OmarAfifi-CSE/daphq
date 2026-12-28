import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:storage_space/storage_space.dart';

import '../core/app_constants.dart';
import '../fabric/smart_link_evaluator.dart';
import '../models/transfer_model.dart';
import '../security/device_identity_service.dart';
import 'transfer_buffer_pool.dart';
import 'transfer_resume_store.dart';
import 'v2_protocol_framing.dart';

export '../models/transfer_model.dart' show TransferPhase;
export 'v2_protocol_framing.dart' show TransferAuthRequest;

class _V2FileTarget {
  final String partialPath;
  final String targetPath;
  final int targetSize;
  final String? fingerprint;
  final int initialVerifiedOffset;
  final bool alreadyFinalizedOnDisk;
  final int resumeMinFileBytes;
  final int resumeMinSavedBytes;
  final void Function(String path) onPartialCreated;
  final void Function(String path) onPartialFinalized;
  final Future<void> Function(String dirPath) ensureParentDir;
  final void Function(int bytes)? onBytesWritten;
  final void Function(Uint8List payload)? onPayloadConsumed;
  final void Function()? onPumpStarted;
  final void Function()? onPumpFinished;
  final bool Function()? shouldFallbackOutOfOrder;
  final void Function(Object error)? onWriteError;

  int bytesReceived = 0;
  int _writtenBytes = 0;
  final List<({int start, int end})> _writtenRanges = <({int start, int end})>[];
  final List<({int start, int end})> _diskWrittenRanges =
      <({int start, int end})>[];
  final V2OrderedChunkCoalescer _coalescer = V2OrderedChunkCoalescer();
  RandomAccessFile? _raf;
  int? _lastWriteCursor;
  bool _isPumping = false;
  bool _hasNewInput = false;
  Completer<void>? _pumpCompleter;
  Object? _writeError;
  bool _dirEnsured = false;
  bool _partialTouched = false;
  bool _finalized = false;
  bool _aborted = false;

  void markAborted() {
    _aborted = true;
  }

  /// Contiguous byte prefix `[0 .. end)` durably written to `_raf` on disk.
  int get flushedContiguousEnd =>
      _diskWrittenRanges.isNotEmpty && _diskWrittenRanges.first.start == 0
          ? _diskWrittenRanges.first.end
          : 0;

  _V2FileTarget({
    required this.partialPath,
    required this.targetPath,
    required this.targetSize,
    this.fingerprint,
    this.initialVerifiedOffset = 0,
    this.alreadyFinalizedOnDisk = false,
    this.resumeMinFileBytes = daphqResumeMinFileBytes,
    this.resumeMinSavedBytes = daphqResumeMinSavedBytes,
    required this.onPartialCreated,
    required this.onPartialFinalized,
    required this.ensureParentDir,
    this.onBytesWritten,
    this.onPayloadConsumed,
    this.onPumpStarted,
    this.onPumpFinished,
    this.shouldFallbackOutOfOrder,
    this.onWriteError,
  }) {
    if (alreadyFinalizedOnDisk && targetSize > 0) {
      bytesReceived = targetSize;
      _writtenBytes = targetSize;
      _writtenRanges.add((start: 0, end: targetSize));
      _diskWrittenRanges.add((start: 0, end: targetSize));
      _coalescer.seedFlushedPrefix(targetSize);
      _finalized = true;
    } else if (initialVerifiedOffset > 0 && initialVerifiedOffset < targetSize) {
      bytesReceived = initialVerifiedOffset;
      _writtenBytes = initialVerifiedOffset;
      _writtenRanges.add((start: 0, end: initialVerifiedOffset));
      _diskWrittenRanges.add((start: 0, end: initialVerifiedOffset));
      _coalescer.seedFlushedPrefix(initialVerifiedOffset);
      _partialTouched = true;
      onPartialCreated(partialPath);
    }
  }

  bool get _isAllBytesRecorded =>
      bytesReceived == targetSize &&
      _writtenRanges.length == 1 &&
      _writtenRanges.first.start == 0 &&
      _writtenRanges.first.end == targetSize;

  static void _insertAndMergeRange(
    List<({int start, int end})> ranges,
    int start,
    int length, {
    required bool rejectOverlap,
  }) {
    final int end = start + length;
    int insertIdx = 0;
    while (insertIdx < ranges.length && ranges[insertIdx].start < start) {
      insertIdx++;
    }
    if (rejectOverlap) {
      if (insertIdx > 0 && ranges[insertIdx - 1].end > start) {
        throw const FormatException('Overlapping or duplicate chunk range');
      }
      if (insertIdx < ranges.length && ranges[insertIdx].start < end) {
        throw const FormatException('Overlapping or duplicate chunk range');
      }
    }

    int mergedStart = start;
    int mergedEnd = end;
    if (insertIdx > 0 && ranges[insertIdx - 1].end >= start) {
      mergedStart = ranges[insertIdx - 1].start;
      if (ranges[insertIdx - 1].end > mergedEnd) {
        mergedEnd = ranges[insertIdx - 1].end;
      }
      ranges.removeAt(insertIdx - 1);
      insertIdx--;
    }
    while (insertIdx < ranges.length && ranges[insertIdx].start <= mergedEnd) {
      if (ranges[insertIdx].end > mergedEnd) {
        mergedEnd = ranges[insertIdx].end;
      }
      ranges.removeAt(insertIdx);
    }
    ranges.insert(insertIdx, (start: mergedStart, end: mergedEnd));
  }

  void _recordRangeAndMerge(int start, int length) {
    _insertAndMergeRange(_writtenRanges, start, length, rejectOverlap: true);
    bytesReceived += length;
  }

  void _recordDiskWrittenRange(int start, int length) {
    if (length <= 0) return;
    _insertAndMergeRange(_diskWrittenRanges, start, length, rejectOverlap: false);
  }

  void validateAndRecordChunk(int offset, int length) {
    if (_aborted || _finalized || length == 0) return;
    if (_writeError != null) {
      throw _writeError!;
    }
    if (offset < 0 || offset + length > targetSize) {
      throw const FormatException('Chunk out of file bounds');
    }
    _recordRangeAndMerge(offset, length);
    if (bytesReceived > targetSize) {
      throw const FormatException('Received bytes exceed declared file size');
    }
  }

  void enqueueValidatedChunk(int offset, Uint8List data) {
    if (_aborted || _finalized || data.isEmpty) {
      onPayloadConsumed?.call(data);
      return;
    }
    if (_writeError != null) {
      onPayloadConsumed?.call(data);
      throw _writeError!;
    }
    _coalescer.enqueue(offset, data, onReplaced: onPayloadConsumed);
    _hasNewInput = true;
    _scheduleWritePump();
  }

  void _scheduleWritePump() {
    if (_isPumping || _aborted || _finalized) return;
    _isPumping = true;
    onPumpStarted?.call();
    final completer = Completer<void>();
    _pumpCompleter = completer;
    unawaited(_drainWrites(completer));
  }

  Future<void> _drainWrites(Completer<void> completer) async {
    try {
      while (!_aborted && !_finalized) {
        _hasNewInput = false;
        final bool allArrived = _isAllBytesRecorded;
        final batch = _coalescer.takeNextPartsList(
          allowOutOfOrderFallback:
              allArrived || (shouldFallbackOutOfOrder?.call() ?? false),
        );
        if (batch == null) {
          if (allArrived && _coalescer.isEmpty && _writtenBytes == targetSize) {
            if (_raf != null) {
              await _raf!.close();
              _raf = null;
              if (_aborted) break;
              await File(partialPath).rename(targetPath);
              await TransferResumeStore.deleteManifestOnly(partialPath);
              _finalized = true;
              onPartialFinalized(partialPath);
            }
            break;
          }
          break;
        }

        try {
          if (!_dirEnsured) {
            await ensureParentDir(p.dirname(targetPath));
            _dirEnsured = true;
          }
          if (_aborted) break;

          // Fast path for tiny files (<= 64 KB) whose complete payload is already
          // in memory in one contiguous batch: write directly to targetPath
          // without creating + renaming a .daphq-partial temp file (eliminates
          // Android FUSE/MediaProvider rename overhead on huge node_modules trees
          // while keeping atomic .daphq-partial -> rename for all files > 64 KB).
          if (_raf == null &&
              initialVerifiedOffset == 0 &&
              targetSize <= 64 * 1024 &&
              batch.offset == 0 &&
              batch.totalBytes == targetSize &&
              _isAllBytesRecorded &&
              _coalescer.isEmpty) {
            final Uint8List fullBytes;
            if (batch.parts.length == 1) {
              fullBytes = batch.parts.first;
            } else {
              final builder = BytesBuilder(copy: false);
              for (final part in batch.parts) {
                builder.add(part);
              }
              fullBytes = builder.takeBytes();
            }
            await File(targetPath).writeAsBytes(fullBytes, flush: false);
            _writtenBytes += batch.totalBytes;
            _recordDiskWrittenRange(batch.offset, batch.totalBytes);
            _lastWriteCursor = batch.offset + batch.totalBytes;
            _finalized = true;
            onBytesWritten?.call(batch.totalBytes);
            break;
          }

          if (_raf == null) {
            _partialTouched = true;
            onPartialCreated(partialPath);
            if (initialVerifiedOffset > 0) {
              // Guard against TOCTOU deletion/truncation between READY validation
              // and first chunk write so we never leave a zero-filled prefix.
              final pf = File(partialPath);
              if (!await pf.exists()) {
                throw FileSystemException(
                  'Partial file missing during resume',
                  partialPath,
                );
              }
              // Preserve verified prefix [0..initialVerifiedOffset) on disk
              // using FileMode.append (read-write without truncate) and strip
              // any uncommitted tail bytes past initialVerifiedOffset.
              _raf = await pf.open(mode: FileMode.append);
              final existingLen = await _raf!.length();
              if (existingLen < initialVerifiedOffset) {
                throw FileSystemException(
                  'Partial file truncated during resume',
                  partialPath,
                );
              }
              if (existingLen > initialVerifiedOffset) {
                await _raf!.truncate(initialVerifiedOffset);
              }
              _lastWriteCursor = null;
            } else {
              await TransferResumeStore.deleteManifestOnly(partialPath);
              _raf = await File(partialPath).open(mode: FileMode.write);
              _lastWriteCursor = 0;
            }
          }
          if (_aborted) break;
          if (_lastWriteCursor != batch.offset) {
            await _raf!.setPosition(batch.offset);
          }
          int partCursor = batch.offset;
          for (final part in batch.parts) {
            if (_aborted) break;
            await _raf!.writeFrom(part);
            _recordDiskWrittenRange(partCursor, part.length);
            partCursor += part.length;
          }
          if (_aborted) break;
          _writtenBytes += batch.totalBytes;
          _lastWriteCursor = batch.offset + batch.totalBytes;
          onBytesWritten?.call(batch.totalBytes);

          // Finalize immediately in the same pass when all bytes have arrived,
          // without calling RandomAccessFile.flush() (POSIX fsync) per file,
          // which otherwise throttles multi-thousand tiny-file trees to <1 MB/s
          // on Android flash storage. Atomic .daphq-partial -> rename is preserved.
          if (_isAllBytesRecorded &&
              _coalescer.isEmpty &&
              _writtenBytes == targetSize &&
              _raf != null) {
            await _raf!.close();
            _raf = null;
            if (_aborted) break;
            await File(partialPath).rename(targetPath);
            await TransferResumeStore.deleteManifestOnly(partialPath);
            _finalized = true;
            onPartialFinalized(partialPath);
            break;
          }
        } finally {
          if (onPayloadConsumed != null) {
            for (final part in batch.parts) {
              onPayloadConsumed!(part);
            }
          }
        }
      }
    } catch (e) {
      _writeError ??= e;
      onWriteError?.call(e);
    } finally {
      _isPumping = false;
      onPumpFinished?.call();
      if (!completer.isCompleted) {
        completer.complete();
      }
      if (_hasNewInput &&
          !_aborted &&
          !_finalized &&
          _writeError == null &&
          !_coalescer.isEmpty) {
        _scheduleWritePump();
      }
    }
  }

  Future<void> awaitPendingWrites() async {
    while (true) {
      final pending = _pumpCompleter;
      if (pending != null) {
        await pending.future;
      }
      if (_writeError != null) {
        throw _writeError!;
      }
      if (!_isPumping && _coalescer.isEmpty) {
        break;
      }
      if (!_isPumping && !_coalescer.isEmpty && !_aborted && !_finalized) {
        _scheduleWritePump();
      } else {
        break;
      }
    }
    if (_writeError != null) {
      throw _writeError!;
    }
  }

  Future<void> abortAndCleanup({bool retainForResume = false}) async {
    _aborted = true;
    final bufferedBytes = _coalescer.pendingBytes;
    _coalescer.clear(onDiscard: onPayloadConsumed);
    if (bufferedBytes > 0) {
      onBytesWritten?.call(bufferedBytes);
    }
    try {
      await _pumpCompleter?.future;
    } catch (_) {}
    try {
      await _raf?.close();
    } catch (_) {}
    _raf = null;
    if (!_finalized && (_partialTouched || _dirEnsured)) {
      final int verifiedPrefix = flushedContiguousEnd;
      final bool canRetain =
          retainForResume &&
          fingerprint != null &&
          fingerprint!.isNotEmpty &&
          targetSize >= resumeMinFileBytes &&
          verifiedPrefix >= resumeMinSavedBytes &&
          verifiedPrefix < targetSize;
      if (canRetain) {
        final saved = await TransferResumeStore.writeManifestAtomic(
          partialPath: partialPath,
          fingerprint: fingerprint!,
          targetSize: targetSize,
          verifiedOffset: verifiedPrefix,
        );
        if (saved) {
          onPartialFinalized(partialPath);
          return;
        }
      }
      await TransferResumeStore.deletePartialAndManifest(partialPath);
      onPartialFinalized(partialPath);
    }
  }
}

class _V2ReceiveSession {
  static const int maxActiveFilePumps = 16;

  final String sessionId;
  final String? expectedPeerIp;
  final String? expectedDataToken;
  final int expectedStreams;
  final List<_V2FileTarget> fileTargets;
  final int totalExpectedBytes;
  final ReceiverWatermarks watermarks;
  final ReceiverPayloadBufferPool bufferPool;
  final Duration chunkTimeout;
  final bool Function() isCancelled;
  final void Function(int bytesDelta, String activeFileName) onProgress;

  final Completer<void> _allWorkersDone = Completer<void>();
  final List<Socket> _workerSockets = <Socket>[];
  final List<Completer<void>> _budgetWaiters = <Completer<void>>[];
  final Set<_V2FileTarget> _touchedTargets = <_V2FileTarget>{};
  ServerSocket? fastDataServer;
  StreamSubscription<Socket>? fastDataSub;
  Future<void>? _abortFuture;
  bool _abortRetainedForResume = false;
  int _pendingWriteBytes = 0;
  int _activeFilePumps = 0;
  int _progressTick = 0;
  int _completedWorkers = 0;
  int _connectedWorkers = 0;
  int receivedBytes = 0;
  bool aborted = false;
  bool completedCleanly = false;
  Object? _firstWorkerError;

  bool get shouldFallbackOutOfOrder =>
      _pendingWriteBytes >= watermarks.outOfOrderFallbackBytes;

  _V2ReceiveSession({
    required this.sessionId,
    this.expectedPeerIp,
    this.expectedDataToken,
    required this.expectedStreams,
    required this.fileTargets,
    required this.totalExpectedBytes,
    required this.watermarks,
    required this.bufferPool,
    required this.chunkTimeout,
    required this.isCancelled,
    required this.onProgress,
    int initialReceivedBytes = 0,
  }) : receivedBytes = initialReceivedBytes {
    // Keep _allWorkersDone observed so abort() never leaks an uncaught Zone error
    // if triggered before awaitWorkers() or during catch-block cleanup.
    _allWorkersDone.future.catchError((_) {});
    for (final target in fileTargets) {
      if (target.initialVerifiedOffset > 0 && !target.alreadyFinalizedOnDisk) {
        _touchedTargets.add(target);
      }
    }
  }

  bool get _hasWriteBudget =>
      _pendingWriteBytes < watermarks.maxPendingWriteBytes &&
      _activeFilePumps < maxActiveFilePumps;

  void _wakeBudgetWaitersIfReady() {
    if (_hasWriteBudget && _budgetWaiters.isNotEmpty) {
      for (final waiter in _budgetWaiters.toList()) {
        if (!waiter.isCompleted) waiter.complete();
      }
      _budgetWaiters.clear();
    }
  }

  Future<void> _reserveWriteBudget(int deltaBytes) async {
    while (!aborted && _firstWorkerError == null && !_hasWriteBudget) {
      final waiter = Completer<void>();
      _budgetWaiters.add(waiter);
      await waiter.future;
    }
    if (aborted || _firstWorkerError != null) return;
    _pendingWriteBytes += deltaBytes;
  }

  int get progressTick => _progressTick;

  void recordProgressTick() {
    _progressTick++;
  }

  void releaseWriteBudget(int deltaBytes) {
    _pendingWriteBytes = (_pendingWriteBytes - deltaBytes).clamp(0, 1 << 30);
    _progressTick++;
    _wakeBudgetWaitersIfReady();
  }

  void onPumpStarted() {
    _activeFilePumps++;
  }

  void onPumpFinished() {
    _activeFilePumps = (_activeFilePumps - 1).clamp(0, 1 << 30);
    _progressTick++;
    _wakeBudgetWaitersIfReady();
  }

  Object? get firstWorkerError => _firstWorkerError;

  void notifyWriteError(Object error) {
    _firstWorkerError ??= error;
    for (final waiter in _budgetWaiters.toList()) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _budgetWaiters.clear();
    if (!_allWorkersDone.isCompleted) {
      _allWorkersDone.completeError(error);
    }
  }

  Future<void> closeFastDataServer() async {
    final sub = fastDataSub;
    fastDataSub = null;
    final srv = fastDataServer;
    fastDataServer = null;
    try {
      await sub?.cancel();
    } catch (_) {}
    try {
      await srv?.close();
    } catch (_) {}
  }

  Future<void> runWorkerConnection({
    required Socket socket,
    required BufferedSocketReader reader,
  }) async {
    suppressUnhandledSocketDone(socket);
    if (aborted || isCancelled()) {
      await reader.cancel();
      socket.destroy();
      return;
    }
    _connectedWorkers++;
    _workerSockets.add(socket);
    reader.updateWatermarks(
      highWaterMarkBytes: watermarks.readerHighWaterMarkBytes,
      lowWaterMarkBytes: watermarks.readerLowWaterMarkBytes,
    );

    try {
      await consumeV2WorkerFrames(
        reader: reader,
        chunkTimeout: chunkTimeout,
        isCancelled: () => aborted || isCancelled(),
        bufferPool: bufferPool,
        onChunk: (int fileIndex, int offset, Uint8List payload) {
          if (aborted || isCancelled()) {
            bufferPool.release(payload);
            return null;
          }
          if (fileIndex < 0 || fileIndex >= fileTargets.length) {
            bufferPool.release(payload);
            throw const FormatException('Invalid fileIndex in frame');
          }
          final target = fileTargets[fileIndex];
          _touchedTargets.add(target);
          try {
            target.validateAndRecordChunk(offset, payload.length);
          } catch (_) {
            bufferPool.release(payload);
            rethrow;
          }
          receivedBytes += payload.length;
          if (!aborted && _firstWorkerError == null && _hasWriteBudget) {
            _pendingWriteBytes += payload.length;
            target.enqueueValidatedChunk(offset, payload);
            onProgress(payload.length, p.basename(target.targetPath));
            return null;
          }
          return () async {
            await _reserveWriteBudget(payload.length);
            if (aborted || _firstWorkerError != null) {
              bufferPool.release(payload);
              if (_firstWorkerError != null) throw _firstWorkerError!;
              return;
            }
            target.enqueueValidatedChunk(offset, payload);
            onProgress(payload.length, p.basename(target.targetPath));
          }();
        },
      );
    } catch (e) {
      notifyWriteError(e);
    } finally {
      await reader.cancel();
      try {
        await socket.close();
      } catch (_) {
        socket.destroy();
      }
      _workerSockets.remove(socket);
      _completedWorkers++;
      if (!aborted &&
          !isCancelled() &&
          _firstWorkerError == null &&
          _completedWorkers >= expectedStreams &&
          !_allWorkersDone.isCompleted) {
        _allWorkersDone.complete();
      }
    }
  }

  Future<void> awaitWorkers({required Duration idleConnectTimeout}) async {
    // Guard against workers never connecting or partial worker set stalling after READY
    Timer? connectWatchdog;
    if (_connectedWorkers < expectedStreams) {
      connectWatchdog = Timer(idleConnectTimeout, () {
        if (_connectedWorkers < expectedStreams && !_allWorkersDone.isCompleted) {
          _allWorkersDone.completeError(
            TimeoutException(
              'Missing data workers ($_connectedWorkers/$expectedStreams connected)',
            ),
          );
        }
      });
    }
    try {
      await _allWorkersDone.future;
    } finally {
      connectWatchdog?.cancel();
      await closeFastDataServer();
    }
  }

  Future<void> finalizeAndVerify() async {
    try {
      for (final target in fileTargets) {
        if (target.targetSize == 0) continue;
        await target.awaitPendingWrites();
        if (!target._finalized) {
          throw 'Transfer incomplete for ${p.basename(target.targetPath)}';
        }
      }
      if (receivedBytes < totalExpectedBytes) {
        throw 'Incomplete multi-stream payload ($receivedBytes / $totalExpectedBytes)';
      }
      completedCleanly = true;
    } finally {
      bufferPool.clear();
    }
  }

  bool get abortedForResume => _abortRetainedForResume;

  Future<void> abort({bool retainForResume = false}) {
    final existing = _abortFuture;
    if (existing != null) {
      if (!retainForResume && _abortRetainedForResume) {
        _abortRetainedForResume = false;
        final cleanup = existing.then((_) async {
          for (final target in _touchedTargets.toList(growable: false)) {
            if (!target._finalized) {
              await TransferResumeStore.deletePartialAndManifest(
                target.partialPath,
              );
            }
          }
        });
        _abortFuture = cleanup;
        return cleanup;
      }
      return existing;
    }

    // Mark aborted, reject _allWorkersDone, wake budget waiters, and destroy
    // worker sockets synchronously before any await so awaitWorkers() can
    // never race with worker teardown and complete as success ("Finishing up...").
    aborted = true;
    _abortRetainedForResume = retainForResume;
    if (!_allWorkersDone.isCompleted) {
      _allWorkersDone.completeError(
        retainForResume
            ? const SocketException('Connection interrupted during transfer')
            : 'Transfer Cancelled',
      );
    }
    for (final waiter in _budgetWaiters.toList()) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _budgetWaiters.clear();
    for (final ws in _workerSockets.toList()) {
      try {
        ws.destroy();
      } catch (_) {}
    }
    _workerSockets.clear();
    for (final target in _touchedTargets) {
      target.markAborted();
    }

    final future = () async {
      await closeFastDataServer();
      final touched = _touchedTargets.toList(growable: false);
      for (final target in touched) {
        await target.abortAndCleanup(retainForResume: retainForResume);
      }
      bufferPool.clear();
    }();
    _abortFuture = future;
    return future;
  }
}

/// Handles the receiver side of the file transfer protocol.
///
/// Binds a plain TCP or TLS 1.3 server (or connects outbound in Reverse-Connect
/// mode), accepts incoming connections, validates metadata & peer trust/SAS,
/// authorizes, and writes incoming streams atomically via `.daphq-partial`.
class ReceiverController {
  static int _fallbackNameCounter = 0;

  ServerSocket? _plainServer;
  SecureServerSocket? _secureServer;
  Socket? _activeClient;
  Socket? _closingRejectionSocket;
  Future<void> _pendingRejectionFuture = Future<void>.value();
  Socket? _closingFinalAckSocket;
  BufferedSocketReader? _closingFinalAckReader;
  Future<void> _pendingFinalAckFuture = Future<void>.value();
  bool _hasPendingFinalAck = false;
  int _finalAckSeq = 0;

  Future<void> waitForPendingRejection() => _pendingRejectionFuture;
  bool get hasPendingFinalAck => _hasPendingFinalAck;
  Future<void> waitForPendingFinalAck() => _pendingFinalAckFuture;

  /// Releases any deferred final-ACK socket/reader immediately (e.g. on
  /// explicit server stop or before tearing down an superseded Direct session).
  Future<void> abortPendingFinalAck() async {
    _finalAckSeq++;
    final pendingSocket = _closingFinalAckSocket;
    final pendingReader = _closingFinalAckReader;
    _closingFinalAckSocket = null;
    _closingFinalAckReader = null;
    _hasPendingFinalAck = false;
    try {
      await pendingReader?.cancel();
    } catch (_) {}
    try {
      pendingSocket?.destroy();
    } catch (_) {}
  }
  BufferedSocketReader? _activeClientReader;
  IOSink? _activeSink;
  String? _activePartialPath;
  final Set<String> _activePartialPaths = <String>{};
  _V2ReceiveSession? _activeV2Session;
  bool _hasActiveTransfer = false;
  bool get hasActiveTransfer => _hasActiveTransfer;
  bool? _activeTransferIsPrivateDirect;
  bool? get activeTransferIsPrivateDirect => _activeTransferIsPrivateDirect;
  void Function()? _activeAuthDismissCallback;
  bool _isCancelled = false;
  String? _cancelReason;
  bool _isActiveTransferCancelled = false;
  bool get isActiveTransferCancelled => _isActiveTransferCancelled || _isCancelled;
  String? _activeTransferCancelReason;
  String? _currentSenderDeviceName;
  Map<String, dynamic>? lastReceivedMetadata;

  TransferPhase currentPhase = TransferPhase.idle;

  /// Returns true when the server socket is actively bound to `0.0.0.0`,
  /// which automatically listens across newly added or switched IPv4 links.
  bool get isListeningOnAnyIpv4 {
    final secure = _secureServer;
    if (secure != null) return secure.address == InternetAddress.anyIPv4;
    final plain = _plainServer;
    if (plain != null) return plain.address == InternetAddress.anyIPv4;
    return false;
  }

  /// Starts listening for incoming transfers over TCP or TLS (`tlsContext != null`).
  Future<void> startReceiver({
    required String saveDirectory,
    required String deviceName,
    required Function(TransferModel) onUpdate,
    Future<bool> Function(
      String senderIp,
      String senderDeviceName,
      int fileCount,
      double totalSizeMB,
    )?
    onRequestAuth,
    required void Function() onDone,
    void Function()? onAuthDismissed,
    int port = AppConstants.transferPort,
    void Function(int boundPort)? onListening,
    Future<int?> Function()? freeBytesProvider,
    SecurityContext? tlsContext,
    DeviceIdentity? localIdentity,
    Future<bool> Function(TransferAuthRequest request)? onRequestAuthV2,
    Future<Map<String, dynamic>> Function(DirectControlRequest request)?
        onDirectControlRequest,
    int? Function()? directFrequencyProvider,
    Future<int?> Function()? resolveDirectFrequency,
    bool Function()? isPrivateDirectLinkProvider,
    bool Function(String peerIp)? isPrivateDirectLinkForPeer,
    void Function(int frequencyMhz)? onPeerReportedFrequency,
    bool Function()? isBusyProvider,
    int maxParallelStreams = 4,
    int resumeMinFileBytes = daphqResumeMinFileBytes,
    int resumeMinSavedBytes = daphqResumeMinSavedBytes,
    Duration resumeTtl = daphqResumeDefaultTtl,
  }) async {
    _isCancelled = false;
    _cancelReason = null;
    currentPhase = TransferPhase.idle;
    final Set<String> createdDirs = {};

    try {
      await _closeServers();
      if (_plainServer != null || _secureServer != null) {
        await Future.delayed(const Duration(milliseconds: 200));
      }

      late final ({ServerSocket? plain, SecureServerSocket? secure}) bound;
      try {
        bound = await bindTransferServer(
          port: port,
          fallbackPorts: port == AppConstants.transferPort
              ? AppConstants.transferFallbackPorts
              : const <int>[],
          retryDelay: const Duration(seconds: 1),
          maxAttempts: 5,
          isCancelled: () => _isCancelled,
          tlsContext: tlsContext,
          onAttempt: (attempt, total) {
            onUpdate(
              TransferModel(
                status: "Initializing Server (Attempt $attempt/$total)...",
                phase: TransferPhase.idle,
              ),
            );
          },
        );
      } catch (lastError) {
        if (!_isCancelled) {
          throw "Could not bind server. Please check your network or Hotspot.\n\nTip: Try turning your Hotspot off and on again to reset the connection. (${lastError is SocketException ? lastError.message : lastError})";
        }
        return;
      }

      _plainServer = bound.plain;
      _secureServer = bound.secure;
      final int? boundPort = _secureServer?.port ?? _plainServer?.port;
      if ((_plainServer == null && _secureServer == null) || _isCancelled) {
        return;
      }

      onListening?.call(boundPort!);
      unawaited(
        TransferResumeStore.pruneExpired(
          saveDirectory,
          ttl: resumeTtl,
          isActivePartial: _activePartialPaths.contains,
        ),
      );
      currentPhase = TransferPhase.idle;
      onUpdate(
        TransferModel(
          status: "",
          phase: TransferPhase.idle,
        ),
      );

      final Stream<Socket> rawAcceptStream = _secureServer ?? _plainServer!;
      final Stream<Socket> acceptStream = rawAcceptStream.handleError((_) {});
      await for (final Socket client in acceptStream) {
        unawaited(
          _dispatchAcceptedSocket(
            client: client,
            saveDirectory: saveDirectory,
            deviceName: deviceName,
            createdDirs: createdDirs,
            onUpdate: onUpdate,
            onRequestAuth: onRequestAuth,
            onRequestAuthV2: onRequestAuthV2,
            onDirectControlRequest: onDirectControlRequest,
            onAuthDismissed: onAuthDismissed,
            freeBytesProvider: freeBytesProvider,
            localIdentity: localIdentity,
            isTlsConnection: tlsContext != null,
            directFrequencyProvider: directFrequencyProvider,
            resolveDirectFrequency: resolveDirectFrequency,
            isPrivateDirectLinkProvider: isPrivateDirectLinkProvider,
            isPrivateDirectLinkForPeer: isPrivateDirectLinkForPeer,
            onPeerReportedFrequency: onPeerReportedFrequency,
            isBusyProvider: isBusyProvider,
            maxParallelStreams: maxParallelStreams,
            resumeMinFileBytes: resumeMinFileBytes,
            resumeMinSavedBytes: resumeMinSavedBytes,
            resumeTtl: resumeTtl,
          ),
        );
      }
    } on PathAccessException {
      currentPhase = TransferPhase.failed;
      onUpdate(
        TransferModel(
          status: "Error: Permission Denied",
          phase: TransferPhase.failed,
        ),
      );
    } catch (e) {
      _handleOuterReceiverError(e, onUpdate);
    } finally {
      _activeAuthDismissCallback?.call();
      _activeAuthDismissCallback = null;
      _activeClient = null;
      _activeClientReader = null;
      _activeSink = null;
      _hasActiveTransfer = false;
      _activeTransferIsPrivateDirect = null;
      _isCancelled = false;
      onDone();
    }
  }

  /// Reverse-Connect mode: Windows receiver dials outbound TCP/TLS to an Android sender
  /// avoiding Windows Defender Public-profile inbound firewall blocks without Admin rights.
  Future<void> acceptReverseTransfer({
    required String senderIp,
    required int port,
    required String saveDirectory,
    required String deviceName,
    required Function(TransferModel) onUpdate,
    Future<bool> Function(
      String senderIp,
      String senderDeviceName,
      int fileCount,
      double totalSizeMB,
    )?
    onRequestAuth,
    Future<bool> Function(TransferAuthRequest request)? onRequestAuthV2,
    void Function()? onAuthDismissed,
    bool useTls = false,
    String? expectedSenderFingerprint,
    String? reverseAuthToken,
    DeviceIdentity? localIdentity,
    Future<int?> Function()? freeBytesProvider,
    int? directFrequencyMhz,
    bool isPrivateDirectLink = false,
    void Function(int frequencyMhz)? onPeerReportedFrequency,
    bool Function()? isAborted,
    Future<void>? abortSignal,
    bool Function()? isBusyProvider,
    int maxParallelStreams = 4,
    int resumeMinFileBytes = daphqResumeMinFileBytes,
    int resumeMinSavedBytes = daphqResumeMinSavedBytes,
    Duration resumeTtl = daphqResumeDefaultTtl,
    void Function()? onDone,
  }) async {
    if (_hasActiveTransfer ||
        _activeClient != null ||
        _activeSink != null ||
        (isAborted?.call() ?? false) ||
        (isBusyProvider?.call() ?? false)) {
      return;
    }
    _isCancelled = false;
    _cancelReason = null;
    _isActiveTransferCancelled = false;
    _activeTransferCancelReason = null;
    final Set<String> createdDirs = <String>{};

    Socket? controlSocket;
    BufferedSocketReader? reader;
    bool ownsActiveSlot = false;
    bool bailedBecauseBusy = false;
    bool abortedLocally = false;
    bool finished = false;
    bool isAbortedNow() =>
        _isCancelled ||
        _isActiveTransferCancelled ||
        abortedLocally ||
        (isAborted?.call() ?? false);

    if (abortSignal != null) {
      unawaited(
        abortSignal.then((_) {
          if (finished) return;
          abortedLocally = true;
          if (ownsActiveSlot) {
            if (currentPhase != TransferPhase.done) {
              cancelActiveTransfer(reason: 'Direct session closed');
            }
          } else {
            unawaited(reader?.cancel());
            try {
              controlSocket?.destroy();
            } catch (_) {}
          }
        }),
      );
    }

    try {
      String? pinnedSenderFp = (expectedSenderFingerprint != null &&
              expectedSenderFingerprint.trim().isNotEmpty)
          ? expectedSenderFingerprint.trim().toLowerCase()
          : null;

      const int maxConnectAttempts = 6;
      final DateTime connectDeadline =
          DateTime.now().add(const Duration(seconds: 8));
      for (int attempt = 0; attempt < maxConnectAttempts; attempt++) {
        if (isAbortedNow()) {
          return;
        }
        if (isBusyProvider?.call() ?? false) {
          bailedBecauseBusy = true;
          return;
        }
        try {
          controlSocket = await connectTransferSocket(
            host: senderIp,
            port: port,
            useTls: useTls,
            timeout: const Duration(seconds: 6),
            expectedPeerFingerprint: pinnedSenderFp,
            onVerifyPeerFingerprint: (useTls && pinnedSenderFp == null)
                ? (actualFp) async {
                    pinnedSenderFp = actualFp.trim().toLowerCase();
                    return pinnedSenderFp!.isNotEmpty;
                  }
                : null,
          );
          break;
        } on HandshakeException {
          rethrow;
        } on TlsException {
          rethrow;
        } on SocketException {
          if (isBusyProvider?.call() ?? false) {
            bailedBecauseBusy = true;
            return;
          }
          if (attempt + 1 >= maxConnectAttempts ||
              DateTime.now().isAfter(connectDeadline) ||
              isAbortedNow()) {
            rethrow;
          }
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
      }
      if (controlSocket == null) {
        return;
      }

      if (isAbortedNow()) {
        controlSocket.destroy();
        return;
      }

      if (useTls &&
          pinnedSenderFp == null &&
          controlSocket is SecureSocket &&
          controlSocket.peerCertificate != null) {
        pinnedSenderFp = DeviceIdentityService.fingerprintFromCertificate(
          controlSocket.peerCertificate!,
        );
      }

      controlSocket.write(
        '${jsonEncode({
          "v": 2,
          "role": "reverse_control",
          "dataAuth": true,
          if (reverseAuthToken != null && reverseAuthToken.isNotEmpty)
            "reverseToken": reverseAuthToken,
          if (localIdentity != null) "receiverPeerId": localIdentity.peerId,
          if (localIdentity != null) "receiverFp": localIdentity.certFingerprint,
        })}\n',
      );
      await controlSocket.flush();

      reader = BufferedSocketReader(controlSocket);
      final headerResult = await reader.readJsonHeader(
        maxHeaderBytes: 32 * 1024 * 1024,
        timeout: const Duration(
          seconds: AppConstants.transferTimeoutSeconds,
        ),
      );
      if (headerResult == null || isAbortedNow()) {
        await reader.cancel();
        controlSocket.destroy();
        return;
      }

      if (_hasActiveTransfer ||
          _activeClient != null ||
          _activeSink != null ||
          (isBusyProvider?.call() ?? false)) {
        bailedBecauseBusy = true;
        await reader.cancel();
        await _sendRejectionAndClose(controlSocket, reason: "BUSY");
        return;
      }

      ownsActiveSlot = true;
      _hasActiveTransfer = true;
      _activeClient = controlSocket;
      _activeClientReader = reader;
      _activeAuthDismissCallback = onAuthDismissed;

      await _handleTransferSession(
        client: controlSocket,
        reader: reader,
        metadata: headerResult.header,
        initialPayload: headerResult.initialPayload,
        saveDirectory: saveDirectory,
        deviceName: deviceName,
        createdDirs: createdDirs,
        onUpdate: onUpdate,
        onRequestAuth: onRequestAuth,
        onRequestAuthV2: onRequestAuthV2,
        onAuthDismissed: onAuthDismissed,
        freeBytesProvider: freeBytesProvider,
        localIdentity: localIdentity,
        isTlsConnection: useTls,
        directFrequencyProvider:
            directFrequencyMhz != null ? () => directFrequencyMhz : null,
        isPrivateDirectLinkProvider: () =>
            isPrivateDirectLink ||
            SmartLinkEvaluator.isPrivateDirectLinkIp(senderIp) ||
            (directFrequencyMhz != null && directFrequencyMhz > 0),
        onPeerReportedFrequency: onPeerReportedFrequency,
        maxParallelStreams: maxParallelStreams,
        resumeMinFileBytes: resumeMinFileBytes,
        resumeMinSavedBytes: resumeMinSavedBytes,
        resumeTtl: resumeTtl,
        reverseConnectTarget: (
          ip: senderIp,
          port: port,
          useTls: useTls,
          expectedFingerprint: pinnedSenderFp,
          reverseToken: reverseAuthToken,
        ),
      );
    } catch (e) {
      // Pre-header reverse connect/setup failures happen before any transfer
      // session begins (e.g. while sender is already falling back to Router LAN).
      // Only surface outer errors once a transfer session actually owns the slot.
      if (!bailedBecauseBusy && ownsActiveSlot) {
        _handleOuterReceiverError(e, onUpdate);
      }
    } finally {
      finished = true;
      if (ownsActiveSlot) {
        _activeAuthDismissCallback?.call();
        _activeAuthDismissCallback = null;
        _hasActiveTransfer = false;
        _activeTransferIsPrivateDirect = null;
        _activeClient = null;
        _activeClientReader = null;
        _activeSink = null;
      } else {
        try {
          await reader?.cancel();
        } catch (_) {}
        try {
          controlSocket?.destroy();
        } catch (_) {}
      }
      final bool concurrentTransferActive =
          !ownsActiveSlot &&
          (_hasActiveTransfer ||
              _activeClient != null ||
              _activeSink != null ||
              (isBusyProvider?.call() ?? false));
      if (!bailedBecauseBusy &&
          !concurrentTransferActive &&
          !abortedLocally &&
          !(isAborted?.call() ?? false)) {
        onDone?.call();
      }
    }
  }

  Future<void> _dispatchAcceptedSocket({
    required Socket client,
    required String saveDirectory,
    required String deviceName,
    required Set<String> createdDirs,
    required Function(TransferModel) onUpdate,
    required Future<bool> Function(String, String, int, double)? onRequestAuth,
    required Future<bool> Function(TransferAuthRequest)? onRequestAuthV2,
    required Future<Map<String, dynamic>> Function(DirectControlRequest)?
        onDirectControlRequest,
    required void Function()? onAuthDismissed,
    required Future<int?> Function()? freeBytesProvider,
    required DeviceIdentity? localIdentity,
    required bool isTlsConnection,
    int? Function()? directFrequencyProvider,
    Future<int?> Function()? resolveDirectFrequency,
    bool Function()? isPrivateDirectLinkProvider,
    bool Function(String peerIp)? isPrivateDirectLinkForPeer,
    void Function(int frequencyMhz)? onPeerReportedFrequency,
    bool Function()? isBusyProvider,
    required int maxParallelStreams,
    required int resumeMinFileBytes,
    required int resumeMinSavedBytes,
    required Duration resumeTtl,
  }) async {
    try {
      client.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    suppressUnhandledSocketDone(client);
    final reader = BufferedSocketReader(client);
    try {
      final headerResult = await reader.readJsonHeader(
        maxHeaderBytes: 32 * 1024 * 1024,
        timeout: const Duration(
          seconds: AppConstants.transferTimeoutSeconds,
        ),
      );
      if (headerResult == null) {
        client.destroy();
        return;
      }

      final Map<String, dynamic> header = headerResult.header;
      if (header["role"] == "data") {
        final session = _activeV2Session;
        final String? sid = header["sessionId"] as String?;
        final bool ipAllowed = session?.expectedPeerIp == null ||
            session!.expectedPeerIp!.isEmpty ||
            client.remoteAddress.address == session.expectedPeerIp;
        final bool tokenAllowed = session?.expectedDataToken == null ||
            session!.expectedDataToken!.isEmpty ||
            header["dataToken"] == session.expectedDataToken;
        if (session == null ||
            sid != session.sessionId ||
            session.aborted ||
            !ipAllowed ||
            !tokenAllowed) {
          try {
            client.write(
              "${jsonEncode({"status": "REJECTED", "reason": "INVALID_SESSION"})}\n",
            );
            await client.flush();
          } catch (_) {}
          client.destroy();
          return;
        }
        await session.runWorkerConnection(socket: client, reader: reader);
        return;
      }

      if (header["role"] == "direct_control") {
        await _handleDirectControlSocket(
          client: client,
          reader: reader,
          header: header,
          localIdentity: localIdentity,
          isTlsConnection: isTlsConnection,
          onDirectControlRequest: onDirectControlRequest,
        );
        return;
      }

      if (_hasActiveTransfer ||
          _activeClient != null ||
          _activeSink != null ||
          (isBusyProvider?.call() ?? false)) {
        try {
          client.write(
            "${jsonEncode({"status": "REJECTED", "reason": "BUSY"})}\n",
          );
          await client.flush();
          client.destroy();
        } catch (_) {}
        return;
      }

      _hasActiveTransfer = true;
      _activeClient = client;
      _activeClientReader = reader;
      _activeAuthDismissCallback = onAuthDismissed;
      _isActiveTransferCancelled = false;
      _activeTransferCancelReason = null;

      await _handleTransferSession(
        client: client,
        reader: reader,
        metadata: header,
        initialPayload: headerResult.initialPayload,
        saveDirectory: saveDirectory,
        deviceName: deviceName,
        createdDirs: createdDirs,
        onUpdate: onUpdate,
        onRequestAuth: onRequestAuth,
        onRequestAuthV2: onRequestAuthV2,
        onAuthDismissed: onAuthDismissed,
        freeBytesProvider: freeBytesProvider,
        localIdentity: localIdentity,
        isTlsConnection: isTlsConnection,
        directFrequencyProvider: directFrequencyProvider,
        resolveDirectFrequency: resolveDirectFrequency,
        isPrivateDirectLinkProvider: isPrivateDirectLinkProvider,
        isPrivateDirectLinkForPeer: isPrivateDirectLinkForPeer,
        onPeerReportedFrequency: onPeerReportedFrequency,
        maxParallelStreams: maxParallelStreams,
        resumeMinFileBytes: resumeMinFileBytes,
        resumeMinSavedBytes: resumeMinSavedBytes,
        resumeTtl: resumeTtl,
      );
    } on FormatException catch (e) {
      if (e.message == 'HEADER_TOO_LARGE') {
        try {
          client.write(
            "${jsonEncode({"status": "REJECTED", "reason": "HEADER_TOO_LARGE"})}\n",
          );
          await client.flush();
          client.destroy();
        } catch (_) {}
        currentPhase = TransferPhase.idle;
        onUpdate(
          TransferModel(
            status: "",
            phase: TransferPhase.idle,
          ),
        );
      } else {
        client.destroy();
      }
    } catch (_) {
      client.destroy();
    }
  }

  Future<void> _handleDirectControlSocket({
    required Socket client,
    required BufferedSocketReader reader,
    required Map<String, dynamic> header,
    required DeviceIdentity? localIdentity,
    required bool isTlsConnection,
    required Future<Map<String, dynamic>> Function(DirectControlRequest)?
        onDirectControlRequest,
  }) async {
    Future<void> writeJsonAndClose(Map<String, dynamic> body) async {
      try {
        client.write('${jsonEncode(body)}\n');
        await client.flush();
      } catch (_) {}
      try {
        await reader.cancel();
      } catch (_) {}
      client.destroy();
    }

    final String requestId = (header['requestId'] as String?) ?? '';
    final String action = (header['action'] as String?) ?? '';
    final String? senderPeerId =
        (header['peerId'] as String?)?.trim().toLowerCase();
    final String? senderFp =
        (header['senderFp'] as String?)?.trim().toLowerCase();
    final String? senderCertPem = header['senderCertPem'] as String?;
    final String? senderProof = header['senderProof'] as String?;
    final String senderDeviceName =
        ((header['peerName'] as String?)?.trim().isNotEmpty ?? false)
            ? (header['peerName'] as String).trim()
            : 'Unknown Device';

    final bool verified = isTlsConnection &&
        localIdentity != null &&
        DeviceIdentityService.verifySignedPeerProof(
          sessionOrRequestId: requestId,
          senderPeerId: senderPeerId,
          senderFp: senderFp,
          senderCertPem: senderCertPem,
          senderProof: senderProof,
          serverFpForProof: localIdentity.certFingerprint.trim().toLowerCase(),
        );

    if (!verified || requestId.isEmpty || action.isEmpty) {
      await writeJsonAndClose({'ok': false, 'error': 'unverifiedSender'});
      return;
    }

    if (onDirectControlRequest == null) {
      await writeJsonAndClose({'ok': false, 'error': 'unsupported'});
      return;
    }

    if ((_hasActiveTransfer || _activeClient != null || _activeSink != null) &&
        action != 'teardown' &&
        action != 'joinFailed') {
      await writeJsonAndClose({'ok': false, 'error': 'busy'});
      return;
    }

    final req = DirectControlRequest(
      requestId: requestId,
      senderIp: client.remoteAddress.address,
      senderPeerId: senderPeerId!,
      senderDeviceName: senderDeviceName,
      senderFingerprint: senderFp,
      action: action,
      ssid: header['ssid'] as String?,
      psk: header['psk'] as String?,
      hostIp: header['hostIp'] as String?,
      port: (header['port'] as num?)?.toInt() ?? 62004,
      useReverseConnect: header['reverseConnect'] == true,
      frequencyMhz: (header['frequencyMhz'] as num?)?.toInt(),
      reverseToken: header['reverseToken'] as String?,
      targetRequestId: header['targetRequestId'] as String?,
      senderCanHost5g: header['senderCanHost5g'] as bool?,
      isIdentityVerified: true,
    );

    try {
      final response = await onDirectControlRequest(req);
      await writeJsonAndClose(response);
    } catch (e) {
      await writeJsonAndClose({'ok': false, 'error': e.toString()});
    }
  }

  Future<void> _handleTransferSession({
    required Socket client,
    required BufferedSocketReader reader,
    required Map<String, dynamic> metadata,
    required Uint8List initialPayload,
    required String saveDirectory,
    required String deviceName,
    required Set<String> createdDirs,
    required Function(TransferModel) onUpdate,
    required Future<bool> Function(String, String, int, double)? onRequestAuth,
    required Future<bool> Function(TransferAuthRequest)? onRequestAuthV2,
    required void Function()? onAuthDismissed,
    required Future<int?> Function()? freeBytesProvider,
    required DeviceIdentity? localIdentity,
    required bool isTlsConnection,
    int? Function()? directFrequencyProvider,
    Future<int?> Function()? resolveDirectFrequency,
    bool Function()? isPrivateDirectLinkProvider,
    bool Function(String peerIp)? isPrivateDirectLinkForPeer,
    void Function(int frequencyMhz)? onPeerReportedFrequency,
    required int maxParallelStreams,
    required int resumeMinFileBytes,
    required int resumeMinSavedBytes,
    required Duration resumeTtl,
    ({
      String ip,
      int port,
      bool useTls,
      String? expectedFingerprint,
      String? reverseToken,
    })?
        reverseConnectTarget,
  }) async {
    int totalExpectedBytes = 0;
    int received = 0;
    int totalResumedBytes = 0;
    bool explicitRemoteCancel = false;
    final Completer<void> remoteCancelCompleter = Completer<void>();
    String? originalName;
    final Stopwatch stopwatch = Stopwatch();
    _V2ReceiveSession? v2Session;

    final List<Future<void>> closeFutures = [];
    try {
      bool isRejected = false;

      lastReceivedMetadata = metadata;
      originalName = metadata["fileName"]?.toString();
      _currentSenderDeviceName =
          metadata["senderDeviceName"]?.toString() ?? "the other device";
      final String expectedControlPeerIp = client.remoteAddress.address;
      final bool isPrivateDirectLink =
          SmartLinkEvaluator.isPrivateDirectLinkIp(expectedControlPeerIp) ||
          (isPrivateDirectLinkForPeer?.call(expectedControlPeerIp) ?? false) ||
          (isPrivateDirectLinkProvider?.call() ?? false);
      _activeTransferIsPrivateDirect = isPrivateDirectLink;

      final rawFiles = metadata["files"];
      final rawEmptyDirs = metadata["emptyDirs"];
      final List<String> emptyDirsInput = <String>[];
      if (rawEmptyDirs != null) {
        if (rawEmptyDirs is! List) {
          throw "Invalid emptyDirs entry in transfer metadata.";
        }
        for (final dirEntry in rawEmptyDirs) {
          if (dirEntry is! String || dirEntry.trim().isEmpty) {
            throw "Invalid emptyDirs entry in transfer metadata.";
          }
          emptyDirsInput.add(dirEntry);
        }
      }
      if (rawFiles is! List || (rawFiles.isEmpty && emptyDirsInput.isEmpty)) {
        throw "No valid files in transfer metadata.";
      }
      totalExpectedBytes = 0;
      for (final entry in rawFiles) {
        if (entry is! Map ||
            entry["path"] is! String ||
            entry["size"] is! int ||
            (entry["size"] as int) < 0) {
          throw "Invalid file entry in transfer metadata.";
        }
        totalExpectedBytes += entry["size"] as int;
      }
      final double totalSizeMB = totalExpectedBytes / 1024 / 1024;

      final Future<int?> freeSpaceBytesFuture = freeBytesProvider != null
          ? freeBytesProvider().catchError((_) => null)
          : getStorageSpace(
                  lowOnSpaceThreshold: 0,
                  fractionDigits: 1,
                )
                .timeout(const Duration(milliseconds: 1500))
                .then<int?>((val) => val.free)
                .catchError((_) => null);

      currentPhase = TransferPhase.waitingAuth;
      final String? senderPeerId =
          (metadata["senderPeerId"] as String?)?.trim().toLowerCase();
      final String? senderFp =
          (metadata["senderFp"] as String?)?.trim().toLowerCase();
      final String? senderCertPem = metadata["senderCertPem"] as String?;
      final String? senderProof = metadata["senderProof"] as String?;

      bool isIdentityVerified = false;
      if (isTlsConnection && senderFp != null && senderFp.length == 64) {
        String? reverseTlsFp;
        if (reverseConnectTarget != null &&
            client is SecureSocket &&
            client.peerCertificate != null) {
          reverseTlsFp = DeviceIdentityService.fingerprintFromCertificate(
            client.peerCertificate!,
          );
        }
        final String? serverFpForProof = reverseConnectTarget != null
            ? (reverseTlsFp ??
                reverseConnectTarget.expectedFingerprint?.trim().toLowerCase())
            : localIdentity?.certFingerprint.trim().toLowerCase();

        final bool proofOk = DeviceIdentityService.verifySignedPeerProof(
          sessionOrRequestId: (metadata["sessionId"] as String?) ?? '',
          senderPeerId: senderPeerId,
          senderFp: senderFp,
          senderCertPem: senderCertPem,
          senderProof: senderProof,
          serverFpForProof: serverFpForProof,
        );

        if (reverseConnectTarget != null) {
          final bool matchesReverseTls =
              reverseTlsFp != null && reverseTlsFp == senderFp;
          isIdentityVerified = matchesReverseTls &&
              (senderProof == null || proofOk);
        } else {
          isIdentityVerified = proofOk;
        }
      }

      final bool isAccepted = await (onRequestAuthV2 != null
              ? onRequestAuthV2(
                  TransferAuthRequest(
                    senderIp: client.remoteAddress.address,
                    senderDeviceName:
                        _currentSenderDeviceName ?? "Unknown Device",
                    fileCount: rawFiles.isNotEmpty
                        ? rawFiles.length
                        : emptyDirsInput.length,
                    totalSizeMB: totalSizeMB,
                    senderPeerId: senderPeerId,
                    senderFingerprint: senderFp,
                    isTls: isTlsConnection,
                    isReverseConnect: reverseConnectTarget != null,
                    isIdentityVerified: isIdentityVerified,
                  ),
                )
              : (onRequestAuth != null
                  ? onRequestAuth(
                      client.remoteAddress.address,
                      _currentSenderDeviceName ?? "Unknown Device",
                      rawFiles.isNotEmpty
                          ? rawFiles.length
                          : emptyDirsInput.length,
                      totalSizeMB,
                    )
                  : Future<bool>.value(false)))
          .timeout(
        const Duration(minutes: AppConstants.authTimeoutMinutes),
        onTimeout: () {
          onAuthDismissed?.call();
          return false;
        },
      );

      if (!isAccepted || _isCancelled || _isActiveTransferCancelled) {
        await _sendRejectionAndClose(client, backgroundLinger: true);
        isRejected = true;
        currentPhase = TransferPhase.idle;
        onUpdate(
          TransferModel(
            status: "Transfer Rejected",
            phase: TransferPhase.idle,
          ),
        );
        return;
      }

      currentPhase = TransferPhase.receiving;
      onUpdate(
        TransferModel(
          status: "Connecting & Starting...",
          totalSize: totalSizeMB,
          progress: 0.0,
          fileName: originalName ?? "",
          phase: TransferPhase.receiving,
        ),
      );

      final int requestedVersion = (metadata["v"] as num?)?.toInt() ?? 1;
      final int requestedStreams =
          ((metadata["streams"] as num?)?.toInt() ?? 1).clamp(1, 4);
      final String? sessionId = metadata["sessionId"] as String?;
      final int acceptedStreams = (requestedVersion >= 2 &&
              requestedStreams > 1 &&
              sessionId != null &&
              totalExpectedBytes > 0)
          ? requestedStreams.clamp(1, maxParallelStreams)
          : 1;

      late final Set<String> resumedDirRoots;
      try {
        resumedDirRoots = _prepareTargetPaths(
          saveDirectory,
          metadata,
          allowResume: acceptedStreams > 1,
          resumeTtl: resumeTtl,
        );
      } catch (_) {
        await _sendRejectionAndClose(
          client,
          reason: "INVALID_PATH",
          backgroundLinger: true,
        );
        rethrow;
      }

      final Map<int, int> resumeOffsets = <int, int>{};
      final Set<int> alreadyFinalizedIndices = <int>{};
      if (acceptedStreams > 1 && sessionId != null) {
        for (var i = 0; i < rawFiles.length; i++) {
          final fileMeta = rawFiles[i];
          final int targetSize = fileMeta["size"] as int;
          final String? fp = fileMeta["fp"] as String?;
          if (fp == null ||
              fp.isEmpty ||
              targetSize <= 0 ||
              targetSize < resumeMinFileBytes) {
            continue;
          }
          final String relPath = fileMeta["path"] as String;
          final String savePath = _resolveContainmentCheckedPath(
            saveDirectory,
            relPath,
          );
          final segments = p.posix.split(relPath);
          final bool inResumedRoot =
              segments.length > 1 && resumedDirRoots.contains(segments.first);
          if (inResumedRoot) {
            final existingTarget = File(savePath);
            if (await existingTarget.exists()) {
              try {
                if (await existingTarget.length() == targetSize) {
                  final existingFp =
                      await TransferResumeStore.computeFastFileFingerprint(
                        savePath,
                        targetSize,
                      );
                  if (existingFp == fp) {
                    resumeOffsets[i] = targetSize;
                    alreadyFinalizedIndices.add(i);
                    totalResumedBytes += targetSize;
                    continue;
                  }
                }
              } catch (_) {}
            }
          }

          final String partialPath = '$savePath.daphq-partial';
          final int verifiedOffset =
              await TransferResumeStore.readValidResumeOffset(
                partialPath: partialPath,
                expectedFingerprint: fp,
                expectedTargetSize: targetSize,
                ttl: resumeTtl,
              );
          if (verifiedOffset > 0 && verifiedOffset < targetSize) {
            resumeOffsets[i] = verifiedOffset;
            totalResumedBytes += verifiedOffset;
          }
        }
      }
      received = totalResumedBytes;

      try {
        final int? freeBytes = await freeSpaceBytesFuture;
        final int remainingBytesNeeded =
            (totalExpectedBytes - totalResumedBytes).clamp(0, totalExpectedBytes);
        if (freeBytes != null && freeBytes < remainingBytesNeeded) {
          await _sendRejectionAndClose(
            client,
            reason: "OUT_OF_SPACE",
            backgroundLinger: true,
          );
          isRejected = true;
          currentPhase = TransferPhase.failed;
          final freeMb = (freeBytes / 1024 / 1024).toStringAsFixed(1);
          final needMb = (remainingBytesNeeded / 1024 / 1024).toStringAsFixed(1);
          onUpdate(
            TransferModel(
              status:
                  "Not enough space "
                  "(need $needMb MB, "
                  "$freeMb MB available).",
              phase: TransferPhase.failed,
            ),
          );
          return;
        }
      } catch (_) {}

      final speedTracker = TransferSpeedTracker();

      // Only propagate peer-reported link frequency AFTER auth succeeds and
      // ONLY on verified private Direct P2P / Hotspot links — never allow
      // Router LAN metadata to poison local Direct link state.
      if (isPrivateDirectLink) {
        final int? metaFreqMhz = (metadata["freqMhz"] as num?)?.toInt();
        if (metaFreqMhz != null && metaFreqMhz > 0) {
          onPeerReportedFrequency?.call(metaFreqMhz);
        }
      }

      String? readyDataToken;
      if (acceptedStreams > 1 && sessionId != null) {
        final bool allowPlainFastDataPort =
            !isTlsConnection || isPrivateDirectLink;
        if (reverseConnectTarget == null &&
            isTlsConnection &&
            metadata["dataAuth"] == true) {
          readyDataToken = generateTransferSessionId();
        }
        final Map<String, Future<void>> dirCreateFutures =
            <String, Future<void>>{};
        Future<void> ensureV2ParentDir(String dirPath) async {
          if (createdDirs.contains(dirPath)) return;
          final inFlight = dirCreateFutures[dirPath];
          if (inFlight != null) {
            await inFlight;
            return;
          }
          final future = Directory(dirPath).create(recursive: true).then((_) {
            createdDirs.add(dirPath);
          });
          dirCreateFutures[dirPath] = future;
          try {
            await future;
          } finally {
            if (identical(dirCreateFutures[dirPath], future)) {
              dirCreateFutures.remove(dirPath);
            }
          }
        }

        int nonEmptyFileCount = 0;
        for (final fileMeta in rawFiles) {
          if ((fileMeta["size"] as int) > 0) {
            nonEmptyFileCount++;
          }
        }
        final bool isDesktop =
            Platform.isWindows || Platform.isLinux || Platform.isMacOS;
        final watermarks = TransferTuningProfile.resolveReceiverWatermarks(
          totalExpectedBytes: totalExpectedBytes,
          nonEmptyFileCount: nonEmptyFileCount,
          isDesktop: isDesktop,
        );
        final bufferPool = ReceiverPayloadBufferPool(
          maxPooledBytes: watermarks.maxPendingWriteBytes,
        );

        final List<_V2FileTarget> targets = <_V2FileTarget>[];
        for (var i = 0; i < rawFiles.length; i++) {
          final fileMeta = rawFiles[i];
          final savePath = _resolveContainmentCheckedPath(
            saveDirectory,
            fileMeta["path"] as String,
          );
          targets.add(
            _V2FileTarget(
              partialPath: '$savePath.daphq-partial',
              targetPath: savePath,
              targetSize: fileMeta["size"] as int,
              fingerprint: fileMeta["fp"] as String?,
              initialVerifiedOffset: resumeOffsets[i] ?? 0,
              alreadyFinalizedOnDisk: alreadyFinalizedIndices.contains(i),
              resumeMinFileBytes: resumeMinFileBytes,
              resumeMinSavedBytes: resumeMinSavedBytes,
              onPartialCreated: _activePartialPaths.add,
              onPartialFinalized: _activePartialPaths.remove,
              ensureParentDir: ensureV2ParentDir,
              onBytesWritten: (bytes) => v2Session?.releaseWriteBudget(bytes),
              onPayloadConsumed: bufferPool.release,
              onPumpStarted: () => v2Session?.onPumpStarted(),
              onPumpFinished: () => v2Session?.onPumpFinished(),
              shouldFallbackOutOfOrder: () =>
                  v2Session?.shouldFallbackOutOfOrder ?? false,
              onWriteError: (err) => v2Session?.notifyWriteError(err),
            ),
          );
        }

        v2Session = _V2ReceiveSession(
          sessionId: sessionId,
          expectedPeerIp: expectedControlPeerIp,
          expectedDataToken: readyDataToken,
          expectedStreams: acceptedStreams,
          fileTargets: targets,
          totalExpectedBytes: totalExpectedBytes,
          watermarks: watermarks,
          bufferPool: bufferPool,
          chunkTimeout: const Duration(
            seconds: AppConstants.payloadChunkTimeoutSeconds,
          ),
          isCancelled: () => _isCancelled || _isActiveTransferCancelled,
          initialReceivedBytes: totalResumedBytes,
          onProgress: (deltaBytes, activeFileName) {
            if (_isCancelled || _isActiveTransferCancelled) return;
            received += deltaBytes;
            speedTracker.recordBytes(deltaBytes, activeFileName, (speed, name) {
              onUpdate(
                TransferModel(
                  speed: speed,
                  transferred: received / 1024 / 1024,
                  fileName: name,
                  status: "Receiving files...",
                  totalSize: totalSizeMB,
                  progress: totalExpectedBytes > 0
                      ? received / totalExpectedBytes
                      : 0.0,
                  phase: TransferPhase.receiving,
                ),
              );
            });
          },
        );
        // Never downgrade shared Router LAN TLS transfers to plaintext TCP;
        // only bind the ephemeral fast data port on private WPA2-PSK Direct
        // P2P / Hotspot links (or plain non-TLS sessions), and pin both
        // peer IP and TLS-exchanged dataToken on every worker connection.
        if (reverseConnectTarget == null && allowPlainFastDataPort) {
          try {
            final fastSrv = await ServerSocket.bind(
              InternetAddress.anyIPv4,
              0,
              shared: true,
            );
            v2Session.fastDataServer = fastSrv;
            v2Session.fastDataSub = fastSrv.listen(
              (Socket dataClient) {
                if (dataClient.remoteAddress.address != expectedControlPeerIp) {
                  dataClient.destroy();
                  return;
                }
                unawaited(() async {
                  final dataReader = BufferedSocketReader(
                    dataClient,
                    highWaterMarkBytes: watermarks.readerHighWaterMarkBytes,
                    lowWaterMarkBytes: watermarks.readerLowWaterMarkBytes,
                  );
                  try {
                    final headerResult = await dataReader.readJsonHeader(
                      maxHeaderBytes: 64 * 1024,
                      timeout: const Duration(
                        seconds: AppConstants.transferTimeoutSeconds,
                      ),
                    );
                    if (headerResult == null) {
                      await dataReader.cancel();
                      dataClient.destroy();
                      return;
                    }
                    final Map<String, dynamic> hdr = headerResult.header;
                    final bool tokenOk =
                        readyDataToken == null ||
                        hdr["dataToken"] == readyDataToken;
                    if (hdr["role"] != "data" ||
                        hdr["sessionId"] != v2Session!.sessionId ||
                        !tokenOk ||
                        v2Session.aborted) {
                      try {
                        dataClient.write(
                          "${jsonEncode({"status": "REJECTED", "reason": "INVALID_SESSION"})}\n",
                        );
                        await dataClient.flush();
                      } catch (_) {}
                      await dataReader.cancel();
                      dataClient.destroy();
                      return;
                    }
                    await v2Session.runWorkerConnection(
                      socket: dataClient,
                      reader: dataReader,
                    );
                  } catch (_) {
                    await dataReader.cancel();
                    dataClient.destroy();
                  }
                }());
              },
              onError: (_) {},
              cancelOnError: false,
            );
          } catch (_) {}
        }
        _activeV2Session = v2Session;
      }

      String? receiverProof;
      if (localIdentity != null &&
          reverseConnectTarget != null &&
          isTlsConnection &&
          requestedVersion >= 2) {
        final serverFpForReady =
            reverseConnectTarget.expectedFingerprint?.trim().toLowerCase() ?? '';
        if (serverFpForReady.length == 64) {
          final proofMsg = DeviceIdentityService.buildAuthProofMessage(
            sessionId: sessionId ?? 'v2',
            senderPeerId: localIdentity.peerId,
            senderFingerprint: localIdentity.certFingerprint,
            serverFingerprint: serverFpForReady,
          );
          receiverProof = DeviceIdentityService.signAuthProof(
            privateKeyPem: localIdentity.privateKeyPem,
            message: proofMsg,
          );
        }
      }

      int? readyFreqMhz;
      if (isPrivateDirectLink) {
        readyFreqMhz = directFrequencyProvider?.call();
        if ((readyFreqMhz == null || readyFreqMhz <= 0) &&
            resolveDirectFrequency != null) {
          try {
            readyFreqMhz = await resolveDirectFrequency();
          } catch (_) {}
        }
      }
      if (_isCancelled || _isActiveTransferCancelled) {
        throw _activeTransferCancelReason ??
            _cancelReason ??
            'Transfer Cancelled';
      }
      final int? readyFastDataPort = v2Session?.fastDataServer?.port;
      final Map<String, int>? readyResumeOffsets = resumeOffsets.isEmpty
          ? null
          : <String, int>{
              for (final e in resumeOffsets.entries) e.key.toString(): e.value,
            };
      try {
        client.write(
          '${jsonEncode({
            "s": "r",
            if (requestedVersion >= 2) "v": 2,
            if (requestedVersion >= 2) "streams": acceptedStreams,
            if (readyFastDataPort != null && readyFastDataPort > 0)
              "dataPort": readyFastDataPort,
            if (readyDataToken != null && readyDataToken.isNotEmpty)
              "dataToken": readyDataToken,
            "resumeOffsets": ?readyResumeOffsets,
            if (readyFreqMhz != null && readyFreqMhz > 0) "freqMhz": readyFreqMhz,
            if (requestedVersion >= 2 && localIdentity != null)
              "receiverPeerId": localIdentity.peerId,
            if (requestedVersion >= 2 && localIdentity != null)
              "receiverFp": localIdentity.certFingerprint,
            if (receiverProof != null && localIdentity != null)
              "receiverCertPem": localIdentity.certificatePem,
            "receiverProof": ?receiverProof,
          })}\n',
        );
        await client.flush();
        stopwatch.start();
        if (totalResumedBytes > 0) {
          onUpdate(
            TransferModel(
              transferred: received / 1024 / 1024,
              totalSize: totalSizeMB,
              progress: totalExpectedBytes > 0
                  ? received / totalExpectedBytes
                  : 0.0,
              fileName: originalName ?? "",
              status: "Receiving files...",
              phase: TransferPhase.receiving,
            ),
          );
        }
      } catch (_) {
        throw "Sender disconnected before starting.";
      }

      if (v2Session != null) {
        final activeV2 = v2Session;
        int lastKeepaliveTick = activeV2.progressTick;
        final Timer keepaliveTimer = Timer.periodic(
          const Duration(seconds: 5),
          (_) {
            if (_isCancelled ||
                _isActiveTransferCancelled ||
                activeV2.aborted) {
              return;
            }
            final currentTick = activeV2.progressTick;
            if (currentTick == lastKeepaliveTick) return;
            lastKeepaliveTick = currentTick;
            try {
              client.write('{"s":"k"}\n');
            } catch (_) {}
          },
        );
        try {
        if (reverseConnectTarget != null) {
          final int? fastDataPort = (metadata["dataPort"] as num?)?.toInt();
          final String? metaDataToken =
              (metadata["dataToken"] as String?)?.trim();
          final bool isPrivateReverseTarget =
              !reverseConnectTarget.useTls ||
              SmartLinkEvaluator.isPrivateDirectLinkIp(
                reverseConnectTarget.ip,
              ) ||
              (isPrivateDirectLinkProvider?.call() ?? false);
          final bool useFastRawData =
              isPrivateReverseTarget &&
              fastDataPort != null &&
              fastDataPort > 0;
          if (!useFastRawData &&
              reverseConnectTarget.useTls &&
              (reverseConnectTarget.expectedFingerprint == null ||
                  reverseConnectTarget.expectedFingerprint!.isEmpty)) {
            throw const HandshakeException(
              'Reverse data workers require a pinned sender certificate',
            );
          }
          for (var w = 0; w < acceptedStreams; w++) {
            final workerIdx = w;
            unawaited(() async {
              Socket? workerSocket;
              try {
                workerSocket = await connectFastDataWithTlsFallback(
                  host: reverseConnectTarget.ip,
                  primaryPort: reverseConnectTarget.port,
                  useTls: reverseConnectTarget.useTls,
                  timeout: const Duration(seconds: 15),
                  expectedPeerFingerprint:
                      reverseConnectTarget.expectedFingerprint,
                  fastDataPort: useFastRawData ? fastDataPort : null,
                  isAborted: () =>
                      activeV2.aborted ||
                      _isCancelled ||
                      _isActiveTransferCancelled,
                );
                workerSocket.write(
                  '${jsonEncode({
                    "v": 2,
                    "role": "data",
                    "sessionId": sessionId,
                    "workerIndex": workerIdx,
                    if (reverseConnectTarget.reverseToken != null &&
                        reverseConnectTarget.reverseToken!.isNotEmpty)
                      "reverseToken": reverseConnectTarget.reverseToken,
                    if (metaDataToken != null && metaDataToken.isNotEmpty)
                      "dataToken": metaDataToken,
                  })}\n',
                );
                await workerSocket.flush();
                final sock = workerSocket;
                workerSocket = null;
                await activeV2.runWorkerConnection(
                  socket: sock,
                  reader: BufferedSocketReader(
                    sock,
                    highWaterMarkBytes:
                        activeV2.watermarks.readerHighWaterMarkBytes,
                    lowWaterMarkBytes:
                        activeV2.watermarks.readerLowWaterMarkBytes,
                  ),
                );
              } catch (e) {
                try {
                  workerSocket?.destroy();
                } catch (_) {}
                if (!activeV2.aborted && !activeV2.completedCleanly) {
                  if (_isCancelled || _isActiveTransferCancelled) {
                    await activeV2.abort(retainForResume: false);
                  } else {
                    activeV2.notifyWriteError(e);
                  }
                }
              }
            }());
          }
        }

        // Watch Control socket for premature disconnect/abort while workers transfer.
        unawaited(
          reader.drainLines(
            onLine: (line) {
              try {
                final decoded = jsonDecode(line);
                if (decoded is Map && decoded["status"] == "REJECTED") {
                  explicitRemoteCancel = true;
                  if (!remoteCancelCompleter.isCompleted) {
                    remoteCancelCompleter.complete();
                  }
                  unawaited(activeV2.abort(retainForResume: false));
                }
              } catch (_) {}
            },
            onError: (err) {
              if (!activeV2.completedCleanly) {
                if (!_isCancelled &&
                    !_isActiveTransferCancelled &&
                    !explicitRemoteCancel &&
                    err is SocketException) {
                  activeV2.notifyWriteError(err);
                }
                final bool retain =
                    !_isCancelled &&
                    !_isActiveTransferCancelled &&
                    !explicitRemoteCancel &&
                    (err is SocketException || err is TimeoutException);
                unawaited(activeV2.abort(retainForResume: retain));
              }
            },
            onDone: () {
              if (!activeV2.completedCleanly) {
                final bool retain =
                    !_isCancelled &&
                    !_isActiveTransferCancelled &&
                    !explicitRemoteCancel;
                unawaited(activeV2.abort(retainForResume: retain));
              }
            },
          ),
        );

        await v2Session.awaitWorkers(
          idleConnectTimeout: Duration(
            seconds: reverseConnectTarget != null ? 15 : 10,
          ),
        );

        if (!_isCancelled &&
            !_isActiveTransferCancelled &&
            v2Session.firstWorkerError is SocketException) {
          throw v2Session.firstWorkerError!;
        }
        if (!_isCancelled &&
            !_isActiveTransferCancelled &&
            !explicitRemoteCancel &&
            v2Session.abortedForResume) {
          throw const SocketException('Connection interrupted during transfer');
        }
        if (_isCancelled || _isActiveTransferCancelled || v2Session.aborted) {
          throw _activeTransferCancelReason ??
              _cancelReason ??
              'Transfer Cancelled';
        }

        currentPhase = TransferPhase.finalizing;
        onUpdate(
          TransferModel(
            status: "Finishing up...",
            transferred: received / 1024 / 1024,
            totalSize: totalSizeMB,
            progress: 1.0,
            fileName: originalName ?? "",
            phase: TransferPhase.finalizing,
          ),
        );

        try {
          await v2Session.finalizeAndVerify();
        } catch (e) {
          if (!_isCancelled &&
              !_isActiveTransferCancelled &&
              v2Session.firstWorkerError is SocketException) {
            throw v2Session.firstWorkerError!;
          }
          if (_isCancelled || _isActiveTransferCancelled || v2Session.aborted) {
            throw _activeTransferCancelReason ??
                _cancelReason ??
                'Transfer Cancelled';
          }
          rethrow;
        }

        if (!_isCancelled &&
            !_isActiveTransferCancelled &&
            v2Session.firstWorkerError is SocketException) {
          throw v2Session.firstWorkerError!;
        }
        if (!_isCancelled &&
            !_isActiveTransferCancelled &&
            !explicitRemoteCancel &&
            v2Session.abortedForResume) {
          throw const SocketException('Connection interrupted during transfer');
        }
        if (_isCancelled || _isActiveTransferCancelled || v2Session.aborted) {
          throw _activeTransferCancelReason ??
              _cancelReason ??
              'Transfer Cancelled';
        }

        // Finalize any 0-byte files in the batch only after workers complete cleanly
        // so aborted or rejected transfers never leave empty stray files behind.
        for (final entry in rawFiles) {
          if (_isCancelled || _isActiveTransferCancelled) {
            throw _activeTransferCancelReason ??
                _cancelReason ??
                'Transfer Cancelled';
          }
          if ((entry["size"] as int) == 0) {
            final zeroPath = _resolveContainmentCheckedPath(
              saveDirectory,
              entry["path"] as String,
            );
            final parentPath = p.dirname(zeroPath);
            if (!createdDirs.contains(parentPath)) {
              await Directory(parentPath).create(recursive: true);
              createdDirs.add(parentPath);
            }
            final partialPath = '$zeroPath.daphq-partial';
            _activePartialPaths.add(partialPath);
            closeFutures.add(
              _finalizeBufferedFile(
                partialPath: partialPath,
                targetPath: zeroPath,
                bytes: Uint8List(0),
              ),
            );
            if (closeFutures.length >= 64) {
              await Future.wait(closeFutures);
              closeFutures.clear();
              activeV2.recordProgressTick();
            }
          }
        }
        if (closeFutures.isNotEmpty) {
          await Future.wait(closeFutures);
          closeFutures.clear();
        }
        } finally {
          keepaliveTimer.cancel();
        }
      } else {
        // Legacy v1 single-stream payload pipeline
        int currentFileIndex = await _drainZeroByteFiles(
          files: rawFiles,
          currentFileIndex: 0,
          saveDirectory: saveDirectory,
          createdDirs: createdDirs,
          closeFutures: closeFutures,
        );

        int bytesReadForCurrentFile = 0;
        IOSink? currentSink;
        BytesBuilder? currentBuffer;
        String? currentSavePath;
        String? currentPartialPath;

        Future<void> processPayloadChunk(Uint8List chunk) async {
          int offset = 0;
          while (offset < chunk.length &&
              currentFileIndex < rawFiles.length &&
              !_isCancelled &&
              !_isActiveTransferCancelled) {
            final fileMeta = rawFiles[currentFileIndex];
            final int targetSize = fileMeta["size"] as int;

            if (currentSink == null && currentBuffer == null) {
              bytesReadForCurrentFile = 0;
              final savePath = _resolveContainmentCheckedPath(
                saveDirectory,
                fileMeta["path"] as String,
              );
              final parentPath = p.dirname(savePath);
              if (!createdDirs.contains(parentPath)) {
                Directory(parentPath).createSync(recursive: true);
                createdDirs.add(parentPath);
              }

              currentSavePath = savePath;
              currentPartialPath = '$savePath.daphq-partial';

              if (targetSize <= 512 * 1024) {
                currentBuffer = BytesBuilder(copy: false);
              } else {
                _activePartialPath = currentPartialPath;
                _activePartialPaths.add(currentPartialPath!);
                currentSink = File(currentPartialPath!).openWrite();
                _activeSink = currentSink;
              }
            }

            final int remainingInChunk = chunk.length - offset;
            final int bytesNeeded = targetSize - bytesReadForCurrentFile;
            final int bytesToProcess = remainingInChunk <= bytesNeeded
                ? remainingInChunk
                : bytesNeeded;

            if (bytesToProcess > 0) {
              final slice = Uint8List.sublistView(
                chunk,
                offset,
                offset + bytesToProcess,
              );
              if (currentBuffer != null) {
                currentBuffer!.add(slice);
              } else if (currentSink != null) {
                currentSink!.add(slice);
              }
              bytesReadForCurrentFile += bytesToProcess;
              received += bytesToProcess;
              offset += bytesToProcess;
              speedTracker.recordBytes(
                bytesToProcess,
                p.basename(fileMeta["path"] as String),
                (speed, name) {
                  onUpdate(
                    TransferModel(
                      speed: speed,
                      transferred: received / 1024 / 1024,
                      fileName: name,
                      status: "Receiving Data...",
                      totalSize: totalSizeMB,
                      progress: totalExpectedBytes > 0
                          ? received / totalExpectedBytes
                          : 0.0,
                      phase: TransferPhase.receiving,
                    ),
                  );
                },
              );
            }

            if (bytesReadForCurrentFile == targetSize) {
              final String targetPath = currentSavePath!;
              final String partialPath = currentPartialPath!;
              currentSavePath = null;
              currentPartialPath = null;

              if (currentBuffer != null) {
                final bufferToSave = currentBuffer!;
                currentBuffer = null;
                _activePartialPaths.add(partialPath);
                closeFutures.add(
                  _finalizeBufferedFile(
                    partialPath: partialPath,
                    targetPath: targetPath,
                    bytes: bufferToSave.takeBytes(),
                  ),
                );
              } else if (currentSink != null) {
                final sinkToClose = currentSink!;
                currentSink = null;
                if (identical(_activeSink, sinkToClose)) {
                  _activeSink = null;
                }
                closeFutures.add(
                  _finalizeStreamedFile(
                    sink: sinkToClose,
                    partialPath: partialPath,
                    targetPath: targetPath,
                  ),
                );
              }

              if (closeFutures.length >= 64) {
                await Future.wait(closeFutures);
                closeFutures.clear();
              }

              bytesReadForCurrentFile = 0;
              currentFileIndex++;

              currentFileIndex = await _drainZeroByteFiles(
                files: rawFiles,
                currentFileIndex: currentFileIndex,
                saveDirectory: saveDirectory,
                createdDirs: createdDirs,
                closeFutures: closeFutures,
              );
            }
          }
        }

        if (currentFileIndex < rawFiles.length) {
          if (initialPayload.isNotEmpty) {
            await processPayloadChunk(initialPayload);
          }

          while (currentFileIndex < rawFiles.length &&
              !_isCancelled &&
              !_isActiveTransferCancelled) {
            final hasNext = await reader.moveNext(
              timeout: const Duration(
                seconds: AppConstants.payloadChunkTimeoutSeconds,
              ),
            );
            if (!hasNext) break;
            await processPayloadChunk(reader.current);
          }
        }

        if (isRejected) return;

        if (_isCancelled || _isActiveTransferCancelled) {
          if (currentSink != null) {
            final sink = currentSink;
            currentSink = null;
            if (identical(_activeSink, sink)) _activeSink = null;
            try {
              await sink!.close();
            } catch (_) {}
          }
          throw _activeTransferCancelReason ??
              _cancelReason ??
              "Transfer Cancelled";
        }

        if (received < totalExpectedBytes) {
          if (currentSink != null) {
            final sink = currentSink;
            currentSink = null;
            if (identical(_activeSink, sink)) _activeSink = null;
            try {
              await sink!.close();
            } catch (_) {}
          }
          currentBuffer = null;
          throw "Transfer cancelled by ${_currentSenderDeviceName ?? 'the other device'}";
        }

        if (currentFileIndex < rawFiles.length &&
            (currentBuffer != null || currentSink != null)) {
          final int targetSize = rawFiles[currentFileIndex]["size"] as int;
          if (bytesReadForCurrentFile == targetSize &&
              currentSavePath != null &&
              currentPartialPath != null) {
            final String targetPath = currentSavePath!;
            final String partialPath = currentPartialPath!;
            currentSavePath = null;
            currentPartialPath = null;

            if (currentBuffer != null) {
              final bufferToSave = currentBuffer!;
              currentBuffer = null;
              _activePartialPaths.add(partialPath);
              closeFutures.add(
                _finalizeBufferedFile(
                  partialPath: partialPath,
                  targetPath: targetPath,
                  bytes: bufferToSave.takeBytes(),
                ),
              );
            } else if (currentSink != null) {
              final sinkToClose = currentSink!;
              currentSink = null;
              if (identical(_activeSink, sinkToClose)) {
                _activeSink = null;
              }
              closeFutures.add(
                _finalizeStreamedFile(
                  sink: sinkToClose,
                  partialPath: partialPath,
                  targetPath: targetPath,
                ),
              );
            }
            currentFileIndex++;
          }
        }

        currentFileIndex = await _drainZeroByteFiles(
          files: rawFiles,
          currentFileIndex: currentFileIndex,
          saveDirectory: saveDirectory,
          createdDirs: createdDirs,
          closeFutures: closeFutures,
        );
        if (currentFileIndex < rawFiles.length) {
          throw "Transfer cancelled by ${_currentSenderDeviceName ?? 'the other device'}";
        }

        if (closeFutures.isNotEmpty) {
          currentPhase = TransferPhase.finalizing;
          onUpdate(
            TransferModel(
              status: "Finishing up...",
              transferred: received / 1024 / 1024,
              totalSize: totalSizeMB,
              progress: 1.0,
              fileName: originalName ?? "",
              phase: TransferPhase.finalizing,
            ),
          );
          await Future.wait(closeFutures);
          closeFutures.clear();
        }
      }

      // Materialize empty subdirectories only after all payload data succeeds
      // so rejected or cancelled transfers never leave empty stray folders.
      final finalizedEmptyDirs = metadata["emptyDirs"];
      if (!_isCancelled &&
          !_isActiveTransferCancelled &&
          finalizedEmptyDirs is List &&
          finalizedEmptyDirs.isNotEmpty) {
        for (final dirEntry in finalizedEmptyDirs) {
          if (_isCancelled || _isActiveTransferCancelled) {
            throw _activeTransferCancelReason ??
                _cancelReason ??
                'Transfer Cancelled';
          }
          if (dirEntry is! String) continue;
          final dirPath = _resolveContainmentCheckedPath(
            saveDirectory,
            dirEntry,
          );
          if (!createdDirs.contains(dirPath) &&
              !FileSystemEntity.isFileSync(dirPath)) {
            await Directory(dirPath).create(recursive: true);
            createdDirs.add(dirPath);
          }
        }
      }

      if (_isCancelled || _isActiveTransferCancelled) {
        throw _activeTransferCancelReason ??
            _cancelReason ??
            'Transfer Cancelled';
      }

      // Payload is durably finalized on disk; detach active control handles
      // before sending the final ACK so a late cancel tap cannot corrupt the
      // closing ACK socket or turn a finished transfer into REJECTED.
      if (identical(_activeClient, client)) _activeClient = null;
      if (identical(_activeClientReader, reader)) _activeClientReader = null;
      await _sendFinalAckAndClose(client, reader);

      stopwatch.stop();
      final double finalMB = received / 1024 / 1024;
      final double newlyReceivedMB =
          ((received - totalResumedBytes).clamp(0, received)) / 1024 / 1024;
      final double elapsedSec = stopwatch.elapsedMilliseconds / 1000.0;
      final double avgSpeed =
          elapsedSec > 0.001 ? (newlyReceivedMB / elapsedSec) : 0.0;
      currentPhase = TransferPhase.done;

      onUpdate(
        TransferModel(
          status: "Transfer Complete!",
          transferred: finalMB,
          totalSize: finalMB,
          progress: 1.0,
          avgSpeed: avgSpeed.toStringAsFixed(2),
          totalTime: elapsedSec.toStringAsFixed(1),
          fileName: originalName ?? "Multiple Items",
          phase: TransferPhase.done,
        ),
      );
    } on PathAccessException {
      currentPhase = TransferPhase.failed;
      onUpdate(
        TransferModel(
          status: "Error: Permission Denied",
          totalSize: totalExpectedBytes / 1024 / 1024,
          fileName: originalName ?? "",
          phase: TransferPhase.failed,
        ),
      );
    } catch (e) {
      if (v2Session != null && !v2Session.completedCleanly) {
        // Give an in-flight control-channel REJECTED (explicit sender cancel)
        // up to 60 ms to arrive before deciding whether to retain partials for
        // resume after ANY worker/control SocketException (including FIN
        // mid-frame / pre-EOF / Winsock 10053, not only 104/10054).
        if (!_isCancelled &&
            !_isActiveTransferCancelled &&
            !explicitRemoteCancel &&
            e is SocketException) {
          try {
            await remoteCancelCompleter.future.timeout(
              const Duration(milliseconds: 60),
            );
          } catch (_) {}
        }
        final bool isNetworkDrop =
            e is SocketException ||
            e is TimeoutException ||
            e == "Sender disconnected before starting.";
        final bool retainForResume =
            !_isCancelled &&
            !_isActiveTransferCancelled &&
            !explicitRemoteCancel &&
            isNetworkDrop;
        await v2Session.abort(retainForResume: retainForResume);
      }

      if (_isCancelled ||
          _isActiveTransferCancelled ||
          explicitRemoteCancel ||
          e is TimeoutException) {
        currentPhase = TransferPhase.cancelled;
      } else if (e is SocketException) {
        currentPhase = isSocketPeerReset(e)
            ? TransferPhase.cancelled
            : TransferPhase.failed;
      } else if (e.toString().toLowerCase().contains('transfer cancelled')) {
        currentPhase = TransferPhase.cancelled;
      } else {
        currentPhase = TransferPhase.failed;
      }

      if (_isCancelled) {
        onUpdate(
          TransferModel(
            status: _cancelReason ?? "Transfer Cancelled.",
            transferred: received / 1024 / 1024,
            totalSize: totalExpectedBytes / 1024 / 1024,
            progress:
                totalExpectedBytes > 0 ? received / totalExpectedBytes : 0.0,
            fileName: originalName ?? "",
            phase: TransferPhase.cancelled,
          ),
        );
      } else if (_isActiveTransferCancelled) {
        onUpdate(
          TransferModel(
            status: _activeTransferCancelReason ?? "Transfer Cancelled.",
            transferred: received / 1024 / 1024,
            totalSize: totalExpectedBytes / 1024 / 1024,
            progress:
                totalExpectedBytes > 0 ? received / totalExpectedBytes : 0.0,
            fileName: originalName ?? "",
            phase: TransferPhase.cancelled,
          ),
        );
      } else if (explicitRemoteCancel) {
        onUpdate(
          TransferModel(
            status:
                "Transfer cancelled by ${_currentSenderDeviceName ?? 'the other device'}.",
            transferred: received / 1024 / 1024,
            totalSize: totalExpectedBytes / 1024 / 1024,
            progress:
                totalExpectedBytes > 0 ? received / totalExpectedBytes : 0.0,
            fileName: originalName ?? "",
            phase: TransferPhase.cancelled,
          ),
        );
      } else if (e is SocketException) {
        onUpdate(
          TransferModel(
            status: _mapReceiverSocketError(e),
            transferred: received / 1024 / 1024,
            totalSize: totalExpectedBytes / 1024 / 1024,
            progress:
                totalExpectedBytes > 0 ? received / totalExpectedBytes : 0.0,
            fileName: originalName ?? "",
            phase: currentPhase,
          ),
        );
      } else if (e is TimeoutException) {
        onUpdate(
          TransferModel(
            status:
                "Transfer cancelled by ${_currentSenderDeviceName ?? 'the other device'}.",
            transferred: received / 1024 / 1024,
            totalSize: totalExpectedBytes / 1024 / 1024,
            progress:
                totalExpectedBytes > 0 ? received / totalExpectedBytes : 0.0,
            fileName: originalName ?? "",
            phase: TransferPhase.cancelled,
          ),
        );
      } else {
        String errorMsg = e.toString();
        if (errorMsg.endsWith('.')) {
          errorMsg = errorMsg.substring(0, errorMsg.length - 1);
        }
        onUpdate(
          TransferModel(
            status: "$errorMsg.",
            transferred: received / 1024 / 1024,
            totalSize: totalExpectedBytes / 1024 / 1024,
            progress:
                totalExpectedBytes > 0 ? received / totalExpectedBytes : 0.0,
            fileName: originalName ?? "",
            phase: currentPhase,
          ),
        );
      }
    } finally {
      try {
        onAuthDismissed?.call();
        if (_activeSink != null) {
          try {
            await _activeSink!.close();
          } catch (_) {}
          _activeSink = null;
        }
        if (v2Session != null && !v2Session.completedCleanly) {
          if (!v2Session.aborted) {
            await v2Session.abort(retainForResume: false);
          } else {
            await v2Session.abort(
              retainForResume:
                  !_isCancelled &&
                  !_isActiveTransferCancelled &&
                  !explicitRemoteCancel,
            );
          }
        }
        if (closeFutures.isNotEmpty) {
          await Future.wait(
            closeFutures.map((f) => f.catchError((_) {})),
          );
          closeFutures.clear();
        }
        for (final partial in _activePartialPaths.toList()) {
          await _safeDeleteFileAsync(partial);
        }
        _activePartialPaths.clear();
        if (_activePartialPath != null) {
          await _safeDeleteFileAsync(_activePartialPath!);
          _activePartialPath = null;
        }
        if (!identical(_closingFinalAckReader, reader)) {
          await reader.cancel();
        }
      } catch (_) {}
      if (identical(_activeV2Session, v2Session)) {
        _activeV2Session = null;
      }
      _activeAuthDismissCallback = null;
      _activeClient = null;
      _activeClientReader = null;
      _activeSink = null;
      _hasActiveTransfer = false;
      _activeTransferIsPrivateDirect = null;
      try {
        await waitForPendingRejection();
        if (!identical(_closingRejectionSocket, client) &&
            !identical(_closingFinalAckSocket, client)) {
          client.destroy();
        }
      } catch (_) {}
    }
  }

  void _handleOuterReceiverError(Object e, Function(TransferModel) onUpdate) {
    if (_isCancelled || e is TimeoutException) {
      currentPhase = TransferPhase.cancelled;
    } else if (e is SocketException) {
      currentPhase = isSocketPeerReset(e)
          ? TransferPhase.cancelled
          : TransferPhase.failed;
    } else {
      currentPhase = TransferPhase.failed;
    }

    if (_isCancelled) {
      onUpdate(
        TransferModel(
          status: _cancelReason ?? "Transfer Cancelled",
          phase: TransferPhase.cancelled,
        ),
      );
    } else if (e is SocketException) {
      onUpdate(
        TransferModel(
          status: _mapReceiverSocketError(e),
          phase: currentPhase,
        ),
      );
    } else if (e is TimeoutException) {
      onUpdate(
        TransferModel(
          status:
              "Transfer cancelled by ${_currentSenderDeviceName ?? 'the other device'}.",
          phase: TransferPhase.cancelled,
        ),
      );
    } else {
      onUpdate(
        TransferModel(
          status: "Error: $e",
          phase: currentPhase,
        ),
      );
    }
  }

  Future<void> _closeServers() async {
    try {
      await _plainServer?.close();
    } catch (_) {}
    try {
      await _secureServer?.close();
    } catch (_) {}
    _plainServer = null;
    _secureServer = null;
  }

  Future<int> _drainZeroByteFiles({
    required List<dynamic> files,
    required int currentFileIndex,
    required String saveDirectory,
    required Set<String> createdDirs,
    required List<Future<void>> closeFutures,
  }) async {
    while (currentFileIndex < files.length &&
        (files[currentFileIndex]["size"] as int) == 0) {
      if (_isCancelled || _isActiveTransferCancelled) {
        throw _activeTransferCancelReason ??
            _cancelReason ??
            'Transfer Cancelled';
      }
      final zeroMeta = files[currentFileIndex];
      final zeroPath = _resolveContainmentCheckedPath(
        saveDirectory,
        zeroMeta["path"] as String,
      );
      final parentPath = p.dirname(zeroPath);
      if (!createdDirs.contains(parentPath)) {
        await Directory(parentPath).create(recursive: true);
        createdDirs.add(parentPath);
      }
      final partialPath = '$zeroPath.daphq-partial';
      _activePartialPaths.add(partialPath);
      closeFutures.add(
        _finalizeBufferedFile(
          partialPath: partialPath,
          targetPath: zeroPath,
          bytes: Uint8List(0),
        ),
      );
      if (closeFutures.length >= 64) {
        await Future.wait(closeFutures);
        closeFutures.clear();
      }
      currentFileIndex++;
    }
    return currentFileIndex;
  }

  Future<void> _finalizeBufferedFile({
    required String partialPath,
    required String targetPath,
    required Uint8List bytes,
  }) async {
    final pf = File(partialPath);
    try {
      if (_isCancelled || _isActiveTransferCancelled) {
        await _safeDeleteFileAsync(partialPath);
        return;
      }
      await pf.writeAsBytes(bytes, flush: false);
      if (_isCancelled || _isActiveTransferCancelled) {
        await _safeDeleteFileAsync(partialPath);
        return;
      }
      await pf.rename(targetPath);
    } catch (_) {
      await _safeDeleteFileAsync(partialPath);
      rethrow;
    } finally {
      _activePartialPaths.remove(partialPath);
    }
  }

  Future<void> _finalizeStreamedFile({
    required IOSink sink,
    required String partialPath,
    required String targetPath,
  }) async {
    final pf = File(partialPath);
    try {
      await sink.close();
      if (_isCancelled || _isActiveTransferCancelled) {
        await _safeDeleteFileAsync(partialPath);
        return;
      }
      await pf.rename(targetPath);
    } catch (_) {
      await _safeDeleteFileAsync(partialPath);
      rethrow;
    } finally {
      if (identical(_activePartialPath, partialPath)) {
        _activePartialPath = null;
      }
      _activePartialPaths.remove(partialPath);
    }
  }

  static Future<void> _safeDeleteFileAsync(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) {
        await f.delete();
      }
    } catch (_) {}
  }

  static String _resolveContainmentCheckedPath(
    String saveDirectory,
    String rawRelPath,
  ) {
    final safeRel = safeRelativePath(rawRelPath);
    if (safeRel == null) {
      throw "Security: rejected an unsafe path in the transfer metadata.";
    }
    final String savePath = p.join(saveDirectory, safeRel);
    final String resolvedSavePath = p.normalize(savePath);
    if (!p.isWithin(p.normalize(saveDirectory), resolvedSavePath)) {
      throw "Security: rejected a path escaping the receive folder.";
    }
    return savePath;
  }

  static Set<String> _prepareTargetPaths(
    String saveDirectory,
    Map<String, dynamic> metadata, {
    bool allowResume = true,
    Duration resumeTtl = daphqResumeDefaultTtl,
  }) {
    final Set<String> resumedDirRoots = <String>{};
    final List<dynamic> files = metadata["files"] as List<dynamic>;
    final List<dynamic>? rawEmptyDirs = metadata["emptyDirs"] as List<dynamic>?;
    final bool hasEmptyDirs = rawEmptyDirs != null && rawEmptyDirs.isNotEmpty;
    if (files.isEmpty && !hasEmptyDirs) return resumedDirRoots;

    final String? originalName = metadata["fileName"]?.toString();
    final bool isFolder = metadata["isFolder"] == true;

    if (!isFolder && files.length == 1 && !hasEmptyDirs) {
      final safeRel = safeRelativePath(files[0]["path"] as String);
      if (safeRel == null) {
        throw "Security: rejected an unsafe path in the transfer metadata.";
      }
      final String sanitizedRoot =
          originalName != null && originalName.isNotEmpty
              ? _sanitizeFileName(originalName)
              : p.posix.split(safeRel).first;
      files[0]["path"] = _generateUniquePath(saveDirectory, sanitizedRoot);
      return resumedDirRoots;
    }

    final Map<String, String> dirRootRemap = {};
    final Set<String> reservedLower = {};
    final List<List<String>> parsedSegments = [];
    final Map<String, List<({List<String> segments, int size, String fp})>>
        fingerprintedByRawRoot =
        <String, List<({List<String> segments, int size, String fp})>>{};

    for (final fMeta in files) {
      final safeRel = safeRelativePath(fMeta["path"] as String);
      if (safeRel == null) {
        throw "Security: rejected an unsafe path in the transfer metadata.";
      }
      final segments = p.posix.split(safeRel);
      parsedSegments.add(segments);
      if (segments.length > 1) {
        final fp = fMeta["fp"] as String?;
        final size = (fMeta["size"] as num?)?.toInt() ?? 0;
        if (fp != null && fp.isNotEmpty && size > 0) {
          fingerprintedByRawRoot
              .putIfAbsent(segments.first, () => [])
              .add((segments: segments, size: size, fp: fp));
        }
      }
    }

    String? findResumableDirRoot(String rawRoot) {
      if (!allowResume) return null;
      final candidates = fingerprintedByRawRoot[rawRoot];
      if (candidates == null || candidates.isEmpty) return null;

      bool rootMatchesManifest(String candidateRoot) {
        if (reservedLower.contains(candidateRoot.toLowerCase())) return false;
        final rootDir = Directory(p.join(saveDirectory, candidateRoot));
        if (!rootDir.existsSync()) return false;
        for (final item in candidates) {
          final relUnderCandidate = <String>[
            candidateRoot,
            ...item.segments.sublist(1),
          ].join('/');
          final targetPath = p.join(saveDirectory, relUnderCandidate);
          final partialPath = '$targetPath.daphq-partial';
          if (TransferResumeStore.hasMatchingManifestSync(
            partialPath: partialPath,
            expectedFingerprint: item.fp,
            expectedTargetSize: item.size,
            ttl: resumeTtl,
          )) {
            return true;
          }
        }
        return false;
      }

      if (rootMatchesManifest(rawRoot)) return rawRoot;
      final String extension = p.posix.extension(rawRoot);
      final String base = p.posix.basenameWithoutExtension(rawRoot);
      for (int counter = 1; counter <= 16; counter++) {
        final candidate = '$base ($counter)$extension';
        final checkPath = p.join(saveDirectory, candidate);
        if (!Directory(checkPath).existsSync() &&
            !File(checkPath).existsSync()) {
          break;
        }
        if (rootMatchesManifest(candidate)) return candidate;
      }
      return null;
    }

    String remapDirRoot(String rawRoot) {
      final existing = dirRootRemap[rawRoot];
      if (existing != null) return existing;
      final resumableRoot = findResumableDirRoot(rawRoot);
      if (resumableRoot != null) {
        dirRootRemap[rawRoot] = resumableRoot;
        reservedLower.add(resumableRoot.toLowerCase());
        resumedDirRoots.add(resumableRoot);
        return resumableRoot;
      }
      final String uniqueRoot = _generateUniquePath(
        saveDirectory,
        rawRoot,
        reservedLower: reservedLower,
      );
      dirRootRemap[rawRoot] = uniqueRoot;
      reservedLower.add(uniqueRoot.toLowerCase());
      return uniqueRoot;
    }

    String allocateStandaloneFile(String rawName) {
      final String uniqueName = _generateUniquePath(
        saveDirectory,
        rawName,
        reservedLower: reservedLower,
      );
      reservedLower.add(uniqueName.toLowerCase());
      return uniqueName;
    }

    for (final segments in parsedSegments) {
      if (segments.length > 1) {
        remapDirRoot(segments.first);
      }
    }

    final Set<String> seenTargetsLower = {};
    for (int i = 0; i < files.length; i++) {
      final segments = parsedSegments[i];
      if (segments.length == 1) {
        segments[0] = allocateStandaloneFile(segments.first);
      } else {
        segments[0] = dirRootRemap[segments.first]!;
      }
      String candidateRel = segments.join('/');

      if (!seenTargetsLower.add(candidateRel.toLowerCase())) {
        final parentIdx = candidateRel.lastIndexOf('/');
        final parent =
            parentIdx >= 0 ? candidateRel.substring(0, parentIdx + 1) : '';
        final base = p.posix.basenameWithoutExtension(candidateRel);
        final ext = p.posix.extension(candidateRel);
        int counter = 1;
        String uniqueRel;
        do {
          uniqueRel = '$parent$base ($counter)$ext';
          counter++;
        } while (!seenTargetsLower.add(uniqueRel.toLowerCase()));
        candidateRel = uniqueRel;
      }

      files[i]["path"] = candidateRel;
    }

    if (hasEmptyDirs) {
      final List<String> sanitizedEmptyDirs = <String>[];
      final Set<String> seenDirsLower = <String>{};
      for (final dirEntry in rawEmptyDirs) {
        if (dirEntry is! String) {
          throw "Security: rejected an unsafe directory path in the transfer metadata.";
        }
        final safeRel = safeRelativePath(dirEntry);
        if (safeRel == null) {
          throw "Security: rejected an unsafe directory path in the transfer metadata.";
        }
        final segments = p.posix.split(safeRel);
        segments[0] = remapDirRoot(segments.first);
        // Ensure no ancestor segment (nor the leaf itself) collides with any file path.
        final resolved = <String>[];
        for (int s = 0; s < segments.length; s++) {
          String seg = segments[s];
          String prefix = resolved.isEmpty ? seg : '${resolved.join('/')}/$seg';
          int counter = 1;
          while (seenTargetsLower.contains(prefix.toLowerCase()) ||
              (s == segments.length - 1 &&
                  seenDirsLower.contains(prefix.toLowerCase()))) {
            seg = '${segments[s]} ($counter)';
            prefix = resolved.isEmpty ? seg : '${resolved.join('/')}/$seg';
            counter++;
          }
          resolved.add(seg);
        }
        final candidateDir = resolved.join('/');
        if (seenDirsLower.add(candidateDir.toLowerCase())) {
          sanitizedEmptyDirs.add(candidateDir);
        }
      }
      metadata["emptyDirs"] = sanitizedEmptyDirs;
    }
    return resumedDirRoots;
  }

  /// Sends the final `{"s":"d"}` acknowledgment and closes TLS/TCP cleanly.
  ///
  /// Waits up to 150 ms inline so normal fast transfers settle synchronously;
  /// if the sender hasn't finished reading `{"s":"d"}` yet (e.g. first 5 GHz
  /// Direct Wi-Fi TX delay), keeps the socket & Direct Wi-Fi AP alive via
  /// [_pendingFinalAckFuture] for up to 2.5 s without stalling UI completion.
  Future<void> _sendFinalAckAndClose(
    Socket client,
    BufferedSocketReader reader,
  ) async {
    if (_closingFinalAckSocket != null &&
        !identical(_closingFinalAckSocket, client)) {
      await abortPendingFinalAck();
    }
    final int seq = ++_finalAckSeq;
    _closingFinalAckSocket = client;
    _closingFinalAckReader = reader;
    _hasPendingFinalAck = true;

    void clearIfOwned() {
      if (seq == _finalAckSeq) {
        _hasPendingFinalAck = false;
        _pendingFinalAckFuture = Future<void>.value();
      }
      if (identical(_closingFinalAckSocket, client)) {
        _closingFinalAckSocket = null;
      }
      if (identical(_closingFinalAckReader, reader)) {
        _closingFinalAckReader = null;
      }
    }

    try {
      client.write('${jsonEncode({"s": "d"})}\n');
      await client.flush().timeout(
        const Duration(milliseconds: 500),
        onTimeout: () {},
      );
      await client.close().timeout(
        const Duration(milliseconds: 250),
        onTimeout: () {},
      );
      if (!reader.isClosed && !_isCancelled && seq == _finalAckSeq) {
        final inlineDone = Completer<void>();
        final inlineTimer = Timer(const Duration(milliseconds: 150), () {
          if (!inlineDone.isCompleted) inlineDone.complete();
        });
        unawaited(
          reader.closedFuture.then((_) {
            if (!inlineDone.isCompleted) inlineDone.complete();
          }),
        );
        await inlineDone.future;
        inlineTimer.cancel();
      }
      if (reader.isClosed || _isCancelled || seq != _finalAckSeq) {
        clearIfOwned();
        try {
          await reader.cancel();
        } catch (_) {}
        try {
          client.destroy();
        } catch (_) {}
        return;
      }
    } catch (_) {
      clearIfOwned();
      try {
        await reader.cancel();
      } catch (_) {}
      try {
        client.destroy();
      } catch (_) {}
      return;
    }

    Future<void> finishFinalAck() async {
      Timer? lingerTimer;
      try {
        if (!reader.isClosed && !_isCancelled && seq == _finalAckSeq) {
          final done = Completer<void>();
          lingerTimer = Timer(const Duration(milliseconds: 2500), () {
            if (!done.isCompleted) done.complete();
          });
          unawaited(
            reader.closedFuture.then((_) {
              if (!done.isCompleted) done.complete();
            }),
          );
          await done.future;
        }
      } catch (_) {
      } finally {
        lingerTimer?.cancel();
        clearIfOwned();
        try {
          await reader.cancel();
        } catch (_) {}
        try {
          client.destroy();
        } catch (_) {}
      }
    }

    final Future<void> ackLinger = finishFinalAck();
    _pendingFinalAckFuture = ackLinger;
    unawaited(ackLinger);
  }

  /// Sends a REJECTED control frame and flushes/closes TLS cleanly before destroy
  /// so the sender observes the rejection instead of racing an abrupt RST or
  /// premature Direct Wi-Fi teardown.
  Future<void> _sendRejectionAndClose(
    Socket client, {
    String? reason,
    bool backgroundLinger = false,
  }) async {
    _closingRejectionSocket = client;
    bool flushed = false;
    bool timedOut = false;
    try {
      client.write(
        '${jsonEncode({"status": "REJECTED", "reason": ?reason})}\n',
      );
      await client.flush().timeout(
        const Duration(milliseconds: 250),
        onTimeout: () {
          timedOut = true;
        },
      );
      flushed = !timedOut;
      await client.close().timeout(
        const Duration(milliseconds: 200),
        onTimeout: () {},
      );
    } catch (_) {}

    Future<void> finishClose() async {
      if (flushed) {
        await Future.any<void>(<Future<void>>[
          client.done.then<void>((_) {}, onError: (_) {}),
          Future<void>.delayed(const Duration(milliseconds: 120)),
        ]);
      }
      try {
        client.destroy();
      } catch (_) {}
      if (identical(_closingRejectionSocket, client)) {
        _closingRejectionSocket = null;
      }
    }

    if (backgroundLinger) {
      final Future<void> linger = finishClose();
      _pendingRejectionFuture = linger;
      unawaited(linger);
      return;
    }
    await finishClose();
  }

  void _abortActiveControlAndWorkers({String rejectionReason = "CANCELLED"}) {
    _activeAuthDismissCallback?.call();

    // Flush REJECTED on the control socket BEFORE aborting v2 data workers so
    // callers waiting on session end / Wi-Fi teardown don't cut L2 mid-flight.
    final activeClient = _activeClient;
    _activeClient = null;
    if (activeClient != null) {
      final Future<void> rejection =
          _sendRejectionAndClose(activeClient, reason: rejectionReason);
      _pendingRejectionFuture = rejection;
      unawaited(rejection);
    }

    unawaited(_activeV2Session?.abort(retainForResume: false));

    unawaited(_activeClientReader?.cancel());
    _activeClientReader = null;
    _activeSink?.close();
    _activeSink = null;
  }

  /// Cancels only the active transfer connection without stopping the server.
  void cancelActiveTransfer({String? reason}) {
    _isActiveTransferCancelled = true;
    _activeTransferCancelReason = reason;
    _abortActiveControlAndWorkers();
  }

  /// Stops the receiver server and cancels any active transfer.
  void stop({String? reason}) {
    _isCancelled = true;
    _cancelReason = reason;
    _isActiveTransferCancelled = true;
    _activeTransferCancelReason = reason;
    unawaited(abortPendingFinalAck());
    _abortActiveControlAndWorkers();
    _plainServer?.close();
    _secureServer?.close();
    _plainServer = null;
    _secureServer = null;
  }

  String _mapReceiverSocketError(SocketException e) {
    if (isSocketPeerReset(e)) {
      return "Transfer cancelled by ${_currentSenderDeviceName ?? 'the other device'}.";
    } else {
      return "Connection lost. Please check your Wi-Fi or Hotspot connection.";
    }
  }

  static String? safeRelativePath(String raw) {
    if (raw.isEmpty || raw.contains('\x00')) return null;
    final unified = raw.replaceAll(r'\', '/');
    if (unified.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(unified)) {
      return null;
    }
    final normalized = p.posix.normalize(unified);
    if (p.posix.isAbsolute(normalized) ||
        normalized == '.' ||
        normalized == '..' ||
        normalized.startsWith('../')) {
      return null;
    }
    final safeSegments = <String>[];
    for (final segment in p.posix.split(normalized)) {
      if (segment.isEmpty || segment == '..' || segment == '.') return null;
      final cleaned = _sanitizeFileName(segment);
      if (cleaned.isEmpty) return null;
      safeSegments.add(cleaned);
    }
    if (safeSegments.isEmpty) return null;
    return safeSegments.join('/');
  }

  static String _sanitizeFileName(String name) {
    // Strip ASCII control characters (0x00-0x1F) and Windows-illegal characters,
    // then trim trailing spaces/dots (which Win32 silently drops and can mask
    // reserved device names like "CON " or cause "Report." to overwrite "Report").
    String sanitized = name
        .replaceAll(RegExp(r'[\x00-\x1F<>:"/\\|?*]'), '_')
        .replaceAll(RegExp(r'[. ]+$'), '');

    final reserved = RegExp(
      r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\..*)?$',
      caseSensitive: false,
    );
    if (reserved.hasMatch(sanitized)) {
      sanitized = "file_$sanitized";
    }

    if (sanitized.isEmpty || sanitized.trim().replaceAll('.', '').isEmpty) {
      sanitized = "received_file_${++_fallbackNameCounter}";
    }

    return sanitized;
  }

  static String _generateUniquePath(
    String dir,
    String name, {
    Set<String>? reservedLower,
  }) {
    bool isTaken(String candidate) {
      if (reservedLower != null &&
          reservedLower.contains(candidate.toLowerCase())) {
        return true;
      }
      final String checkPath = p.join(dir, candidate);
      return File(checkPath).existsSync() || Directory(checkPath).existsSync();
    }

    if (!isTaken(name)) return name;

    final String extension = p.posix.extension(name);
    final String base = p.posix.basenameWithoutExtension(name);
    int counter = 1;
    while (true) {
      final String newName = '$base ($counter)$extension';
      if (!isTaken(newName)) return newName;
      counter++;
    }
  }
}
