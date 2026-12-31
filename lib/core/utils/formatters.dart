/// Pure-Dart formatting and display-text utilities shared across domain,
/// persistence, and presentation layers (zero Flutter UI dependencies).
class DaphqFormatters {
  DaphqFormatters._();

  /// Formats a size given in megabytes as `X.XX GB` (when `>= 1024 MB`) or
  /// `X.X MB`.
  static String formatSizeMB(double sizeMB) {
    if (sizeMB >= 1024) {
      return '${(sizeMB / 1024).toStringAsFixed(2)} GB';
    }
    return '${sizeMB.toStringAsFixed(1)} MB';
  }

  /// Formats an epoch-millisecond timestamp relative to [now].
  ///
  /// When [useHourRelativeToday] is `true`, same-day times render as `3h ago`;
  /// otherwise they render as `HH:mm`.
  static String formatRelativeTimestamp(
    int timestampMs, {
    DateTime? now,
    DateTime? yesterday,
    bool useHourRelativeToday = false,
  }) {
    if (timestampMs <= 0) return '';
    final date = DateTime.fromMillisecondsSinceEpoch(timestampMs);
    final refNow = now ?? DateTime.now();
    final diff = refNow.difference(date);
    final prevDay = yesterday ?? refNow.subtract(const Duration(days: 1));

    if (diff.isNegative || diff.inMinutes < 1) {
      return 'Just now';
    }
    if (diff.inHours < 1) {
      return '${diff.inMinutes}m ago';
    }
    if (diff.inDays < 1 && date.day == refNow.day) {
      if (useHourRelativeToday) {
        return '${diff.inHours}h ago';
      }
      return '${date.hour.toString().padLeft(2, '0')}:${date.minute.toString().padLeft(2, '0')}';
    }
    if (date.year == prevDay.year &&
        date.month == prevDay.month &&
        date.day == prevDay.day) {
      return 'Yesterday';
    }
    return '${date.day}/${date.month}/${date.year}';
  }

  /// Formats an integer count compactly (`1500` -> `1.5K`, `1200000` -> `1.2M`).
  static String formatCompactCount(int count) {
    if (count >= 1000000) return '${(count / 1000000).toStringAsFixed(1)}M';
    if (count >= 1000) return '${(count / 1000).toStringAsFixed(1)}K';
    return count.toString();
  }

  /// Formats a completed transfer duration (`5.2` -> `5.2s`, `75.0` -> `1m 15s`).
  static String formatCompletedTime(String totalTimeStr) {
    final double totalSeconds = double.tryParse(totalTimeStr) ?? 0.0;
    if (totalSeconds < 60) {
      return '${totalSeconds.toStringAsFixed(1)}s';
    }
    final int secs = totalSeconds.round();
    final int hours = secs ~/ 3600;
    final int mins = (secs % 3600) ~/ 60;
    final int remSecs = secs % 60;
    if (hours > 0) return '${hours}h ${mins}m ${remSecs}s';
    return '${mins}m ${remSecs}s';
  }

  /// Formats a remaining transfer ETA in seconds.
  static String formatEtaSeconds(double totalSeconds) {
    if (totalSeconds <= 0 || totalSeconds.isNaN || totalSeconds.isInfinite) {
      return '0s';
    }
    if (totalSeconds < 1.0) return '< 1s';
    final int secs = totalSeconds.round();
    final int hours = secs ~/ 3600;
    final int mins = (secs % 3600) ~/ 60;
    final int remSecs = secs % 60;
    if (hours > 0) return '${hours}h ${mins}m';
    if (mins > 0) return '${mins}m ${remSecs}s';
    return '${remSecs}s';
  }

  /// Extracts a human-readable leaf name from a Windows or POSIX path.
  static String extractDisplayName(String path) {
    final trimmed = path.replaceAll(RegExp(r'[\\/]+$'), '');
    if (trimmed.isEmpty) return path;
    final parts = trimmed.split(RegExp(r'[\\/]+'));
    return parts.isEmpty ? path : parts.last;
  }

  /// Inserts a balanced newline near the midpoint of `$prefix$suffix`
  /// (preferring path separators or spaces) when length exceeds [threshold].
  static String balanceText(String prefix, String suffix, {int threshold = 30}) {
    final String fullText = '$prefix$suffix';
    if (fullText.length <= threshold) {
      return fullText;
    }

    final int center = fullText.length ~/ 2;
    int bestIndex = -1;
    int minDiff = fullText.length;

    for (int i = 0; i < fullText.length; i++) {
      final char = fullText[i];
      if (char == '/' || char == '\\' || char == ' ') {
        final int diff = (i - center).abs();
        if (diff < minDiff) {
          minDiff = diff;
          bestIndex = i;
        }
      }
    }

    if (bestIndex != -1 && minDiff < (fullText.length * 0.35)) {
      final char = fullText[bestIndex];
      if (char == '/' || char == '\\') {
        return '${fullText.substring(0, bestIndex + 1)}\n${fullText.substring(bestIndex + 1)}';
      } else {
        return '${fullText.substring(0, bestIndex)}\n${fullText.substring(bestIndex + 1)}';
      }
    }

    return '${fullText.substring(0, center)}\n${fullText.substring(center)}';
  }
}
