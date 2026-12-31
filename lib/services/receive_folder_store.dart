import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/storage/atomic_file_writer.dart';

/// Persists and resolves the user's preferred incoming-transfer destination
/// folder (`daphq_receive_path.txt`) with OS-specific Download fallbacks.
class ReceiveFolderStore {
  ReceiveFolderStore._();

  static const String _prefsFileName = 'daphq_receive_path.txt';

  static Future<String?> resolveInitialFolder() async {
    // 1. Load saved custom path if it still exists on disk.
    try {
      final docDir = await getApplicationDocumentsDirectory();
      final file = File(p.join(docDir.path, _prefsFileName));
      final savedPath = await AtomicFileWriter.readStringRecoveringBackup(file);
      if (savedPath != null &&
          savedPath.isNotEmpty &&
          Directory(savedPath).existsSync()) {
        return savedPath;
      }
    } catch (_) {}

    // 2. Fall back to OS Downloads/Daphq defaults.
    try {
      if (Platform.isAndroid) {
        return '/storage/emulated/0/Download/Daphq';
      }
      final downloadsDir = await getDownloadsDirectory();
      if (downloadsDir != null) {
        return p.join(downloadsDir.path, 'Daphq');
      }
    } catch (_) {}
    return null;
  }

  static Future<void> saveFolder(String path) async {
    try {
      final docDir = await getApplicationDocumentsDirectory();
      final file = File(p.join(docDir.path, _prefsFileName));
      await AtomicFileWriter.writeString(file, path, flush: true);
    } catch (_) {}
  }
}
