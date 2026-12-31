import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Non-pausing push-queue reader over a single-subscription [Socket] or
/// [SecureSocket] that parses an initial newline-delimited JSON header without
/// losing trailing payload bytes and avoids per-packet `StreamIterator`
/// pause/resume syscalls on high-rate bulk streams.
class BufferedSocketReader {
  static const int defaultHighWaterMarkBytes = 4 * 1024 * 1024;
  static const int defaultLowWaterMarkBytes = 2 * 1024 * 1024;

  int _highWaterMarkBytes;
  int _lowWaterMarkBytes;

  StreamSubscription<Uint8List>? _sub;
  final ListQueue<Uint8List> _queue = ListQueue<Uint8List>();
  int _queuedBytes = 0;
  bool _subPaused = false;
  bool _isDone = false;
  Object? _error;
  StackTrace? _errorStack;
  Completer<bool>? _waiter;
  final Completer<void> _closedCompleter = Completer<void>();
  Uint8List _current = Uint8List(0);
  Uint8List _leftover = Uint8List(0);

  bool get isClosed => _isDone;
  Future<void> get closedFuture => _closedCompleter.future;
  int get highWaterMarkBytes => _highWaterMarkBytes;
  int get lowWaterMarkBytes => _lowWaterMarkBytes;

  BufferedSocketReader(
    Socket socket, {
    int highWaterMarkBytes = defaultHighWaterMarkBytes,
    int lowWaterMarkBytes = defaultLowWaterMarkBytes,
  }) : this._withWatermarks(socket, highWaterMarkBytes, lowWaterMarkBytes);

  BufferedSocketReader._withWatermarks(
    Socket socket,
    this._highWaterMarkBytes,
    this._lowWaterMarkBytes,
  ) {
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    _sub = socket.listen(
      _onData,
      onError: _onError,
      onDone: _onDone,
      cancelOnError: true,
    );
  }

  /// Adjusts flow-control watermarks dynamically once a data worker attaches to
  /// a session with known file-size density.
  void updateWatermarks({
    required int highWaterMarkBytes,
    required int lowWaterMarkBytes,
  }) {
    _highWaterMarkBytes = highWaterMarkBytes;
    _lowWaterMarkBytes = lowWaterMarkBytes;
    _maybeResumeSub();
  }

  void _onData(Uint8List data) {
    if (data.isEmpty) return;
    final waiter = _waiter;
    if (waiter != null && _queue.isEmpty) {
      _waiter = null;
      _current = data;
      waiter.complete(true);
      return;
    }
    _queue.addLast(data);
    _queuedBytes += data.length;
    if (!_subPaused && _queuedBytes >= _highWaterMarkBytes) {
      _subPaused = true;
      _sub?.pause();
    }
  }

  void _onError(Object error, StackTrace stackTrace) {
    _error = error;
    _errorStack = stackTrace;
    _isDone = true;
    if (!_closedCompleter.isCompleted) {
      _closedCompleter.complete();
    }
    final waiter = _waiter;
    if (waiter != null) {
      _waiter = null;
      waiter.completeError(error, stackTrace);
    }
  }

  void _onDone() {
    _isDone = true;
    if (!_closedCompleter.isCompleted) {
      _closedCompleter.complete();
    }
    final waiter = _waiter;
    if (waiter != null) {
      _waiter = null;
      waiter.complete(false);
    }
  }

  void _maybeResumeSub() {
    if (_subPaused && _queuedBytes <= _lowWaterMarkBytes && !_isDone) {
      _subPaused = false;
      _sub?.resume();
    }
  }

  /// Synchronously pops the next buffered socket chunk if one is already in
  /// memory, avoiding Future/Completer/Timer overhead on the hot path.
  Uint8List? tryMoveNextSync() {
    if (_queue.isNotEmpty) {
      final chunk = _queue.removeFirst();
      _queuedBytes -= chunk.length;
      _current = chunk;
      _maybeResumeSub();
      return chunk;
    }
    return null;
  }

