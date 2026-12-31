import 'protocol_constants.dart';

class ChunkTask {
  final int fileIndex;
  final String absPath;
  final int offset;
  final int length;

  const ChunkTask({
    required this.fileIndex,
    required this.absPath,
    required this.offset,
    required this.length,
  });
}

/// Lock-free O(1)-memory work-stealing scheduler dividing non-empty files into
/// chunks. Supports optional [initialOffsets] (`fileIndex -> verifiedOffset`)
/// for seamless resumable transfers.
class ChunkWorkStealer {
  final List<Map<String, dynamic>> _files;
  final int _chunkSize;
  final Map<int, int> _initialOffsets;
  int _fileIndex = 0;
  int _offset = 0;
  bool _initializedCurrentFile = false;

  ChunkWorkStealer(
    List<Map<String, dynamic>> files, {
    int chunkSize = daphqChunkSizeBytes,
    Map<int, int>? initialOffsets,
  }) : this._internal(files, chunkSize, initialOffsets ?? const <int, int>{});

  ChunkWorkStealer._internal(
    this._files,
    this._chunkSize,
    this._initialOffsets,
  );

  void _advanceToNextPendingFile() {
    while (_fileIndex < _files.length) {
      final size = _files[_fileIndex]['size'] as int;
      if (!_initializedCurrentFile) {
        final resumeOffset = _initialOffsets[_fileIndex] ?? 0;
        _offset = resumeOffset > 0
            ? (resumeOffset > size ? size : resumeOffset)
            : 0;
        _initializedCurrentFile = true;
      }
      if (size <= 0 || _offset >= size) {
        _fileIndex++;
        _offset = 0;
        _initializedCurrentFile = false;
        continue;
      }
      return;
    }
  }

  /// Returns `true` when the next pending work unit is a complete tiny file
  /// (`offset == 0 && 0 < size <= maxBytes`), eligible for async read prefetch.
  bool peekNextIsTiny(int maxBytes) {
    _advanceToNextPendingFile();
    if (_fileIndex >= _files.length) return false;
    final size = _files[_fileIndex]['size'] as int;
    return _offset == 0 && size > 0 && size <= maxBytes;
  }

  ChunkTask? nextTask() {
    _advanceToNextPendingFile();
    if (_fileIndex >= _files.length) return null;

    final entry = _files[_fileIndex];
    final size = entry['size'] as int;
    final remaining = size - _offset;
    final len = remaining <= _chunkSize ? remaining : _chunkSize;
    final task = ChunkTask(
      fileIndex: _fileIndex,
      absPath: entry['absPath'] as String,
      offset: _offset,
      length: len,
    );
    _offset += len;
    if (_offset >= size) {
      _fileIndex++;
      _offset = 0;
      _initializedCurrentFile = false;
    }
    return task;
  }
}
