import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';
import 'package:open_filex/open_filex.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/app_constants.dart';

/// Metadata for a newer release discovered on GitHub Releases.
@immutable
class UpdateReleaseInfo {
  final String versionTag;
  final String releaseNotes;
  final String downloadUrl;
  final String expectedSha256Url;

  const UpdateReleaseInfo({
    required this.versionTag,
    required this.releaseNotes,
    required this.downloadUrl,
    this.expectedSha256Url = '',
  });
}

/// Immutable state emitted during an in-app update download & verification flow.
@immutable
class UpdateDownloadSnapshot {
  final bool isDownloading;
  final double progress;
  final String status;
  final String errorMessage;

  const UpdateDownloadSnapshot({
    this.isDownloading = false,
    this.progress = 0.0,
    this.status = '',
    this.errorMessage = '',
  });

  static const UpdateDownloadSnapshot idle = UpdateDownloadSnapshot();
}

/// Pure business/network/I/O service for checking GitHub Releases and verifying
/// downloaded update binaries (zero Flutter UI or `BuildContext` coupling).
class UpdateService {
  UpdateService._();

  /// Computes the lowercase hex SHA-256 digest of [path] (plan T-011).
  static Future<String> computeFileSha256(String path) async {
    final stream = File(path).openRead();
    final digest = await sha256.bind(stream).first;
    return digest.toString().toLowerCase();
  }

  /// Extracts a valid 64-character hex SHA-256 digest from a `.sha256` file
  /// body (`"<hex>  filename"` or raw hex), or returns null if invalid.
  static String? parseSha256Digest(String rawBody) {
    final candidate = rawBody.trim().split(RegExp(r'\s+')).first.toLowerCase();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(candidate)) {
      return null;
    }
    return candidate;
  }

  /// Finds the sibling `<asset>.sha256` download URL for [downloadUrl], or
  /// returns an empty string when none is published.
  static String findSha256AssetUrl(List<dynamic> assets, String downloadUrl) {
    final downloadAssetName =
        Uri.tryParse(downloadUrl)?.pathSegments.lastOrNull?.toLowerCase() ??
        downloadUrl.split('/').last.toLowerCase();
    if (downloadAssetName.isEmpty) return '';
    for (final asset in assets) {
      if (asset is! Map) continue;
      final String name = asset['name']?.toString().toLowerCase() ?? '';
      if (name == '$downloadAssetName.sha256') {
        return asset['browser_download_url']?.toString() ?? '';
      }
    }
    return '';
  }

  /// Queries GitHub Releases and returns an [UpdateReleaseInfo] when a newer
  /// version containing an installer for the current OS exists, or `null`.
  static Future<UpdateReleaseInfo?> checkForRelease() async {
    try {
      final response = await http
          .get(Uri.parse(AppConstants.githubApiUrl))
          .timeout(const Duration(seconds: 10));

      if (response.statusCode != 200) return null;

      final Map<String, dynamic> data = json.decode(response.body);
      final String remoteVersionTag = data['tag_name'] as String;
      final String releaseNotes =
          (data['body'] as String?) ?? 'No release notes available.';

      final List<dynamic> assets = data['assets'] as List<dynamic>? ?? const [];
      String downloadUrl = '';
      if (Platform.isAndroid) {
        for (final asset in assets) {
          final String name = asset['name']?.toString().toLowerCase() ?? '';
          if (name.endsWith('.apk')) {
            downloadUrl = asset['browser_download_url']?.toString() ?? '';
            break;
          }
        }
      } else if (Platform.isWindows) {
        for (final asset in assets) {
          final String name = asset['name']?.toString().toLowerCase() ?? '';
          if (name.endsWith('.exe')) {
            downloadUrl = asset['browser_download_url']?.toString() ?? '';
            break;
          }
        }
      }

      if (downloadUrl.isEmpty) return null;

      final String expectedSha256Url = findSha256AssetUrl(assets, downloadUrl);
      final String remoteVersion = _cleanVersion(remoteVersionTag);
      final PackageInfo packageInfo = await PackageInfo.fromPlatform();
      final String localVersion = _cleanVersion(packageInfo.version);

      if (!_isRemoteGreater(localVersion, remoteVersion)) return null;

      return UpdateReleaseInfo(
        versionTag: remoteVersionTag,
        releaseNotes: releaseNotes,
        downloadUrl: downloadUrl,
        expectedSha256Url: expectedSha256Url,
      );
    } catch (_) {
      return null;
    }
  }

  /// Removes common prefixes/suffixes from a version string (`v1.0.0-beta+1` -> `1.0.0`).
  static String _cleanVersion(String version) {
    String cleanStr = version.toLowerCase().trim();
    if (cleanStr.startsWith('v')) {
      cleanStr = cleanStr.substring(1);
    }
    if (cleanStr.contains('+')) {
      cleanStr = cleanStr.split('+').first;
    }
    if (cleanStr.contains('-')) {
      cleanStr = cleanStr.split('-').first;
    }
    return cleanStr;
  }

  /// Compares semantic versions. Returns `true` if `remote > local`.
  static bool _isRemoteGreater(String local, String remote) {
    try {
      final List<int> localParts = local
          .split('.')
          .map((e) => int.tryParse(e) ?? 0)
          .toList();
      final List<int> remoteParts = remote
          .split('.')
          .map((e) => int.tryParse(e) ?? 0)
          .toList();

      final int maxLength = localParts.length > remoteParts.length
          ? localParts.length
          : remoteParts.length;

      for (int i = 0; i < maxLength; i++) {
        final int l = i < localParts.length ? localParts[i] : 0;
        final int r = i < remoteParts.length ? remoteParts[i] : 0;
        if (r > l) return true;
        if (r < l) return false;
      }
      return false;
    } catch (_) {
      return false;
    }
  }
}

