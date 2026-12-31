import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'app_cache_service.dart';

/// Unified Android Share-Intent intake & cache-cleanup service.
///
/// Consolidates the former `SharingService` and `NativeShareService` without
/// coupling to `BuildContext` or `TransferCubit` (eliminating circular imports).
class AndroidShareIntakeService {
  AndroidShareIntakeService._();

  static const EventChannel _stream = EventChannel(
    'com.omarafifi.daphq/share_stream',
  );
  static const MethodChannel _channel = MethodChannel(
    'com.omarafifi.daphq/share_manager',
  );

  static final List<String> _buffer = <String>[];
  static Timer? _flushTimer;
  static StreamSubscription<dynamic>? _subscription;
  static void Function(bool isAdding)? _onAddingChanged;
  static bool Function()? _isClosed;
  static int _initEpoch = 0;

  static Future<void> init({
    required void Function(List<String> paths) onPathsReceived,
    required void Function(bool isAdding) onAddingChanged,
    required void Function(String fileName) onCopyError,
    required bool Function() isClosed,
  }) async {
    if (!Platform.isAndroid) return;

    final int epoch = ++_initEpoch;
    _onAddingChanged = onAddingChanged;
    _isClosed = isClosed;
    _flushTimer?.cancel();
    _flushTimer = null;
    _buffer.clear();
    final existingSub = _subscription;
    _subscription = null;
    await existingSub?.cancel();
    if (epoch != _initEpoch || isClosed()) return;

    void flushBuffer() {
      _flushTimer?.cancel();
      _flushTimer = null;
      if (epoch != _initEpoch || isClosed()) {
        _buffer.clear();
        return;
      }
      if (_buffer.isNotEmpty) {
        final pathsToProcess = List<String>.from(_buffer);
        _buffer.clear();
        onPathsReceived(pathsToProcess);
      }
    }

    void scheduleFlush() {
      if (_flushTimer?.isActive ?? false) return;
      _flushTimer = Timer(const Duration(milliseconds: 200), () {
        _flushTimer = null;
        flushBuffer();
      });
    }

    _subscription = _stream.receiveBroadcastStream().listen(
      (dynamic event) {
        if (epoch != _initEpoch || isClosed()) return;
        if (event is String) {
          if (event.startsWith('{') && event.contains('"status"')) {
            try {
              final json = jsonDecode(event);
              if (json['status'] == 'start') {
                onAddingChanged(true);
              } else if (json['status'] == 'done') {
                debugPrint('AndroidShareIntakeService: All files processed.');
                flushBuffer();
                onAddingChanged(false);
              } else if (json['status'] == 'cancelled') {
                _flushTimer?.cancel();
                _flushTimer = null;
                _buffer.clear();
                onAddingChanged(false);
              } else if (json['status'] == 'error') {
                final name = json['name']?.toString() ?? 'file';
                onCopyError(name);
              }
            } catch (e) {
              debugPrint('AndroidShareIntakeService JSON error: $e');
            }
          } else {
            _buffer.add(event);
            scheduleFlush();
          }
        }
      },
      onError: (dynamic error) {
        if (epoch == _initEpoch && !isClosed()) {
          onAddingChanged(false);
        }
        debugPrint('AndroidShareIntakeService stream error: $error');
      },
    );

    // Ask native if the app was launched from a share intent; if not, clean stale cache.
    try {
      final bool wasLaunchedFromShare =
          await _channel.invokeMethod<bool>('wasLaunchedFromShare') ?? false;
      if (epoch != _initEpoch || isClosed()) return;
      if (!wasLaunchedFromShare) {
        unawaited(AppCacheService.clearAppCache());
        await _channel.invokeMethod<void>('cleanShareCache');
      }
    } catch (e) {
      if (epoch != _initEpoch || isClosed()) return;
      debugPrint('Failed to check share launch status: $e');
      unawaited(AppCacheService.clearAppCache());
      try {
        await _channel.invokeMethod<void>('cleanShareCache');
      } catch (_) {}
    }
  }

  static Future<void> cancel() async {
    try {
      _flushTimer?.cancel();
      _flushTimer = null;
      _buffer.clear();
      if (_isClosed?.call() != true) {
        _onAddingChanged?.call(false);
      }
      await _channel.invokeMethod<void>('cancelShare');
      debugPrint('AndroidShareIntakeService: Cancelled ongoing share operation.');
    } catch (e) {
      debugPrint('AndroidShareIntakeService cancel error: $e');
    }
  }

  static Future<void> dispose() async {
    _initEpoch++;
    _flushTimer?.cancel();
    _flushTimer = null;
    _buffer.clear();
    _onAddingChanged = null;
    _isClosed = null;
    final existingSub = _subscription;
    _subscription = null;
    await existingSub?.cancel();
  }
}