  Future<({Map<String, dynamic> header, Uint8List initialPayload})?>
  readJsonHeader({required int maxHeaderBytes, required Duration timeout}) async {
    final buffer = BytesBuilder(copy: false);
    final deadline = DateTime.now().add(timeout);

    while (await _moveNextWithDeadline(deadline)) {
      final chunk = _current;
      final newlineIdx = chunk.indexOf(10); // '\n'
      if (newlineIdx != -1) {
        if (newlineIdx > 0) {
          buffer.add(Uint8List.sublistView(chunk, 0, newlineIdx));
        }
        if (buffer.length > maxHeaderBytes) {
          throw const FormatException('HEADER_TOO_LARGE');
        }
        final headerText = utf8.decode(buffer.takeBytes()).trim();
        final decoded = jsonDecode(headerText);
        if (decoded is! Map<String, dynamic>) {
          throw const FormatException('INVALID_HEADER');
        }
        final remaining = newlineIdx + 1 < chunk.length
            ? Uint8List.fromList(chunk.sublist(newlineIdx + 1))
            : Uint8List(0);
        _leftover = remaining;
        return (header: decoded, initialPayload: remaining);
      }

      buffer.add(chunk);
      if (buffer.length > maxHeaderBytes) {
        throw const FormatException('HEADER_TOO_LARGE');
      }
    }
    return null;
  }

  Uint8List takeLeftover() {
    final out = _leftover;
    _leftover = Uint8List(0);
    return out;
  }

  Future<bool> moveNext({Duration? timeout}) {
    final syncChunk = tryMoveNextSync();
    if (syncChunk != null) {
      return Future<bool>.value(true);
    }
    if (_error != null) {
      final err = _error!;
      final st = _errorStack;
      _error = null;
      _errorStack = null;
      return Future<bool>.error(err, st);
    }
    if (_isDone) {
      return Future<bool>.value(false);
    }
    final waiter = Completer<bool>();
    _waiter = waiter;
    if (timeout == null) {
      return waiter.future;
    }
    return waiter.future.timeout(
      timeout,
      onTimeout: () {
        if (identical(_waiter, waiter)) {
          _waiter = null;
        }
        throw TimeoutException('Socket read timed out', timeout);
      },
    );
  }

  Uint8List get current => _current;

  /// Consumes newline-delimited UTF-8 lines using the single underlying
  /// subscription so callers never double-subscribe to a [Socket].
  Future<void> drainLines({
    required void Function(String line) onLine,
    void Function(Object error)? onError,
    void Function()? onDone,
    int maxLineBytes = 1024 * 1024,
  }) async {
    final List<int> lineBuffer = <int>[];
    if (_leftover.isNotEmpty) {
      lineBuffer.addAll(_leftover);
      _leftover = Uint8List(0);
    }

    void flushLines() {
      while (true) {
        final idx = lineBuffer.indexOf(10); // '\n'
        if (idx == -1) {
          if (lineBuffer.length > maxLineBytes) {
            throw const FormatException('Control line exceeded maximum size');
          }
          break;
        }
        if (idx > maxLineBytes) {
          throw const FormatException('Control line exceeded maximum size');
        }
        final line = utf8
            .decode(lineBuffer.sublist(0, idx), allowMalformed: true)
            .trim();
        lineBuffer.removeRange(0, idx + 1);
        if (line.isNotEmpty) {
          onLine(line);
        }
      }
    }

    try {
      flushLines();
      while (await moveNext()) {
        lineBuffer.addAll(_current);
        flushLines();
      }
      if (lineBuffer.isNotEmpty) {
        final trailing = utf8.decode(lineBuffer, allowMalformed: true).trim();
        lineBuffer.clear();
        if (trailing.isNotEmpty) {
          onLine(trailing);
        }
      }
      onDone?.call();
    } catch (e) {
      onError?.call(e);
    }
  }

  Future<void> cancel() async {
    _isDone = true;
    if (!_closedCompleter.isCompleted) {
      _closedCompleter.complete();
    }
    _queue.clear();
    _queuedBytes = 0;
    final waiter = _waiter;
    if (waiter != null && !waiter.isCompleted) {
      _waiter = null;
      waiter.complete(false);
    }
    final sub = _sub;
    _sub = null;
    try {
      await sub?.cancel();
    } catch (_) {}
  }

  Future<bool> _moveNextWithDeadline(DateTime deadline) {
    final syncChunk = tryMoveNextSync();
    if (syncChunk != null) {
      return Future<bool>.value(true);
    }
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      throw TimeoutException('Header read timed out');
    }
    return moveNext(timeout: remaining);
  }
}
