/// Converts a [Uri] returned by `FilePicker.pickDirectory()` into a native
/// filesystem directory path across desktop (`file://`) and Android SAF
/// (`content://.../tree/...`) storage roots.
String? resolvePickedDirectoryPath(
  Uri? uri, {
  String androidExternalStorageRoot = '/storage/emulated/0',
  bool? windows,
}) {
  if (uri == null) return null;

  String stripTrailingSeparators(String path) {
    var result = path;
    while (result.length > 1 &&
        (result.endsWith('/') || result.endsWith('\\')) &&
        !RegExp(r'^[A-Za-z]:[\\/]$').hasMatch(result)) {
      result = result.substring(0, result.length - 1);
    }
    return result;
  }

  if (uri.isScheme('file')) {
    final filePath = uri.toFilePath(windows: windows);
    return filePath.isEmpty ? null : stripTrailingSeparators(filePath);
  }

  if (uri.isScheme('content')) {
    final authority = uri.authority.toLowerCase();
    final bool isExternalStorage =
        authority == 'com.android.externalstorage.documents';
    final bool isDownloadsProvider =
        authority == 'com.android.providers.downloads.documents';
    if (!isExternalStorage && !isDownloadsProvider) {
      return null;
    }

    // Dart's Uri.pathSegments already percent-decodes each segment once;
    // do NOT call Uri.decodeComponent again (breaks literal '%' and '%20').
    final segments = uri.pathSegments;
    String? docId;
    final treeIdx = segments.indexOf('tree');
    if (treeIdx != -1 && treeIdx + 1 < segments.length) {
      docId = segments[treeIdx + 1];
    } else {
      final docIdx = segments.indexOf('document');
      if (docIdx != -1 && docIdx + 1 < segments.length) {
        docId = segments[docIdx + 1];
      }
    }
    if (docId == null || docId.isEmpty) return null;

    final cleanRoot = stripTrailingSeparators(androidExternalStorageRoot);
    if (isDownloadsProvider) {
      if (docId == 'downloads') {
        return '$cleanRoot/Download';
      }
      if (docId.startsWith('raw:')) {
        final rawPath = docId.substring(4);
        if (rawPath.isEmpty || !rawPath.startsWith('/')) return null;
        if (rawPath.split(RegExp(r'[/\\]')).any((part) => part == '..')) {
          return null;
        }
        return stripTrailingSeparators(rawPath);
      }
      // Virtual MediaStore IDs (e.g. msd:1000000033 / msf:...) do not map
      // directly to a filesystem path — reject instead of fabricating /storage/msd/...
      return null;
    }

    final colonIdx = docId.indexOf(':');
    if (colonIdx == -1) {
      return null;
    }

    final volumeId = docId.substring(0, colonIdx);
    final relPath = docId
        .substring(colonIdx + 1)
        .replaceAll(RegExp(r'^/+'), '');
    if (relPath.split('/').any((part) => part == '..')) {
      return null;
    }

    final String baseVolume;
    final lowerVolume = volumeId.toLowerCase();
    if (lowerVolume == 'primary') {
      baseVolume = cleanRoot;
    } else if (lowerVolume == 'home') {
      baseVolume = '$cleanRoot/Documents';
    } else if (RegExp(
      r'^(?:[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}|[0-9A-Fa-f]{16}|[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})$',
    ).hasMatch(volumeId)) {
      baseVolume = '/storage/$volumeId';
    } else {
      return null;
    }

    return relPath.isEmpty
        ? baseVolume
        : stripTrailingSeparators('$baseVolume/$relPath');
  }

  if (uri.scheme.isEmpty && uri.path.isNotEmpty) {
    return stripTrailingSeparators(uri.path);
  }

  return null;
}
