import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// Minimum file size eligible for fingerprinting and resumable partial retention (4 MB).
const int daphqResumeMinFileBytes = 4 * 1024 * 1024;

/// Minimum contiguous bytes written to disk before retaining a partial for resume (1 MB).
const int daphqResumeMinSavedBytes = 1024 * 1024;

/// Sample window size (head / middle / tail) for fast file fingerprinting (64 KB).
const int daphqResumeSampleBytes = 64 * 1024;

/// Default retention TTL for interrupted transfer partials before auto-pruning.
const Duration daphqResumeDefaultTtl = Duration(hours: 24);

/// Sidecar manifest extension appended to `<targetPath>.daphq-partial`.
const String daphqResumeManifestSuffix = '.daphq-resume';

/// Parsed resume manifest persisted beside a `.daphq-partial` file.
class ResumeManifest {
  const ResumeManifest({
    required this.fingerprint,
    required this.targetSize,
    required this.verifiedOffset,
    required this.updatedAtMs,
    this.headHash,
  });

  final String fingerprint;
  final int targetSize;
  final int verifiedOffset;
  final int updatedAtMs;
  final String? headHash;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'v': 1,
    'fingerprint': fingerprint,
    'targetSize': targetSize,
    'verifiedOffset': verifiedOffset,
    'updatedAtMs': updatedAtMs,
    if (headHash != null && headHash!.isNotEmpty) 'headHash': headHash,
  };

  static ResumeManifest? tryParse(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      if ((decoded['v'] as num?)?.toInt() != 1) return null;
      final fp = decoded['fingerprint'] as String?;
      final targetSize = (decoded['targetSize'] as num?)?.toInt();
      final verifiedOffset = (decoded['verifiedOffset'] as num?)?.toInt();
      final updatedAtMs = (decoded['updatedAtMs'] as num?)?.toInt();
      final headHash = decoded['headHash'] as String?;
      if (fp == null ||
          fp.isEmpty ||
          targetSize == null ||
          targetSize <= 0 ||
          verifiedOffset == null ||
          verifiedOffset <= 0 ||
          verifiedOffset >= targetSize ||
          updatedAtMs == null ||
          updatedAtMs <= 0) {
        return null;
      }
      return ResumeManifest(
        fingerprint: fp,
        targetSize: targetSize,
        verifiedOffset: verifiedOffset,
        updatedAtMs: updatedAtMs,
        headHash: headHash,
      );
    } catch (_) {
      return null;
    }
  }
}

/// Manages fast file fingerprints, atomic `.daphq-resume` sidecar manifests,
/// resume verification, and 24-hour TTL auto-pruning of expired partials.
class TransferResumeStore {
  TransferResumeStore._();

  static String manifestPathForPartial(String partialPath) =>
      '$partialPath$daphqResumeManifestSuffix';

  static String partialPathForTarget(String targetPath) =>
      '$targetPath.daphq-partial';

  /// Computes a fast, collision-resistant fingerprint (`v1:<size>:<sha256>`)
  /// by hashing `[size (8B BE) || head 64KB || mid 64KB || tail 64KB]`.
  ///
  /// Reads at most 192 KB regardless of file size (<1 ms on SSD/UFS even for
  /// multi-GB videos) and returns `null` if the file cannot be read or changed
  /// size concurrently.
  static Future<String?> computeFastFileFingerprint(
    String absPath,
    int expectedSize,
  ) async {
    if (expectedSize <= 0) return null;
    RandomAccessFile? raf;
    try {
      raf = await File(absPath).open(mode: FileMode.read);
      final actualSize = await raf.length();
      if (actualSize != expectedSize) return null;

      final sizeHeader = Uint8List(8);
      ByteData.sublistView(sizeHeader).setUint64(0, expectedSize, Endian.big);

      final builder = BytesBuilder(copy: false)..add(sizeHeader);
      if (expectedSize <= daphqResumeSampleBytes * 3) {
        final full = await _readExact(raf, 0, expectedSize);
        if (full == null) return null;
        builder.add(full);
      } else {
        final head = await _readExact(raf, 0, daphqResumeSampleBytes);
        final midOffset = (expectedSize ~/ 2) - (daphqResumeSampleBytes ~/ 2);
        final mid = await _readExact(raf, midOffset, daphqResumeSampleBytes);
        final tailOffset = expectedSize - daphqResumeSampleBytes;
        final tail = await _readExact(raf, tailOffset, daphqResumeSampleBytes);
        if (head == null || mid == null || tail == null) return null;
        builder
          ..add(head)
          ..add(mid)
          ..add(tail);
      }

      final digest = sha256.convert(builder.takeBytes()).toString();
      return 'v1:$expectedSize:$digest';
    } catch (_) {
      return null;
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }
  }

