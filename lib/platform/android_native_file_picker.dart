import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Zero-copy Android native file/photo/video picker bridge.
///
/// Delegates to `NativeFilePickerHandler` (`com.omarafifi.daphq/native_picker`),
/// which resolves local shared-storage `content://` URIs directly to real file
/// paths in ~1 ms without duplicating multi-GB files into app cache. Returns
/// `null` when unavailable so callers can transparently fall back to
/// `FilePicker.pickFiles`.
class AndroidNativeFilePicker {
  AndroidNativeFilePicker._();

  static const MethodChannel _channel = MethodChannel(
    'com.omarafifi.daphq/native_picker',
  );

  static Future<List<String>?> pickFiles({required FileType type}) async {
    if (!Platform.isAndroid) return null;

    final String typeArg = switch (type) {
      FileType.image => 'image',
      FileType.video => 'video',
      _ => 'any',
    };

    try {
      final raw = await _channel.invokeMethod<List<dynamic>>(
        'pickFiles',
        <String, dynamic>{'type': typeArg},
      );
      if (raw == null) return const <String>[];
      return raw.whereType<String>().where((p) => p.isNotEmpty).toList();
    } on PlatformException catch (e) {
      if (e.code == 'ALREADY_ACTIVE') {
        return const <String>[];
      }
      if (e.code == 'RESOLVE_FAILED') {
        throw e.message ?? 'Could not access the selected file.';
      }
      debugPrint('AndroidNativeFilePicker fallback (${e.code}): ${e.message}');
      return null;
    } on MissingPluginException {
      return null;
    } catch (e) {
      debugPrint('AndroidNativeFilePicker unexpected fallback: $e');
      return null;
    }
  }
}
