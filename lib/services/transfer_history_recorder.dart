import 'dart:io';

import 'package:path/path.dart' as p;

import '../models/transfer_model.dart';
import 'history_service.dart';

/// Records outgoing and incoming transfer outcomes into [HistoryService]
/// without duplicating path-sizing or metadata-aggregation logic across
/// cubit handlers.
class TransferHistoryRecorder {
  TransferHistoryRecorder._();

  static String statusLabelForPhase(TransferPhase phase) {
    return switch (phase) {
      TransferPhase.done => 'success',
      TransferPhase.cancelled => 'cancelled',
      _ => 'failed',
    };
  }

  static Future<void> recordReceive({
    required TransferPhase phase,
    required Map<String, dynamic>? receivedMetadata,
    required String fallbackFileName,
    required double fallbackTotalSizeMB,
    required String? receiveFolder,
  }) async {
    final String status = statusLabelForPhase(phase);
    final List<dynamic> filesList = receivedMetadata?['files'] ?? [];
    final List<dynamic> emptyDirsList = receivedMetadata?['emptyDirs'] ?? [];

    if (filesList.isNotEmpty || emptyDirsList.isNotEmpty) {
      final Map<String, double> items = {};
      for (final f in filesList) {
        final String pathStr = f['path'] as String;
        final int size = f['size'] as int;
        final String topLevelName = p.posix.split(pathStr).first;
        items[topLevelName] =
            (items[topLevelName] ?? 0.0) + (size / 1024 / 1024);
      }
      for (final dirEntry in emptyDirsList) {
        if (dirEntry is String && dirEntry.isNotEmpty) {
          final String topLevelName = p.posix.split(dirEntry).first;
          if (topLevelName.isNotEmpty) {
            items.putIfAbsent(topLevelName, () => 0.0);
          }
        }
      }

      final List<HistoryEntryInput> entries = [
        for (final entry in items.entries)
          HistoryEntryInput(
            fileName: entry.key,
            fileSizeMB: entry.value,
            direction: 'receive',
            status: status,
            localPath: status == 'success' && receiveFolder != null
                ? p.join(receiveFolder, entry.key)
                : null,
          ),
      ];
      await HistoryService.addEntries(entries);
      return;
    }

    if (fallbackFileName.isNotEmpty &&
        (fallbackTotalSizeMB > 0 || phase == TransferPhase.done)) {
      await HistoryService.addEntry(
        fileName: fallbackFileName,
        fileSizeMB: fallbackTotalSizeMB,
        direction: 'receive',
        status: status,
        localPath: status == 'success' ? receiveFolder : null,
      );
    }
  }

  static Future<void> recordSend({
    required List<String> paths,
    required TransferPhase phase,
  }) async {
    if (paths.isEmpty) return;
    final String status = statusLabelForPhase(phase);
    try {
      final List<HistoryEntryInput> entries = [];
      for (final path in paths) {
        final double sizeMB = await measurePathSizeMB(path);
        entries.add(
          HistoryEntryInput(
            fileName: p.basename(path),
            fileSizeMB: sizeMB,
            direction: 'send',
            status: status,
          ),
        );
      }
      await HistoryService.addEntries(entries);
    } catch (_) {}
  }

  static Future<double> measurePathSizeMB(String path) async {
    try {
      if (await FileSystemEntity.isDirectory(path)) {
        int totalBytes = 0;
        await for (final entity in Directory(
          path,
        ).list(recursive: true, followLinks: false).handleError((_) {})) {
          if (entity is File) {
            try {
              totalBytes += await entity.length();
            } catch (_) {}
          }
        }
        return totalBytes / 1024 / 1024;
      } else {
        final file = File(path);
        if (await file.exists()) {
          final len = await file.length();
          return len / 1024 / 1024;
        }
      }
    } catch (_) {}
    return 0.0;
  }
}
