import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/utils/interval_range_merger.dart';
import 'ordered_chunk_coalescer.dart';
import 'transfer_resume_store.dart';

/// Per-file receiver write pipeline for Daphq v2 multi-stream transfers.
///
/// Validates non-overlapping byte intervals, coalesces out-of-order chunks,
/// writes atomically via `.daphq-partial -> rename` (with a direct-write fast
/// path for `<= 64 KB` complete tiny files), and retains resumable `.daphq-resume`
/// manifests on unexpected network drops.
class ParallelFileTarget {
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
  final void Function(String path)? onPartialRetained;
  final Future<void> Function(String dirPath) ensureParentDir;
  final void Function(int bytes)? onBytesWritten;
  final void Function()? onDiskActivity;
  final void Function(Uint8List payload)? onPayloadConsumed;
  final void Function()? onPumpStarted;
  final void Function()? onPumpFinished;
  final bool Function()? shouldFallbackOutOfOrder;
  final void Function(Object error)? onWriteError;

  int bytesReceived = 0;
  int _writtenBytes = 0;
  final List<({int start, int end})> _writtenRanges =
      <({int start, int end})>[];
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

  bool get isFinalized => _finalized;

  void markAborted() {
    _aborted = true;
  }

  /// Contiguous byte prefix `[0 .. end)` durably written to `_raf` on disk.
  int get flushedContiguousEnd =>
      _diskWrittenRanges.isNotEmpty && _diskWrittenRanges.first.start == 0
          ? _diskWrittenRanges.first.end
          : 0;

  ParallelFileTarget({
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
    this.onPartialRetained,
    required this.ensureParentDir,
    this.onBytesWritten,
    this.onDiskActivity,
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
    } else if (initialVerifiedOffset > 0 &&
        initialVerifiedOffset < targetSize) {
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

  void _recordRangeAndMerge(int start, int length) {
    IntervalRangeMerger.insertAndMerge(
      _writtenRanges,
      start,
      length,
      rejectOverlap: true,
    );
    bytesReceived += length;
  }

  void _recordDiskWrittenRange(int start, int length) {
    if (length <= 0) return;
    IntervalRangeMerger.insertAndMerge(
      _diskWrittenRanges,
      start,
      length,
      rejectOverlap: false,
    );
  }

  void validateAndRecordChunk(int offset, int length) {
    if (_aborted || length == 0) return;
    if (_finalized) {
      throw const FormatException('Received chunk for already finalized file');
    }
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
    if (data.isEmpty) {
      onPayloadConsumed?.call(data);
      return;
    }
    if (_aborted || _finalized) {
      onPayloadConsumed?.call(data);
      onBytesWritten?.call(data.length);
      return;
    }
    if (_writeError != null) {
      onPayloadConsumed?.call(data);
      onBytesWritten?.call(data.length);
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

          // Fast path for tiny files (<= 64 KB) whose complete payload is
          // already in memory in one contiguous batch.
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
              final pf = File(partialPath);
              if (!await pf.exists()) {
                throw FileSystemException(
                  'Partial file missing during resume',
                  partialPath,
                );
              }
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
            onDiskActivity?.call();
          }
          if (_aborted) break;
          _writtenBytes += batch.totalBytes;
          _lastWriteCursor = batch.offset + batch.totalBytes;
          onBytesWritten?.call(batch.totalBytes);

          if (_isAllBytesRecorded &&
              _coalescer.isEmpty &&
              _writtenBytes == targetSize &&
              _raf != null) {
            onDiskActivity?.call();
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
      // If 100% of bytes were already flushed to disk and only a transient
      // network drop (`retainForResume: true`) interrupted `_raf!.close()`
      // before `rename()`, finalize cleanly instead of deleting a completely
      // received file!
      if (retainForResume &&
          targetSize > 0 &&
          verifiedPrefix == targetSize &&
          _writeError == null) {
        try {
          if (await File(partialPath).exists()) {
            await File(partialPath).rename(targetPath);
            await TransferResumeStore.deleteManifestOnly(partialPath);
            _finalized = true;
            onPartialFinalized(partialPath);
            return;
          }
        } catch (_) {}
      }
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
          onPartialRetained?.call(partialPath);
          onPartialFinalized(partialPath);
          return;
        }
      }
      await TransferResumeStore.deletePartialAndManifest(partialPath);
      onPartialFinalized(partialPath);
    }
  }

  /// Releases in-memory buffers and file handles without touching disk files
  /// or emitting `onPartialFinalized`, used when handing off an unused isolate
  /// session to a main-isolate fallback session on the same resumed partials.
  Future<void> closeWithoutDiskCleanup() async {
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
  }
}
