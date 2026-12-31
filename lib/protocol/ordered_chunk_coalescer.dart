import 'dart:collection';
import 'dart:typed_data';

import '../core/utils/interval_range_merger.dart';

/// Contiguous byte range dequeued from [V2OrderedChunkCoalescer] for sequential
/// disk flush.
class CoalescedChunkBatch {
  const CoalescedChunkBatch({required this.offset, required this.bytes});

  final int offset;
  final Uint8List bytes;
}

/// Orders out-of-order multi-stream chunks and merges contiguous offsets into
/// large sequential write batches up to `maxBatchBytes`.
class V2OrderedChunkCoalescer {
  final SplayTreeMap<int, Uint8List> _chunks = SplayTreeMap<int, Uint8List>();
  final List<({int start, int end})> _flushedRanges =
      <({int start, int end})>[];
  int _pendingBytes = 0;

  int get pendingBytes => _pendingBytes;
  bool get isEmpty => _chunks.isEmpty;

  int get nextInOrderOffset =>
      _flushedRanges.isNotEmpty && _flushedRanges.first.start == 0
          ? _flushedRanges.first.end
          : 0;

  void seedFlushedPrefix(int verifiedOffset) {
    if (verifiedOffset <= 0) return;
    _recordFlushedRange(0, verifiedOffset);
  }

  void enqueue(
    int offset,
    Uint8List data, {
    void Function(Uint8List replaced)? onReplaced,
  }) {
    final existing = _chunks[offset];
    if (existing != null) {
      _pendingBytes -= existing.length;
      onReplaced?.call(existing);
    }
    _chunks[offset] = data;
    _pendingBytes += data.length;
  }

  /// Dequeues contiguous chunks starting at `nextInOrderOffset` (or the lowest
  /// queued offset when [allowOutOfOrderFallback] is `true`) without allocating
  /// or copying a combined buffer when chunks are already large.
  ({int offset, List<Uint8List> parts, int totalBytes})? takeNextPartsList({
    int maxBatchBytes = 8 * 1024 * 1024,
    bool allowOutOfOrderFallback = false,
  }) {
    if (_chunks.isEmpty) return null;
    final inOrder = nextInOrderOffset;
    final int startOffset;
    if (_chunks.containsKey(inOrder)) {
      startOffset = inOrder;
    } else if (allowOutOfOrderFallback) {
      startOffset = _chunks.firstKey()!;
    } else {
      return null;
    }

    int cursor = startOffset;
    int totalLen = 0;
    final parts = <Uint8List>[];
    while (true) {
      final next = _chunks[cursor];
      if (next == null) break;
      if (parts.isNotEmpty && totalLen + next.length > maxBatchBytes) {
        break;
      }
      _chunks.remove(cursor);
      _pendingBytes -= next.length;
      parts.add(next);
      totalLen += next.length;
      cursor += next.length;
    }

    _recordFlushedRange(startOffset, cursor);
    return (offset: startOffset, parts: parts, totalBytes: totalLen);
  }

  CoalescedChunkBatch? takeNextBatch({
    int maxBatchBytes = 4 * 1024 * 1024,
    bool allowOutOfOrderFallback = false,
  }) {
    final res = takeNextPartsList(
      maxBatchBytes: maxBatchBytes,
      allowOutOfOrderFallback: allowOutOfOrderFallback,
    );
    if (res == null) return null;
    final parts = res.parts;
    if (parts.length == 1) {
      return CoalescedChunkBatch(offset: res.offset, bytes: parts.first);
    }

    final combined = Uint8List(res.totalBytes);
    var pos = 0;
    for (final part in parts) {
      combined.setAll(pos, part);
      pos += part.length;
    }
    return CoalescedChunkBatch(offset: res.offset, bytes: combined);
  }

  void clear({void Function(Uint8List chunk)? onDiscard}) {
    if (onDiscard != null && _chunks.isNotEmpty) {
      for (final chunk in _chunks.values) {
        onDiscard(chunk);
      }
    }
    _chunks.clear();
    _flushedRanges.clear();
    _pendingBytes = 0;
  }

  void _recordFlushedRange(int start, int end) {
    if (end <= start) return;
    IntervalRangeMerger.insertAndMerge(
      _flushedRanges,
      start,
      end - start,
      rejectOverlap: false,
    );
  }
}
