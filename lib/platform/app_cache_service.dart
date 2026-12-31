import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

/// Cleans temporary mobile picker/share staging caches safely outside `main.dart`.
class AppCacheService {
  AppCacheService._();

  static Future<void> clearAppCache() async {
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        await FilePicker.clearTemporaryFiles();

        final tempDir = await getTemporaryDirectory();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
          await tempDir.create();
        }
        debugPrint('AppCacheService: App cache cleared successfully.');
      } catch (e) {
        debugPrint('AppCacheService: Failed to clear app cache: $e');
      }
    }
  }
}
