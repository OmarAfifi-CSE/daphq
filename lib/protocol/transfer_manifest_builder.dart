import 'dart:io';

import 'package:path/path.dart' as p;

import 'transfer_resume_store.dart';

/// Prepared manifest of files, leaf empty directories, sizes, and optional
/// resume fingerprints ready for sender handshake serialization.
class TransferManifest {
  const TransferManifest({
    required this.fileList,
    required this.emptyDirs,
    required this.totalSizeBytes,
    required this.nonEmptyFileCount,
    required this.originalName,
    required this.isFolder,
  });

  final List<Map<String, dynamic>> fileList;
  final List<String> emptyDirs;
  final double totalSizeBytes;
  final int nonEmptyFileCount;
  final String originalName;
  final bool isFolder;
}

/// Scans selected paths, deduplicates case-insensitive relative paths, extracts
/// leaf empty directories, and computes fast fingerprints for resumable files.
class TransferManifestBuilder {
  TransferManifestBuilder._();

  static Future<TransferManifest> build({
    required List<String> paths,
    required int resumeMinFileBytes,
    required bool Function() isAborted,
    required void Function(int discoveredCount) onAnalyzeProgress,
  }) async {
    final List<Map<String, dynamic>> fileList = [];
    final Set<String> allRelativeDirs = <String>{};
    final Set<String> nonEmptyDirs = <String>{};
    double totalSizeBytes = 0;
    int discoveredCount = 0;

    void markAncestorsNonEmpty(String relFilePath) {
      var idx = relFilePath.lastIndexOf('/');
      while (idx > 0) {
        final parent = relFilePath.substring(0, idx);
        if (!nonEmptyDirs.add(parent)) break;
        idx = parent.lastIndexOf('/');
      }
    }

    Future<void> flushBatch(List<File> batch, String fromPath) async {
      if (isAborted()) return;
      final results = await Future.wait(
        batch.map((f) async {
          try {
            final size = await f.length();
            final relPath = p
                .relative(f.path, from: fromPath)
                .replaceAll(r'\', '/');
            return <String, dynamic>{
              'absPath': f.path,
              'path': relPath,
              'size': size,
            };
          } catch (_) {
            return null;
          }
        }),
      );
      for (final r in results) {
        if (r != null) {
          fileList.add(r);
          markAncestorsNonEmpty(r['path'] as String);
          totalSizeBytes += r['size'] as int;
        }
      }
    }

    for (final String path in paths) {
      if (isAborted()) break;
      if (await FileSystemEntity.isDirectory(path)) {
        final dir = Directory(path);
        final fromPath = dir.parent.path;
        final rootRel = p
            .relative(dir.path, from: fromPath)
            .replaceAll(r'\', '/');
        if (rootRel.isNotEmpty && rootRel != '.') {
          allRelativeDirs.add(rootRel);
        }
        const int batchSize = 64;
        final List<File> batch = [];

        await for (final entity in dir
            .list(recursive: true, followLinks: false)
            .handleError((_) {})) {
          if (isAborted()) break;
          if (entity is Directory) {
            final relDir = p
                .relative(entity.path, from: fromPath)
                .replaceAll(r'\', '/');
            if (relDir.isNotEmpty && relDir != '.') {
              allRelativeDirs.add(relDir);
            }
          } else if (entity is File) {
            batch.add(entity);
            discoveredCount++;

            if (discoveredCount % 50 == 0) {
              onAnalyzeProgress(discoveredCount);
            }

            if (batch.length >= batchSize) {
              await flushBatch(batch, fromPath);
              batch.clear();
            }
          }
        }
        if (!isAborted()) {
          await flushBatch(batch, fromPath);
        }
      } else {
        final file = File(path);
        final size = await file.length();
        final fileName = p.basename(file.path);
        fileList.add({'absPath': file.path, 'path': fileName, 'size': size});
        totalSizeBytes += size;
      }
    }

    if (isAborted()) throw 'Transfer Cancelled';

    deduplicateRelativePaths(fileList);

    // Keep only leaf empty directories so recursive creation restores the full
    // folder tree cleanly without redundant metadata entries.
    final candidateEmptyDirs =
        allRelativeDirs.where((d) => !nonEmptyDirs.contains(d)).toList()
          ..sort((a, b) => b.length.compareTo(a.length));
    final List<String> emptyDirs = <String>[];
    for (final dirRel in candidateEmptyDirs) {
      final prefix = '$dirRel/';
      final hasEmptyDescendant = emptyDirs.any((d) => d.startsWith(prefix));
      if (!hasEmptyDescendant) {
        emptyDirs.add(dirRel);
      }
    }
    emptyDirs.sort();

    if (fileList.isEmpty && emptyDirs.isEmpty) {
      throw 'No files found in selection.';
    }

    String resolveName(String path) {
      final base = p.basename(path);
      if (base.isEmpty || base == r'\' || base == '/') {
        return path.replaceAll(RegExp(r'[\\/]+$'), '');
      }
      return base;
    }

    final String originalName = paths.length == 1
        ? resolveName(paths[0])
        : '${resolveName(paths[0])} and ${paths.length - 1} more';

    int nonEmptyFileCount = 0;
    final List<Map<String, dynamic>> resumeCandidates =
        <Map<String, dynamic>>[];
    for (final entry in fileList) {
      final int sz = entry['size'] as int;
      if (sz > 0) {
        nonEmptyFileCount++;
        if (resumeMinFileBytes > 0 && sz >= resumeMinFileBytes) {
          resumeCandidates.add(entry);
        }
      }
    }

    // Compute fast head/mid/tail SHA-256 fingerprints only for large files
    // eligible for resume (bounded batches of 16, <1 ms per file).
    if (resumeCandidates.isNotEmpty) {
      const int fpBatch = 16;
      for (int i = 0; i < resumeCandidates.length; i += fpBatch) {
        if (isAborted()) throw 'Transfer Cancelled';
        final end = (i + fpBatch < resumeCandidates.length)
            ? i + fpBatch
            : resumeCandidates.length;
        final slice = resumeCandidates.sublist(i, end);
        await Future.wait(
          slice.map((entry) async {
            final fp = await TransferResumeStore.computeFastFileFingerprint(
              entry['absPath'] as String,
              entry['size'] as int,
            );
            if (fp != null) {
              entry['fp'] = fp;
            }
          }),
        );
      }
    }

    if (isAborted()) throw 'Transfer Cancelled';

    return TransferManifest(
      fileList: fileList,
      emptyDirs: emptyDirs,
      totalSizeBytes: totalSizeBytes,
      nonEmptyFileCount: nonEmptyFileCount,
      originalName: originalName,
      isFolder: paths.length > 1 || FileSystemEntity.isDirectorySync(paths[0]),
    );
  }

  /// Deduplicates relative metadata paths case-insensitively within a single
  /// batch so case-insensitive filesystems (Windows/Android) never overwrite
  /// files like `Report.pdf` and `report.pdf`.
  static void deduplicateRelativePaths(List<Map<String, dynamic>> fileList) {
    final seenRelPathsLower = <String>{};
    for (final entry in fileList) {
      final rel = entry['path'] as String;
      if (seenRelPathsLower.add(rel.toLowerCase())) continue;
      final parentIndex = rel.lastIndexOf('/');
      final parent = parentIndex >= 0 ? rel.substring(0, parentIndex + 1) : '';
      final base = p.posix.basenameWithoutExtension(rel);
      final ext = p.posix.extension(rel);
      int counter = 1;
      String candidate;
      do {
        candidate = '$parent$base ($counter)$ext';
        counter++;
      } while (seenRelPathsLower.contains(candidate.toLowerCase()));
      entry['path'] = candidate;
      seenRelPathsLower.add(candidate.toLowerCase());
    }
  }
}
