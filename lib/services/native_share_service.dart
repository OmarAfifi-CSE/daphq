import 'dart:async';
import 'dart:convert';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../cubits/transfer_cubit.dart';
import 'package:material_ui/material_ui.dart';

class NativeShareService {
  static const EventChannel _stream = EventChannel(
    'com.omarafifi.daphq/share_stream',
  );
  static const MethodChannel _channel = MethodChannel(
    'com.omarafifi.daphq/share_manager',
  );

  static final List<String> _buffer = [];
  static Timer? _flushTimer;
  static StreamSubscription<dynamic>? _subscription;
  static TransferCubit? _activeCubit;

  static void init(BuildContext context) {
    final cubit = context.read<TransferCubit>();
    _activeCubit = cubit;
    _flushTimer?.cancel();
    _flushTimer = null;
    _subscription?.cancel();
    _subscription = _stream.receiveBroadcastStream().listen(
      (dynamic event) {
        if (cubit.isClosed) return;
        if (event is String) {
          if (event.startsWith('{') && event.contains('"status"')) {
            try {
              final json = jsonDecode(event);
              if (json['status'] == 'start') {
                cubit.setExternalShareAdding(true);
              } else if (json['status'] == 'done') {
                debugPrint('NativeShareService: All files processed.');
                _flushBuffer(cubit);
                cubit.setExternalShareAdding(false);
              } else if (json['status'] == 'cancelled') {
                _flushTimer?.cancel();
                _flushTimer = null;
                _buffer.clear();
                cubit.setExternalShareAdding(false);
              } else if (json['status'] == 'error') {
                // Plan T-015: the native layer could not copy this file.
                final name = json['name']?.toString() ?? 'file';
                cubit.reportShareCopyError(name);
              }
            } catch (e) {
              debugPrint('NativeShareService JSON Error: $e');
            }
          } else {
            // It's a file path
            _buffer.add(event);
            _scheduleFlush(cubit);
          }
        }
      },
      onError: (dynamic error) {
        if (!cubit.isClosed) {
          cubit.setExternalShareAdding(false);
        }
        debugPrint('NativeShareService Error: $error');
      },
    );
  }

  static void _scheduleFlush(TransferCubit cubit) {
    if (_flushTimer?.isActive ?? false) return;
    _flushTimer = Timer(const Duration(milliseconds: 200), () {
      _flushTimer = null;
      _flushBuffer(cubit);
    });
  }

  static void _flushBuffer(TransferCubit cubit) {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_buffer.isNotEmpty && !cubit.isClosed) {
      final pathsToProcess = List<String>.from(_buffer);
      _buffer.clear();
      cubit.addSelectedPaths(pathsToProcess, showLoading: false);
    }
  }

  static Future<void> cancel() async {
    try {
      _flushTimer?.cancel();
      _flushTimer = null;
      _buffer.clear();
      final cubit = _activeCubit;
      if (cubit != null && !cubit.isClosed) {
        cubit.setExternalShareAdding(false);
      }
      await _channel.invokeMethod('cancelShare');
      debugPrint('NativeShareService: Cancelled ongoing share operation.');
    } catch (e) {
      debugPrint('NativeShareService Cancel Error: $e');
    }
  }

  static Future<void> dispose() async {
    _flushTimer?.cancel();
    _flushTimer = null;
    _buffer.clear();
    _activeCubit = null;
    await _subscription?.cancel();
    _subscription = null;
  }
}
