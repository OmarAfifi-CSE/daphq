import 'dart:io';

import 'package:path/path.dart' as p;

import 'transfer_resume_store.dart';

/// Sanitizes, containment-checks, and allocates unique target paths (with
/// resumable directory root matching) for incoming transfers.
class ReceivePathPlanner {
  ReceivePathPlanner._();

  static int _fallbackNameCounter = 0;

  /// Validates and sanitizes a relative transfer path, rejecting null bytes,
  /// absolute paths, drive letters, and `..` traversal components.
  static String? safeRelativePath(String raw) {
    if (raw.isEmpty || raw.contains('\x00')) return null;
    final unified = raw.replaceAll(r'\', '/');
    if (unified.startsWith('/') || RegExp(r'^[A-Za-z]:').hasMatch(unified)) {
      return null;
    }
    final normalized = p.posix.normalize(unified);
    if (p.posix.isAbsolute(normalized) ||
        normalized == '.' ||
        normalized == '..' ||
        normalized.startsWith('../')) {
      return null;
    }
    final safeSegments = <String>[];
    for (final segment in p.posix.split(normalized)) {
      if (segment.isEmpty || segment == '..' || segment == '.') return null;
      final cleaned = sanitizeFileName(segment);
      if (cleaned.isEmpty) return null;
      safeSegments.add(cleaned);
    }
    if (safeSegments.isEmpty) return null;
    return safeSegments.join('/');
  }

  /// Strips control/Windows-illegal characters, trailing spaces/dots, and
  /// neutralizes Win32 reserved device names (`CON`, `PRN`, `COM1`, etc.).
  static String sanitizeFileName(String name) {
    String sanitized = name
        .replaceAll(RegExp(r'[\x00-\x1F<>:"/\\|?*]'), '_')
        .replaceAll(RegExp(r'[. ]+$'), '');

    final reserved = RegExp(
      r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\..*)?$',
      caseSensitive: false,
    );
    if (reserved.hasMatch(sanitized)) {
      sanitized = 'file_$sanitized';
    }

    if (sanitized.isEmpty || sanitized.trim().replaceAll('.', '').isEmpty) {
      sanitized = 'received_file_${++_fallbackNameCounter}';
    }

    return sanitized;
  }

  /// Joins [rawRelPath] under [saveDirectory] and verifies strict containment.
  static String resolveContainmentCheckedPath(
    String saveDirectory,
    String rawRelPath,
  ) {
    final safeRel = safeRelativePath(rawRelPath);
    if (safeRel == null) {
      throw 'Security: rejected an unsafe path in the transfer metadata.';
    }
    final String savePath = p.join(saveDirectory, safeRel);
    final String resolvedSavePath = p.normalize(savePath);
    if (!p.isWithin(p.normalize(saveDirectory), resolvedSavePath)) {
      throw 'Security: rejected a path escaping the receive folder.';
    }
    return savePath;
  }

  static String generateUniquePath(
    String dir,
    String name, {
    Set<String>? reservedLower,
  }) {
    bool isTaken(String candidate) {
      if (reservedLower != null &&
          reservedLower.contains(candidate.toLowerCase())) {
        return true;
      }
      final String checkPath = p.join(dir, candidate);
      return File(checkPath).existsSync() || Directory(checkPath).existsSync();
    }

    if (!isTaken(name)) return name;

    final String extension = p.posix.extension(name);
    final String base = p.posix.basenameWithoutExtension(name);
    int counter = 1;
    while (true) {
      final String newName = '$base ($counter)$extension';
      if (!isTaken(newName)) return newName;
      counter++;
    }
  }

