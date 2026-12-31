/// Pure-Dart half-open byte interval `[start, end)` merger shared by the
/// receiver chunk coalescer and per-file range verifier.
class IntervalRangeMerger {
  IntervalRangeMerger._();

  /// Inserts `[start, start + length)` into a sorted, disjoint [ranges] list,
  /// coalescing touching (or overlapping when [rejectOverlap] is `false`)
  /// neighbors in place.
  static void insertAndMerge(
    List<({int start, int end})> ranges,
    int start,
    int length, {
    required bool rejectOverlap,
  }) {
    if (length <= 0) return;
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
}