  /// Computes SHA-256 of the first `min(64 KB, verifiedOffset)` bytes of
  /// [partialPath] so resume checks detect external truncation/corruption of
  /// the retained partial file.
  static Future<String?> computePartialHeadHash(
    String partialPath,
    int verifiedOffset,
  ) async {
    final sampleLen = verifiedOffset < daphqResumeSampleBytes
        ? verifiedOffset
        : daphqResumeSampleBytes;
    if (sampleLen <= 0) return null;
    RandomAccessFile? raf;
    try {
      raf = await File(partialPath).open(mode: FileMode.read);
      final sample = await _readExact(raf, 0, sampleLen);
      if (sample == null) return null;
      return sha256.convert(sample).toString();
    } catch (_) {
      return null;
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }
  }

  static Future<Uint8List?> _readExact(
    RandomAccessFile raf,
    int offset,
    int length,
  ) async {
    await raf.setPosition(offset);
    final buf = Uint8List(length);
    var filled = 0;
    while (filled < length) {
      final n = await raf.readInto(buf, filled, length);
      if (n <= 0) return null;
      filled += n;
    }
    return buf;
  }

  /// Persists a resume manifest atomically via `<manifest>.tmp` -> `rename`
  /// so a crash mid-write never produces a half-written manifest file.
  static Future<bool> writeManifestAtomic({
    required String partialPath,
    required String fingerprint,
    required int targetSize,
    required int verifiedOffset,
    DateTime? now,
  }) async {
    if (fingerprint.isEmpty ||
        targetSize <= 0 ||
        verifiedOffset <= 0 ||
        verifiedOffset >= targetSize) {
      return false;
    }

    final partialFile = File(partialPath);
    try {
      if (!await partialFile.exists()) return false;
      final partialLen = await partialFile.length();
      if (partialLen < verifiedOffset) return false;
    } catch (_) {
      return false;
    }

    final headHash = await computePartialHeadHash(partialPath, verifiedOffset);
    final manifest = ResumeManifest(
      fingerprint: fingerprint,
      targetSize: targetSize,
      verifiedOffset: verifiedOffset,
      updatedAtMs: (now ?? DateTime.now()).millisecondsSinceEpoch,
      headHash: headHash,
    );

    final manifestPath = manifestPathForPartial(partialPath);
    final tmpPath =
        '$manifestPath.tmp.${DateTime.now().microsecondsSinceEpoch}';
    final tmpFile = File(tmpPath);
    try {
      await tmpFile.writeAsString(jsonEncode(manifest.toJson()), flush: true);
      try {
        await tmpFile.rename(manifestPath);
      } catch (_) {
        // Windows NTFS rename over an existing target may fail on some volumes;
        // remove prior manifest and retry atomically.
        final target = File(manifestPath);
        if (await target.exists()) {
          await target.delete();
        }
        await tmpFile.rename(manifestPath);
      }
      return true;
    } catch (_) {
      await _safeDelete(tmpPath);
      return false;
    }
  }

  /// Reads and validates a retained partial + manifest for [partialPath].
  ///
  /// Returns the verified contiguous byte offset (`> 0 && < expectedTargetSize`)
  /// if and only if:
  /// 1. Manifest exists, parses cleanly, and is within [ttl].
  /// 2. `fingerprint` and `targetSize` match the incoming transfer metadata.
  /// 3. The `.daphq-partial` file exists with `length >= verifiedOffset`.
  /// 4. If `headHash` is present, the partial file's head sample still matches.
  ///
  /// Expired or corrupt manifests are cleaned up automatically.
  static Future<int> readValidResumeOffset({
    required String partialPath,
    required String expectedFingerprint,
    required int expectedTargetSize,
    Duration ttl = daphqResumeDefaultTtl,
    DateTime? now,
  }) async {
    if (expectedFingerprint.isEmpty || expectedTargetSize <= 0) return 0;

    final manifestPath = manifestPathForPartial(partialPath);
    final manifestFile = File(manifestPath);
    if (!await manifestFile.exists()) return 0;

    ResumeManifest? manifest;
    try {
      manifest = ResumeManifest.tryParse(await manifestFile.readAsString());
    } catch (_) {
      manifest = null;
    }
    if (manifest == null) {
      await deletePartialAndManifest(partialPath);
      return 0;
    }

    final currentNow = now ?? DateTime.now();
    final ageMs = currentNow.millisecondsSinceEpoch - manifest.updatedAtMs;
    if (ageMs < 0 || ageMs > ttl.inMilliseconds) {
      await deletePartialAndManifest(partialPath);
      return 0;
    }

    if (manifest.fingerprint != expectedFingerprint ||
        manifest.targetSize != expectedTargetSize) {
      return 0;
    }

    final partialFile = File(partialPath);
    if (!await partialFile.exists()) {
      await _safeDelete(manifestPath);
      return 0;
    }

    try {
      final partialLen = await partialFile.length();
      if (partialLen < manifest.verifiedOffset) {
        await deletePartialAndManifest(partialPath);
        return 0;
      }
    } catch (_) {
      return 0;
    }

    if (manifest.headHash != null && manifest.headHash!.isNotEmpty) {
      final actualHeadHash = await computePartialHeadHash(
        partialPath,
        manifest.verifiedOffset,
      );
      if (actualHeadHash != manifest.headHash) {
        await deletePartialAndManifest(partialPath);
        return 0;
      }
    }

    return manifest.verifiedOffset;
  }

