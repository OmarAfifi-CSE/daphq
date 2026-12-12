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
    final segments = uri.pathSegments;
    String? docId;
    final treeIdx = segments.indexOf('tree');
    if (treeIdx != -1 && treeIdx + 1 < segments.length) {
      docId = Uri.decodeComponent(segments[treeIdx + 1]);
    } else {
      final docIdx = segments.indexOf('document');
      if (docIdx != -1 && docIdx + 1 < segments.length) {
        docId = Uri.decodeComponent(segments[docIdx + 1]);
      }
    }
    if (docId == null || docId.isEmpty) return null;

    final cleanRoot = stripTrailingSeparators(androidExternalStorageRoot);
    if (uri.authority == 'com.android.providers.downloads.documents') {
      if (docId == 'downloads') {
        return '$cleanRoot/Download';
      }
      if (docId.startsWith('raw:')) {
        final rawPath = docId.substring(4);
        return rawPath.isEmpty ? null : stripTrailingSeparators(rawPath);
      }
    }

    final colonIdx = docId.indexOf(':');
    if (colonIdx == -1) {
      final rel = docId.replaceAll(RegExp(r'^/+'), '');
      return rel.isEmpty ? cleanRoot : stripTrailingSeparators('$cleanRoot/$rel');
    }

    final volumeId = docId.substring(0, colonIdx);
    final relPath = docId
        .substring(colonIdx + 1)
        .replaceAll(RegExp(r'^/+'), '');

    final String baseVolume;
    if (volumeId.toLowerCase() == 'primary') {
      baseVolume = cleanRoot;
    } else if (volumeId.toLowerCase() == 'home') {
      baseVolume = '$cleanRoot/Documents';
    } else {
      baseVolume = '/storage/$volumeId';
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
