import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'transfer_buffer_pool.dart';
import 'v2_protocol_framing.dart';

/// A prefetched tiny-file frame whose payload bytes are already loaded into
/// [buffer] starting at [daphqFrameHeaderSize] (`buffer[20 .. frameLength)`).
class PrefetchedTinyFrame {
  const PrefetchedTinyFrame({
    required this.task,
    required this.buffer,
    required this.frameLength,
  });

  final ChunkTask task;
  final Uint8List buffer;
  final int frameLength;
}

/// Either a prefetched tiny-file frame ready to header-stamp and send, or a
/// regular [ChunkTask] for a larger file to be read sequentially via `RandomAccessFile`.
class SenderWorkItem {
  const SenderWorkItem.prefetched(this.prefetchedFuture) : chunkTask = null;
  const SenderWorkItem.chunk(this.chunkTask) : prefetchedFuture = null;

  final Future<PrefetchedTinyFrame>? prefetchedFuture;
  final ChunkTask? chunkTask;
}

/// Bounded asynchronous read-ahead prefetcher for tiny files (`<= 64 KB`).
///
/// Hides Windows NTFS / antivirus `CreateFile` and Android FUSE open latency
/// behind active network flushes by keeping up to [maxConcurrentPrefetch]
/// tiny-file opens in flight, using a shared small-slab buffer queue so
/// prefetched payloads require zero extra copies and zero unbounded RAM.
class TinyFilePrefetcher {
  TinyFilePrefetcher({
    required this.stealer,
    required this.sharedSmallSlabs,
    this.maxConcurrentPrefetch = 12,
    this.tinyFileMaxBytes = daphqSmallFramePayloadBytes,
    this.smallSlabBytes = daphqSmallFramePayloadBytes + daphqFrameHeaderSize,
    this.maxSharedSmallSlabs = 160,
  });

  final ChunkWorkStealer stealer;
  final ListQueue<Uint8List> sharedSmallSlabs;
  final int maxConcurrentPrefetch;
  final int tinyFileMaxBytes;
  final int smallSlabBytes;
  final int maxSharedSmallSlabs;

  final ListQueue<Future<PrefetchedTinyFrame>> _queue =
      ListQueue<Future<PrefetchedTinyFrame>>();
  bool _cancelled = false;
  int _prefetchedFiles = 0;

  int get prefetchedFiles => _prefetchedFiles;
  int get queuedCount => _queue.length;

  /// Fills the bounded prefetch queue while upcoming files are tiny (`<= 64 KB`).
  void prime() {
    if (_cancelled) return;
    while (_queue.length < maxConcurrentPrefetch &&
        stealer.peekNextIsTiny(tinyFileMaxBytes)) {
      final task = stealer.nextTask();
      if (task == null) break;
      final Future<PrefetchedTinyFrame> fut = _startPrefetch(task);
      // Keep error observed so cancelling before a worker claims this future
      // never leaks an unhandled Zone exception.
      unawaited(fut.then<void>((_) {}, onError: (_) {}));
      _queue.addLast(fut);
    }
  }

  /// Returns the next work item for a sender worker: either a prefetched tiny
  /// file future (refilling the queue immediately) or a normal large-file
  /// [ChunkTask], or `null` when all work is exhausted.
  SenderWorkItem? takeNext() {
    if (_cancelled) return null;
    if (_queue.isEmpty && stealer.peekNextIsTiny(tinyFileMaxBytes)) {
      prime();
    }
    if (_queue.isNotEmpty) {
      final next = _queue.removeFirst();
      prime();
      return SenderWorkItem.prefetched(next);
    }
    final chunk = stealer.nextTask();
    if (chunk == null) return null;
    return SenderWorkItem.chunk(chunk);
  }

  Future<PrefetchedTinyFrame> _startPrefetch(ChunkTask task) async {
    final int frameLen = daphqFrameHeaderSize + task.length;
    final Uint8List buf = sharedSmallSlabs.isNotEmpty
        ? sharedSmallSlabs.removeFirst()
        : Uint8List(smallSlabBytes);

    RandomAccessFile? raf;
    bool ownershipTransferred = false;
    try {
      if (_cancelled) {
        throw 'Transfer Cancelled';
      }
      raf = await File(task.absPath).open(mode: FileMode.read);
      if (_cancelled) {
        throw 'Transfer Cancelled';
      }
      int totalRead = 0;
      while (totalRead < task.length) {
        final readCount = await raf.readInto(
          buf,
          daphqFrameHeaderSize + totalRead,
          frameLen,
        );
        if (readCount <= 0) break;
        totalRead += readCount;
      }
      if (totalRead != task.length) {
        throw "File '${p.basename(task.absPath)}' changed on disk during transfer.";
      }
      if (_cancelled) {
        throw 'Transfer Cancelled';
      }
      _prefetchedFiles++;
      ownershipTransferred = true;
      return PrefetchedTinyFrame(
        task: task,
        buffer: buf,
        frameLength: frameLen,
      );
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
      if (!ownershipTransferred &&
          !_cancelled &&
          buf.length == smallSlabBytes &&
          sharedSmallSlabs.length < maxSharedSmallSlabs) {
        sharedSmallSlabs.addLast(buf);
      }
    }
  }

  /// Cancels prefetching immediately and ensures unclaimed prefetched buffers
  /// are dropped safely without leaking unhandled errors.
  void cancel() {
    _cancelled = true;
    while (_queue.isNotEmpty) {
      final fut = _queue.removeFirst();
      unawaited(fut.then<void>((_) {}, onError: (_) {}));
    }
  }
}