  /// Synchronous check used during folder path preparation to detect whether an
  /// existing directory contains at least one valid, matching resume manifest
  /// for the incoming batch (so Retry reuses the existing folder instead of
  /// spawning `Folder (1)`).
  static bool hasMatchingManifestSync({
    required String partialPath,
    required String expectedFingerprint,
    required int expectedTargetSize,
    Duration ttl = daphqResumeDefaultTtl,
    DateTime? now,
  }) {
    if (expectedFingerprint.isEmpty || expectedTargetSize <= 0) return false;
    final manifestFile = File(manifestPathForPartial(partialPath));
    final partialFile = File(partialPath);
    if (!manifestFile.existsSync() || !partialFile.existsSync()) return false;
    try {
      final manifest = ResumeManifest.tryParse(manifestFile.readAsStringSync());
      if (manifest == null) return false;
      final currentNow = now ?? DateTime.now();
      final ageMs = currentNow.millisecondsSinceEpoch - manifest.updatedAtMs;
      if (ageMs < 0 || ageMs > ttl.inMilliseconds) return false;
      if (manifest.fingerprint != expectedFingerprint ||
          manifest.targetSize != expectedTargetSize) {
        return false;
      }
      return partialFile.lengthSync() >= manifest.verifiedOffset;
    } catch (_) {
      return false;
    }
  }

  /// Deletes both the `.daphq-partial` file and its `.daphq-resume` manifest.
  static Future<void> deletePartialAndManifest(String partialPath) async {
    await _safeDelete(manifestPathForPartial(partialPath));
    await _safeDelete(partialPath);
  }

  /// Deletes only the `.daphq-resume` manifest (e.g. after final rename).
  static Future<void> deleteManifestOnly(String partialPath) async {
    await _safeDelete(manifestPathForPartial(partialPath));
  }

  /// Non-blocking TTL sweep that removes expired or orphaned `.daphq-resume`
  /// manifests and their sibling `.daphq-partial` files (plus stale `.tmp`
  /// files) under [saveDirectory], bounded to [maxDepth] subdirectories.
  ///
  /// When [isActivePartial] returns `true` (or the `.daphq-partial` file was
  /// modified strictly after the expired manifest), the live partial file is
  /// never unlinked — only the stale manifest is removed.
  static Future<int> pruneExpired(
    String saveDirectory, {
    Duration ttl = daphqResumeDefaultTtl,
    int maxDepth = 8,
    DateTime? now,
    bool Function(String partialPath)? isActivePartial,
  }) async {
    final rootDir = Directory(saveDirectory);
    if (!await rootDir.exists()) return 0;

    final currentNow = now ?? DateTime.now();
    final String normalizedRoot = p.normalize(saveDirectory);
    int pruned = 0;

    Future<void> walk(Directory dir, int depth) async {
      if (depth > maxDepth) return;
      try {
        await for (final entity in dir
            .list(recursive: false, followLinks: false)
            .handleError((_) {})) {
          if (entity is Directory) {
            await walk(entity, depth + 1);
            continue;
          }
          if (entity is! File) continue;
          final path = entity.path;
          final base = p.basename(path);

          if (base.contains('$daphqResumeManifestSuffix.tmp')) {
            try {
              final stat = await entity.stat();
              if (currentNow.difference(stat.modified) >
                  const Duration(minutes: 5)) {
                await _safeDelete(path);
                pruned++;
              }
            } catch (_) {}
            continue;
          }

          if (!base.endsWith(daphqResumeManifestSuffix)) continue;
          if (!p.isWithin(normalizedRoot, p.normalize(path))) continue;

          final partialPath = path.substring(
            0,
            path.length - daphqResumeManifestSuffix.length,
          );
          if (isActivePartial?.call(partialPath) == true) {
            continue;
          }
          ResumeManifest? manifest;
          try {
            manifest = ResumeManifest.tryParse(await entity.readAsString());
          } catch (_) {
            manifest = null;
          }

          final bool expired = manifest == null ||
              (currentNow.millisecondsSinceEpoch - manifest.updatedAtMs) >
                  ttl.inMilliseconds ||
              (currentNow.millisecondsSinceEpoch - manifest.updatedAtMs) < 0;
          final partialFile = File(partialPath);
          final bool partialExists = await partialFile.exists();

          if (expired || !partialExists) {
            bool partialLooksLive = false;
            if (partialExists && manifest != null) {
              try {
                final pStat = await partialFile.stat();
                if (pStat.modified.millisecondsSinceEpoch >
                    manifest.updatedAtMs + 5000) {
                  partialLooksLive = true;
                }
              } catch (_) {}
            }
            if (isActivePartial?.call(partialPath) == true || partialLooksLive) {
              await deleteManifestOnly(partialPath);
            } else {
              await deletePartialAndManifest(partialPath);
            }
            pruned++;
          }
        }
      } catch (_) {}
    }

    await walk(rootDir, 0);
    return pruned;
  }

  static Future<void> _safeDelete(String path) async {
    try {
      final f = File(path);
      if (await f.exists()) {
        await f.delete();
      }
    } catch (_) {}
  }
}