/// Manages streaming update download, SHA-256 verification in a worker isolate,
/// partial cleanup, cancellation, and OS installer launch outside the UI layer.
class UpdateDownloadController {
  final StreamController<UpdateDownloadSnapshot> _controller =
      StreamController<UpdateDownloadSnapshot>.broadcast();
  UpdateDownloadSnapshot _snapshot = UpdateDownloadSnapshot.idle;
  http.Client? _activeClient;
  int _downloadSeq = 0;
  bool _isCancelled = false;
  bool _isDisposed = false;
  final Set<String> _activePartialPaths = <String>{};

  UpdateDownloadSnapshot get snapshot => _snapshot;
  Stream<UpdateDownloadSnapshot> get stream => _controller.stream;

  void _emit(UpdateDownloadSnapshot next) {
    if (_isDisposed) return;
    _snapshot = next;
    if (!_controller.isClosed) {
      _controller.add(next);
    }
  }

  void cancel() {
    _downloadSeq++;
    _isCancelled = true;
    _activeClient?.close();
    _activeClient = null;
    _emit(
      const UpdateDownloadSnapshot(
        isDownloading: false,
        progress: 0.0,
        status: '',
        errorMessage: 'Download cancelled.',
      ),
    );
  }

  Future<bool> downloadAndInstall({
    required String downloadUrl,
    String expectedSha256Url = '',
  }) async {
    if (_isDisposed || _snapshot.isDownloading) {
      return false;
    }
    _activeClient?.close();
    _activeClient = null;
    final int seq = ++_downloadSeq;
    _isCancelled = false;
    bool isAborted() => _isCancelled || seq != _downloadSeq || _isDisposed;

    _emit(
      const UpdateDownloadSnapshot(
        isDownloading: true,
        progress: 0.0,
        status: 'Starting download...',
        errorMessage: '',
      ),
    );

    final client = http.Client();
    _activeClient = client;
    File? partialFile;
    try {
      final request = http.Request('GET', Uri.parse(downloadUrl));
      final http.StreamedResponse response = await client
          .send(request)
          .timeout(const Duration(seconds: 20));
      if (isAborted()) {
        throw Exception('Download cancelled.');
      }

      if (response.statusCode != 200) {
        throw Exception('Download failed with status: ${response.statusCode}');
      }

      final contentLength = response.contentLength;

      Directory tempDir;
      if (Platform.isAndroid) {
        tempDir =
            (await getExternalStorageDirectory()) ??
            await getTemporaryDirectory();
      } else {
        tempDir = await getTemporaryDirectory();
      }
      if (isAborted()) {
        throw Exception('Download cancelled.');
      }

      final Directory updatesDir = Directory(
        p.join(tempDir.path, 'daphq_updates'),
      );
      if (!updatesDir.existsSync()) {
        updatesDir.createSync(recursive: true);
      }

      final rawSegment =
          Uri.tryParse(downloadUrl)?.pathSegments.lastOrNull ??
          downloadUrl.split('/').last;
      final safeName = rawSegment.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
      final String fileName = safeName.isEmpty ? 'daphq_update.bin' : safeName;
      final File targetFile = File(p.join(updatesDir.path, fileName));
      partialFile = File('${targetFile.path}.partial.$seq');
      _activePartialPaths.add(partialFile.path);

      // Clean up stale downloads and orphaned partials from previous runs
      // while leaving any still-unwinding sibling attempt untouched.
      try {
        for (final entity in updatesDir.listSync()) {
          if (entity is File && !_activePartialPaths.contains(entity.path)) {
            entity.deleteSync();
          }
        }
      } catch (_) {}

      final IOSink sink = partialFile.openWrite();
      // Attach an early no-op observer so async disk errors (e.g. ENOSPC)
      // never escape unhandled before `sink.flush()` / `sink.close()`.
      unawaited(sink.done.then<void>((_) {}, onError: (_) {}));
      int downloaded = 0;
      DateTime lastUiUpdate = DateTime.now();
      try {
        await for (final chunk in response.stream.timeout(
          const Duration(seconds: 30),
        )) {
          if (isAborted()) {
            throw Exception('Download cancelled.');
          }
          sink.add(chunk);
          downloaded += chunk.length;

          final now = DateTime.now();
          if (now.difference(lastUiUpdate).inMilliseconds < 100) {
            continue;
          }
          lastUiUpdate = now;
          if (!isAborted()) {
            final String downloadedMb = (downloaded / (1024 * 1024))
                .toStringAsFixed(1);
            if (contentLength != null && contentLength > 0) {
              final String totalMb = (contentLength / (1024 * 1024))
                  .toStringAsFixed(1);
              _emit(
                UpdateDownloadSnapshot(
                  isDownloading: true,
                  progress: (downloaded / contentLength).clamp(0.0, 1.0),
                  status: '$downloadedMb MB / $totalMb MB',
                ),
              );
            } else {
              _emit(
                UpdateDownloadSnapshot(
                  isDownloading: true,
                  progress: 0.0,
                  status: '$downloadedMb MB downloaded',
                ),
              );
            }
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      if (isAborted()) {
        throw Exception('Download cancelled.');
      }

      if (contentLength != null &&
          contentLength > 0 &&
          downloaded != contentLength) {
        throw Exception(
          'Download incomplete ($downloaded of $contentLength bytes).',
        );
      }

      if (expectedSha256Url.isNotEmpty) {
        if (!isAborted()) {
          _emit(
            UpdateDownloadSnapshot(
              isDownloading: true,
              progress: _snapshot.progress,
              status: 'Verifying download...',
            ),
          );
        }
        final digestResponse = await client
            .get(Uri.parse(expectedSha256Url))
            .timeout(const Duration(seconds: 15));
        if (isAborted()) {
          throw Exception('Download cancelled.');
        }
        if (digestResponse.statusCode != 200) {
          throw Exception('Could not fetch the release checksum.');
        }
        final expectedDigest = UpdateService.parseSha256Digest(
          digestResponse.body,
        );
        if (expectedDigest == null) {
          throw Exception('Invalid release checksum format.');
        }
        final String partialPathForHash = partialFile.path;
        final actualDigest = await Isolate.run(
          () => UpdateService.computeFileSha256(partialPathForHash),
        );
        if (isAborted()) {
          throw Exception('Download cancelled.');
        }
        if (actualDigest != expectedDigest) {
          throw Exception(
            'Integrity check failed. The download was removed — please try again.',
          );
        }
      }

      if (isAborted()) {
        throw Exception('Download cancelled.');
      }

      if (targetFile.existsSync()) {
        targetFile.deleteSync();
      }
      final String renamedPartialPath = partialFile.path;
      partialFile.renameSync(targetFile.path);
      _activePartialPaths.remove(renamedPartialPath);
      partialFile = null;

      if (isAborted()) return false;
      _emit(
        const UpdateDownloadSnapshot(
          isDownloading: true,
          progress: 1.0,
          status: 'Installing...',
        ),
      );

      if (Platform.isWindows) {
        await Process.start(targetFile.path, []);
        exit(0);
      } else if (Platform.isAndroid) {
        final result = await OpenFilex.open(targetFile.path);
        if (result.type != ResultType.done) {
          throw Exception(result.message);
        }
        final bool stillActive = seq == _downloadSeq && !_isDisposed;
        if (stillActive) {
          _emit(UpdateDownloadSnapshot.idle);
        }
        return stillActive;
      }
      _emit(
        const UpdateDownloadSnapshot(
          isDownloading: false,
          progress: 0.0,
          status: '',
          errorMessage:
              'Automatic install is not supported on this platform. Please download from the website.',
        ),
      );
      return false;
    } catch (e) {
      if (partialFile != null) {
        try {
          if (partialFile.existsSync()) partialFile.deleteSync();
        } catch (_) {}
        _activePartialPaths.remove(partialFile.path);
      }
      if (_isDisposed || seq != _downloadSeq) {
        return false;
      }
      final String message = _isCancelled
          ? 'Download cancelled.'
          : e.toString().replaceFirst('Exception: ', '').trim();
      _emit(
        UpdateDownloadSnapshot(
          isDownloading: false,
          progress: 0.0,
          status: '',
          errorMessage: message.isEmpty
              ? 'Failed to download update. Please try again.'
              : message,
        ),
      );
      return false;
    } finally {
      if (identical(_activeClient, client)) {
        _activeClient = null;
      }
      client.close();
    }
  }

  void dispose() {
    _isDisposed = true;
    _downloadSeq++;
    _isCancelled = true;
    _activeClient?.close();
    _activeClient = null;
    unawaited(_controller.close());
  }
}
