import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

/// Opens a local directory in the host OS file manager without pulling Flutter
/// Material UI dependencies into service or cubit layers.
class OsFolderOpener {
  OsFolderOpener._();

  static const MethodChannel _fileManagerChannel = MethodChannel(
    'com.omarafifi.daphq/file_manager',
  );

  /// Opens [folderPath] in the native file explorer/manager.
  ///
  /// When [createIfMissing] is `true`, creates the directory before opening.
  /// Throws a [FileSystemException] if the directory does not exist and
  /// [createIfMissing] is `false`.
  static Future<void> openFolder(
    String folderPath, {
    bool createIfMissing = false,
  }) async {
    final dir = Directory(folderPath);
    if (!await dir.exists()) {
      if (createIfMissing) {
        await dir.create(recursive: true);
      } else {
        throw FileSystemException('Folder not found', folderPath);
      }
    }
    final String normalized = Platform.isWindows
        ? p.normalize(folderPath).replaceAll('/', '\\')
        : p.normalize(folderPath);

    if (Platform.isWindows) {
      await Process.run('explorer.exe', [normalized]);
    } else if (Platform.isMacOS) {
      await Process.run('open', [normalized]);
    } else if (Platform.isLinux) {
      await Process.run('xdg-open', [normalized]);
    } else if (Platform.isAndroid) {
      await _fileManagerChannel.invokeMethod('openFolder', {
        'path': normalized,
      });
    }
  }
}
