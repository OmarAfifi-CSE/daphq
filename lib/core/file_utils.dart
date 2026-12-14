import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;

class FileUtils {
  static const MethodChannel _fileManagerChannel = MethodChannel(
    'com.omarafifi.daphq/file_manager',
  );

  /// Formats a size given in megabytes as `X.XX GB` (when `>= 1024 MB`) or
  /// `X.X MB`.
  static String formatSizeMB(double sizeMB) {
    if (sizeMB >= 1024) {
      return '${(sizeMB / 1024).toStringAsFixed(2)} GB';
    }
    return '${sizeMB.toStringAsFixed(1)} MB';
  }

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

  static IconData getFileIcon(String fileName) {
    final ext = p.extension(fileName).toLowerCase();
    switch (ext) {
      case '.jpg':
      case '.jpeg':
      case '.png':
      case '.gif':
      case '.webp':
      case '.heic':
        return Icons.photo_library_rounded; // More premium than basic image
      case '.mp4':
      case '.mkv':
      case '.avi':
      case '.mov':
      case '.webm':
        return Icons.smart_display_rounded; // Sleek TV/Play icon
      case '.mp3':
      case '.wav':
      case '.m4a':
      case '.flac':
      case '.ogg':
        return Icons.headphones_rounded; // Premium audio feel
      case '.pdf':
        return Icons.picture_as_pdf_rounded;
      case '.doc':
      case '.docx':
      case '.txt':
      case '.rtf':
      case '.md':
        return Icons.notes_rounded;
      case '.zip':
      case '.rar':
      case '.7z':
      case '.tar':
      case '.gz':
        return Icons.archive_rounded; // Professional archive icon
      case '.apk':
        return Icons.android_rounded;
      case '.exe':
      case '.msi':
        return Icons.terminal_rounded; // Dev/System feel
      default:
        if (ext.isEmpty) return Icons.folder_copy_rounded;
        return Icons.insert_drive_file_rounded;
    }
  }
}
