import '../core/app_constants.dart';

/// Shared EMA-smoothed throughput tracker used by both sender and receiver
/// transfer loops.
class TransferSpeedTracker {
  TransferSpeedTracker({
    DateTime Function()? nowProvider,
    this.intervalMs = AppConstants.speedUpdateIntervalMs,
    this.alpha = 0.35,
  }) : _nowProvider = nowProvider ?? DateTime.now {
    _lastEmit = _nowProvider();
  }

  final DateTime Function() _nowProvider;
  final int intervalMs;
  final double alpha;

  late DateTime _lastEmit;
  int _bytesSinceEmit = 0;
  double? _smoothedMbps;

  void recordBytes(
    int deltaBytes,
    String activeFileName,
    void Function(double speedMbps, String activeFileName) onEmit,
  ) {
    if (deltaBytes > 0) {
      _bytesSinceEmit += deltaBytes;
    }
    final now = _nowProvider();
    final elapsedMs = now.difference(_lastEmit).inMilliseconds;
    if (elapsedMs < intervalMs || elapsedMs <= 0) {
      return;
    }

    final instantMbps =
        (_bytesSinceEmit / (1024 * 1024)) / (elapsedMs / 1000.0);
    _smoothedMbps = _smoothedMbps == null
        ? instantMbps
        : (alpha * instantMbps) + ((1.0 - alpha) * _smoothedMbps!);
    _bytesSinceEmit = 0;
    _lastEmit = now;
    onEmit(_smoothedMbps!, activeFileName);
  }
}