  /// Rewrites `metadata["files"]` and `metadata["emptyDirs"]` in place with
  /// sanitized, collision-free relative paths, returning the set of root
  /// directories matched to an existing resumable partial manifest.
  static Set<String> prepareTargetPaths(
    String saveDirectory,
    Map<String, dynamic> metadata, {
    bool allowResume = true,
    Duration resumeTtl = daphqResumeDefaultTtl,
  }) {
    final Set<String> resumedDirRoots = <String>{};
    final List<dynamic> files = metadata['files'] as List<dynamic>;
    final List<dynamic>? rawEmptyDirs = metadata['emptyDirs'] as List<dynamic>?;
    final bool hasEmptyDirs = rawEmptyDirs != null && rawEmptyDirs.isNotEmpty;
    if (files.isEmpty && !hasEmptyDirs) return resumedDirRoots;

    final String? originalName = metadata['fileName']?.toString();
    final bool isFolder = metadata['isFolder'] == true;

    if (!isFolder && files.length == 1 && !hasEmptyDirs) {
      final safeRel = safeRelativePath(files[0]['path'] as String);
      if (safeRel == null) {
        throw 'Security: rejected an unsafe path in the transfer metadata.';
      }
      final String sanitizedRoot =
          originalName != null && originalName.isNotEmpty
          ? sanitizeFileName(originalName)
          : p.posix.split(safeRel).first;
      files[0]['path'] = generateUniquePath(saveDirectory, sanitizedRoot);
      return resumedDirRoots;
    }

    final Map<String, String> dirRootRemap = {};
    final Set<String> reservedLower = {};
    final List<List<String>> parsedSegments = [];
    final Map<String, List<({List<String> segments, int size, String fp})>>
    fingerprintedByRawRoot =
        <String, List<({List<String> segments, int size, String fp})>>{};

    for (final fMeta in files) {
      final safeRel = safeRelativePath(fMeta['path'] as String);
      if (safeRel == null) {
        throw 'Security: rejected an unsafe path in the transfer metadata.';
      }
      final segments = p.posix.split(safeRel);
      parsedSegments.add(segments);
      if (segments.length > 1) {
        final fp = fMeta['fp'] as String?;
        final size = (fMeta['size'] as num?)?.toInt() ?? 0;
        if (fp != null && fp.isNotEmpty && size > 0) {
          fingerprintedByRawRoot
              .putIfAbsent(segments.first, () => [])
              .add((segments: segments, size: size, fp: fp));
        }
      }
    }

    String? findResumableDirRoot(String rawRoot) {
      if (!allowResume) return null;
      final candidates = fingerprintedByRawRoot[rawRoot];
      if (candidates == null || candidates.isEmpty) return null;

      bool rootMatchesManifest(String candidateRoot) {
        if (reservedLower.contains(candidateRoot.toLowerCase())) return false;
        final rootDir = Directory(p.join(saveDirectory, candidateRoot));
        if (!rootDir.existsSync()) return false;
        for (final item in candidates) {
          final relUnderCandidate = <String>[
            candidateRoot,
            ...item.segments.sublist(1),
          ].join('/');
          final targetPath = p.join(saveDirectory, relUnderCandidate);
          final partialPath = '$targetPath.daphq-partial';
          if (TransferResumeStore.hasMatchingManifestSync(
            partialPath: partialPath,
            expectedFingerprint: item.fp,
            expectedTargetSize: item.size,
            ttl: resumeTtl,
          )) {
            return true;
          }
        }
        return false;
      }

      if (rootMatchesManifest(rawRoot)) return rawRoot;
      final String extension = p.posix.extension(rawRoot);
      final String base = p.posix.basenameWithoutExtension(rawRoot);
      for (int counter = 1; counter <= 16; counter++) {
        final candidate = '$base ($counter)$extension';
        final checkPath = p.join(saveDirectory, candidate);
        if (!Directory(checkPath).existsSync() &&
            !File(checkPath).existsSync()) {
          break;
        }
        if (rootMatchesManifest(candidate)) return candidate;
      }
      return null;
    }

    String remapDirRoot(String rawRoot) {
      final existing = dirRootRemap[rawRoot];
      if (existing != null) return existing;
      final resumableRoot = findResumableDirRoot(rawRoot);
      if (resumableRoot != null) {
        dirRootRemap[rawRoot] = resumableRoot;
        reservedLower.add(resumableRoot.toLowerCase());
        resumedDirRoots.add(resumableRoot);
        return resumableRoot;
      }
      final String uniqueRoot = generateUniquePath(
        saveDirectory,
        rawRoot,
        reservedLower: reservedLower,
      );
      dirRootRemap[rawRoot] = uniqueRoot;
      reservedLower.add(uniqueRoot.toLowerCase());
      return uniqueRoot;
    }

    String allocateStandaloneFile(String rawName) {
      final String uniqueName = generateUniquePath(
        saveDirectory,
        rawName,
        reservedLower: reservedLower,
      );
      reservedLower.add(uniqueName.toLowerCase());
      return uniqueName;
    }

    for (final segments in parsedSegments) {
      if (segments.length > 1) {
        remapDirRoot(segments.first);
      }
    }

    final Set<String> seenTargetsLower = {};
    for (int i = 0; i < files.length; i++) {
      final segments = parsedSegments[i];
      if (segments.length == 1) {
        segments[0] = allocateStandaloneFile(segments.first);
      } else {
        segments[0] = dirRootRemap[segments.first]!;
      }
      String candidateRel = segments.join('/');

      if (!seenTargetsLower.add(candidateRel.toLowerCase())) {
        final parentIdx = candidateRel.lastIndexOf('/');
        final parent = parentIdx >= 0
            ? candidateRel.substring(0, parentIdx + 1)
            : '';
        final base = p.posix.basenameWithoutExtension(candidateRel);
        final ext = p.posix.extension(candidateRel);
        int counter = 1;
        String uniqueRel;
        do {
          uniqueRel = '$parent$base ($counter)$ext';
          counter++;
        } while (!seenTargetsLower.add(uniqueRel.toLowerCase()));
        candidateRel = uniqueRel;
      }

      files[i]['path'] = candidateRel;
    }

    if (hasEmptyDirs) {
      final List<String> sanitizedEmptyDirs = <String>[];
      final Set<String> seenDirsLower = <String>{};
      for (final dirEntry in rawEmptyDirs) {
        if (dirEntry is! String) {
          throw 'Security: rejected an unsafe directory path in the transfer metadata.';
        }
        final safeRel = safeRelativePath(dirEntry);
        if (safeRel == null) {
          throw 'Security: rejected an unsafe directory path in the transfer metadata.';
        }
        final segments = p.posix.split(safeRel);
        segments[0] = remapDirRoot(segments.first);
        final resolved = <String>[];
        for (int s = 0; s < segments.length; s++) {
          String seg = segments[s];
          String prefix = resolved.isEmpty ? seg : '${resolved.join('/')}/$seg';
          int counter = 1;
          while (seenTargetsLower.contains(prefix.toLowerCase()) ||
              (s == segments.length - 1 &&
                  seenDirsLower.contains(prefix.toLowerCase()))) {
            seg = '${segments[s]} ($counter)';
            prefix = resolved.isEmpty ? seg : '${resolved.join('/')}/$seg';
            counter++;
          }
          resolved.add(seg);
        }
        final candidateDir = resolved.join('/');
        if (seenDirsLower.add(candidateDir.toLowerCase())) {
          sanitizedEmptyDirs.add(candidateDir);
        }
      }
      metadata['emptyDirs'] = sanitizedEmptyDirs;
    }
    return resumedDirRoots;
  }
}
