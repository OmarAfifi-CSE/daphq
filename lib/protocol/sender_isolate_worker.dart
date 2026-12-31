import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/app_constants.dart';
import 'buffered_socket_reader.dart';
import 'chunk_work_stealer.dart';
import 'frame_codec.dart';
import 'isolate_transfer_codec.dart';
import 'protocol_constants.dart';
import 'socket_error_mapper.dart';
import 'tiny_file_prefetcher.dart';
import 'transfer_buffer_pool.dart';
import 'transfer_socket_transport.dart';

/// Outcome returned by [SenderIsolateHandle.awaitCompletion].
class SenderIsolateOutcome {
  final bool fallbackToMain;

  const SenderIsolateOutcome({this.fallbackToMain = false});
}

/// Main-isolate controller handle for a dedicated background sender data-plane
/// [Isolate] that owns disk reads, prefetching, `DQC2` framing, buffer pools,
/// and all parallel data-worker sockets (zero payload bytes cross isolates).
class SenderIsolateHandle {
  final Isolate _isolate;
  final ReceivePort _mainPort;
  final ReceivePort _errorPort;
  final ReceivePort _exitPort;
  SendPort? _cmdPort;

  final Completer<SenderIsolateOutcome> _completion =
      Completer<SenderIsolateOutcome>();
  final void Function(int deltaBytes, String fileName) _onProgress;

  int? _boundPort;
  bool _boundIsTls = false;
  bool _hasConnectedWorker = false;
  bool _closed = false;
  bool _abortRequested = false;
  Timer? _abortWatchdog;

  int? get boundPort => _boundPort;
  bool get boundIsTls => _boundIsTls;
  bool get hasConnectedWorker => _hasConnectedWorker;

  SenderIsolateHandle._(
    this._isolate,
    this._mainPort,
    this._errorPort,
    this._exitPort,
    this._onProgress,
  ) {
    _completion.future.catchError((_) => const SenderIsolateOutcome());
  }

  /// Spawns a background sender isolate for forward (outbound-worker) transfers.
  static Future<SenderIsolateHandle> spawnOutbound({
    required List<Map<String, dynamic>> fileList,
    required int totalSizeBytes,
    required int nonEmptyFileCount,
    required int acceptedStreams,
    required Map<int, int> resumeOffsets,
    required String targetIp,
    required int primaryPort,
    required bool useTls,
    required String? observedPeerFp,
    required String sessionId,
    required int? fastDataPort,
    required int? tlsDataPort,
    required String? readyDataToken,
    required bool isDesktop,
    int flushTimeoutMs = 60000,
    required void Function(int deltaBytes, String fileName) onProgress,
  }) {
    return _spawn(
      initMessage: <String, dynamic>{
        'mode': 'outbound',
        'fileList': _sanitizeFileList(fileList),
        'totalSizeBytes': totalSizeBytes,
        'nonEmptyFileCount': nonEmptyFileCount,
        'acceptedStreams': acceptedStreams,
        'resumeOffsets': resumeOffsets,
        'targetIp': targetIp,
        'primaryPort': primaryPort,
        'useTls': useTls,
        'observedPeerFp': observedPeerFp,
        'sessionId': sessionId,
        'fastDataPort': fastDataPort,
        'tlsDataPort': tlsDataPort,
        'readyDataToken': readyDataToken,
        'isDesktop': isDesktop,
        'flushTimeoutMs': flushTimeoutMs,
      },
      onProgress: onProgress,
    );
  }

  /// Spawns a background sender isolate in 2-phase Reverse-Connect bind mode:
  /// binds a dedicated plain or pinned-TLS server inside the isolate first,
  /// reports [boundPort] immediately for metadata negotiation, and later pumps
  /// chunks once [startReverse] is invoked after `READY`.
  static Future<SenderIsolateHandle> spawnReverseBind({
    required bool bindTls,
    required String sessionId,
    required String expectedPeerIp,
    required String? expectedReverseToken,
    required String? expectedDataToken,
    int maxStreams = 8,
    String? certificatePem,
    String? privateKeyPem,
    required void Function(int deltaBytes, String fileName) onProgress,
  }) {
    return _spawn(
      initMessage: <String, dynamic>{
        'mode': 'reverseBind',
        'bindTls': bindTls,
        'sessionId': sessionId,
        'expectedPeerIp': expectedPeerIp,
        'expectedReverseToken': expectedReverseToken,
        'expectedDataToken': expectedDataToken,
        'maxStreams': maxStreams,
        'certificatePem': certificatePem,
        'privateKeyPem': privateKeyPem,
      },
      onProgress: onProgress,
    );
  }

  static List<Map<String, dynamic>> _sanitizeFileList(
    List<Map<String, dynamic>> fileList,
  ) {
    return List<Map<String, dynamic>>.generate(fileList.length, (i) {
      final f = fileList[i];
      return <String, dynamic>{
        'path': f['path'] as String,
        'absPath': f['absPath'] as String,
        'size': f['size'] as int,
      };
    }, growable: false);
  }

  static Future<SenderIsolateHandle> _spawn({
    required Map<String, dynamic> initMessage,
    required void Function(int deltaBytes, String fileName) onProgress,
  }) async {
    final mainPort = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    final readyCompleter = Completer<void>();

    final Isolate isolate;
    try {
      isolate = await Isolate.spawn<Map<String, dynamic>>(
        _senderIsolateMain,
        <String, dynamic>{...initMessage, 'replyPort': mainPort.sendPort},
        onError: errorPort.sendPort,
        onExit: exitPort.sendPort,
        debugName: 'daphq_sender_data_worker',
      );
    } catch (_) {
      mainPort.close();
      errorPort.close();
      exitPort.close();
      rethrow;
    }

    final handle = SenderIsolateHandle._(
      isolate,
      mainPort,
      errorPort,
      exitPort,
      onProgress,
    );

    void finishError(Object err, {bool killIsolate = false}) {
      if (killIsolate) {
        try {
          handle._isolate.kill(priority: Isolate.immediate);
        } catch (_) {}
      }
      if (!readyCompleter.isCompleted) {
        readyCompleter.completeError(err);
      }
      if (!handle._completion.isCompleted) {
        handle._completion.completeError(err);
      }
      handle._cleanupPorts();
    }

    mainPort.listen((dynamic raw) {
      if (raw is! Map) return;
      final msg = raw.cast<String, dynamic>();
      final String type = (msg['type'] as String?) ?? '';
      switch (type) {
        case IsolateTransferMsg.ready:
          handle._cmdPort = msg['cmdPort'] as SendPort?;
          handle._boundPort = (msg['boundPort'] as num?)?.toInt();
          handle._boundIsTls = msg['boundIsTls'] == true;
          if (!readyCompleter.isCompleted) {
            readyCompleter.complete();
          }
          break;
        case IsolateTransferMsg.workerConnected:
          handle._hasConnectedWorker = true;
          break;
        case IsolateTransferMsg.progress:
          final int delta = (msg['deltaBytes'] as num?)?.toInt() ?? 0;
          final String fileName = (msg['fileName'] as String?) ?? '';
          handle._onProgress(delta, fileName);
          break;
        case IsolateTransferMsg.done:
          if (!handle._completion.isCompleted) {
            handle._completion.complete(const SenderIsolateOutcome());
          }
          handle._cleanupPorts();
          break;
        case IsolateTransferMsg.fallbackToMain:
          if (!handle._completion.isCompleted) {
            handle._completion.complete(
              const SenderIsolateOutcome(fallbackToMain: true),
            );
          }
          handle._cleanupPorts();
          break;
        case IsolateTransferMsg.aborted:
          finishError((msg['reason'] as String?) ?? 'Transfer Cancelled');
          break;
        case IsolateTransferMsg.error:
          finishError(decodeIsolateTransferError(msg));
          break;
      }
    });

    errorPort.listen((dynamic err) {
      finishError('Sender data isolate crashed: $err', killIsolate: true);
    });

    exitPort.listen((dynamic _) {
      if (!readyCompleter.isCompleted) {
        readyCompleter.completeError('Sender data isolate exited before ready');
      }
      if (!handle._completion.isCompleted) {
        handle._completion.completeError(
          handle._abortRequested
              ? 'Transfer Cancelled'
              : 'Sender data isolate exited unexpectedly',
        );
      }
      handle._cleanupPorts();
    });

    try {
      await readyCompleter.future.timeout(const Duration(seconds: 5));
      return handle;
    } catch (_) {
      handle.abort(reason: 'Sender isolate startup failed');
      rethrow;
    }
  }

  /// Transitions a `reverseBind` isolate from listening into active chunk
  /// streaming once `READY` arrives from the receiver.
  void startReverse({
    required List<Map<String, dynamic>> fileList,
    required int totalSizeBytes,
    required int nonEmptyFileCount,
    required int acceptedStreams,
    required Map<int, int> resumeOffsets,
    required bool isDesktop,
    int flushTimeoutMs = 60000,
  }) {
    if (_closed || _abortRequested) return;
    _cmdPort?.send(<String, dynamic>{
      'cmd': IsolateTransferMsg.cmdStart,
      'fileList': _sanitizeFileList(fileList),
      'totalSizeBytes': totalSizeBytes,
      'nonEmptyFileCount': nonEmptyFileCount,
      'acceptedStreams': acceptedStreams,
      'resumeOffsets': resumeOffsets,
      'isDesktop': isDesktop,
      'flushTimeoutMs': flushTimeoutMs,
    });
  }

  /// Forwards a receiver control-plane keepalive (`{"s":"k"}`) so active
  /// worker flush timeouts reset accurately during slow receiver disk drains.
  void notifyKeepalive() {
    if (_closed || _abortRequested) return;
    _cmdPort?.send(const <String, dynamic>{
      'cmd': IsolateTransferMsg.cmdKeepalive,
    });
  }

  /// Cleanly shuts down an unused reverse-bind isolate when the peer fell back
  /// to the primary control port on the main isolate.
  void abortForMainFallback() {
    if (_closed || _hasConnectedWorker) return;
    if (_cmdPort != null) {
      _cmdPort!.send(const <String, dynamic>{
        'cmd': IsolateTransferMsg.cmdFallbackToMain,
      });
    } else if (!_completion.isCompleted) {
      _completion.complete(const SenderIsolateOutcome(fallbackToMain: true));
      _cleanupPorts();
      try {
        _isolate.kill(priority: Isolate.immediate);
      } catch (_) {}
    }
  }

  /// Aborts all in-flight isolate workers immediately, arming a 5-second
  /// kill watchdog so a worker wedged in OS disk I/O (e.g. disconnected USB /
  /// stalled FUSE) can never deadlock `awaitCompletion()`.
  void abort({String? reason}) {
    _abortRequested = true;
    final String effectiveReason = reason ?? 'Transfer Cancelled';
    if (!_closed && _cmdPort != null) {
      _cmdPort!.send(<String, dynamic>{
        'cmd': IsolateTransferMsg.cmdAbort,
        'reason': effectiveReason,
      });
      _abortWatchdog ??= Timer(const Duration(seconds: 5), () {
        if (!_completion.isCompleted) {
          _completion.completeError(effectiveReason);
        }
        if (!_closed) {
          try {
            _isolate.kill(priority: Isolate.immediate);
          } catch (_) {}
          _cleanupPorts();
        }
      });
    } else if (!_completion.isCompleted) {
      _completion.completeError(effectiveReason);
      _cleanupPorts();
      try {
        _isolate.kill(priority: Isolate.immediate);
      } catch (_) {}
    }
  }

  /// Waits for the background isolate to finish streaming all chunks (or fail).
  Future<SenderIsolateOutcome> awaitCompletion() => _completion.future;

  /// Ensures the isolate has fully terminated before cleaning up transfer state.
  Future<void> ensureDisposed() async {
    if (!_closed) {
      abort();
      try {
        await _completion.future.timeout(const Duration(seconds: 2));
      } catch (_) {
        if (!_completion.isCompleted) {
          _completion.completeError('Transfer Cancelled');
        }
        if (!_closed) {
          try {
            _isolate.kill(priority: Isolate.immediate);
          } catch (_) {}
          _cleanupPorts();
        }
      }
    }
  }

  void _cleanupPorts() {
    _abortWatchdog?.cancel();
    _abortWatchdog = null;
    if (_closed) return;
    _closed = true;
    _cmdPort = null;
    _mainPort.close();
    _errorPort.close();
    _exitPort.close();
  }
}

@pragma('vm:entry-point')
Future<void> _senderIsolateMain(Map<String, dynamic> init) async {
  final SendPort replyPort = init['replyPort'] as SendPort;
  final ReceivePort cmdPort = ReceivePort();
  final String mode = (init['mode'] as String?) ?? 'outbound';

  bool aborted = false;
  bool fallbackRequested = false;
  bool notifiedFirstWorker = false;
  String abortReason = 'Transfer Cancelled';
  Object? firstWorkerError;

  final Completer<void> abortSignal = Completer<void>();
  final Set<void Function()> abortListeners = <void Function()>{};
  final Set<void Function()> keepaliveListeners = <void Function()>{};
  final List<Socket> workerSockets = <Socket>[];
  final Set<Socket> pendingHandshakeSockets = <Socket>{};
  final Set<BufferedSocketReader> pendingHandshakeReaders =
      <BufferedSocketReader>{};
  final List<BufferedSocketReader> auxiliaryReaders = <BufferedSocketReader>[];
  final ListQueue<Completer<Socket>> reverseDataWaiters =
      ListQueue<Completer<Socket>>();
  final List<Socket> reverseUnclaimedData = <Socket>[];
  ServerSocket? reversePlainServer;
  SecureServerSocket? reverseSecureServer;
  StreamSubscription<Socket>? reverseAcceptSub;
  TinyFilePrefetcher? activePrefetcher;
  Completer<Map<String, dynamic>>? startCompleter;
  int expectedReverseWorkerCap = (init['maxStreams'] as num?)?.toInt() ?? 8;
  int acceptedReverseWorkers = 0;

  bool isAborted() => aborted || fallbackRequested;

  void fireAbortListeners() {
    if (!abortSignal.isCompleted) {
      abortSignal.complete();
    }
    for (final cb in abortListeners.toList()) {
      cb();
    }
    abortListeners.clear();
  }

  Future<void> closeReverseServers() async {
    unawaited(reverseAcceptSub?.cancel());
    reverseAcceptSub = null;
    unawaited(reversePlainServer?.close());
    unawaited(reverseSecureServer?.close());
    reversePlainServer = null;
    reverseSecureServer = null;
  }

  void tearDownSockets(Object err) {
    activePrefetcher?.cancel();
    fireAbortListeners();
    for (final waiter in reverseDataWaiters.toList()) {
      if (!waiter.isCompleted) {
        waiter.completeError(err);
      }
    }
    reverseDataWaiters.clear();
    for (final sock in pendingHandshakeSockets.toList()) {
      try {
        sock.destroy();
      } catch (_) {}
    }
    pendingHandshakeSockets.clear();
    for (final rdr in pendingHandshakeReaders.toList()) {
      unawaited(rdr.cancel());
    }
    pendingHandshakeReaders.clear();
    for (final sock in reverseUnclaimedData.toList()) {
      try {
        sock.destroy();
      } catch (_) {}
    }
    reverseUnclaimedData.clear();
    for (final ws in workerSockets.toList()) {
      try {
        ws.destroy();
      } catch (_) {}
    }
    workerSockets.clear();
    for (final rdr in auxiliaryReaders.toList()) {
      unawaited(rdr.cancel());
    }
    auxiliaryReaders.clear();
    unawaited(closeReverseServers());
  }

  cmdPort.listen((dynamic raw) {
    if (raw is! Map) return;
    final cmd = (raw['cmd'] as String?) ?? '';
    switch (cmd) {
      case IsolateTransferMsg.cmdStart:
        final sc = startCompleter;
        if (sc != null && !sc.isCompleted) {
          sc.complete(raw.cast<String, dynamic>());
        }
        break;
      case IsolateTransferMsg.cmdKeepalive:
        for (final cb in keepaliveListeners.toList()) {
          cb();
        }
        break;
      case IsolateTransferMsg.cmdFallbackToMain:
        // Never kill an active isolate session that already accepted a worker
        // or was explicitly aborted.
        if (notifiedFirstWorker || aborted) return;
        fallbackRequested = true;
        final sc = startCompleter;
        if (sc != null && !sc.isCompleted) {
          sc.completeError('FALLBACK_TO_MAIN');
        }
        tearDownSockets('FALLBACK_TO_MAIN');
        break;
      case IsolateTransferMsg.cmdAbort:
        aborted = true;
        abortReason = (raw['reason'] as String?) ?? 'Transfer Cancelled';
        final sc = startCompleter;
        if (sc != null && !sc.isCompleted) {
          sc.completeError(abortReason);
        }
        tearDownSockets(abortReason);
        break;
    }
  });

  // Batched progress reporter: coalesces tiny-file bursts to <= 10 msgs/sec
  // while guaranteeing immediate first-byte signal and exact final flush.
  int pendingDeltaBytes = 0;
  String pendingFileName = '';
  bool sentFirstProgress = false;
  DateTime lastProgressEmit = DateTime.fromMillisecondsSinceEpoch(0);

  void flushProgress({bool force = false}) {
    if (pendingDeltaBytes <= 0) return;
    final int delta = pendingDeltaBytes;
    final String name = pendingFileName;
    pendingDeltaBytes = 0;
    lastProgressEmit = DateTime.now();
    sentFirstProgress = true;
    replyPort.send(<String, dynamic>{
      'type': IsolateTransferMsg.progress,
      'deltaBytes': delta,
      'fileName': name,
    });
  }

  void reportBytesSent(int deltaBytes, String fileName) {
    if (isAborted()) return;
    pendingDeltaBytes += deltaBytes;
    if (fileName.isNotEmpty) {
      pendingFileName = fileName;
    }
    if (!sentFirstProgress) {
      flushProgress();
      return;
    }
    if (DateTime.now().difference(lastProgressEmit).inMilliseconds >= 100) {
      flushProgress();
    }
  }

  int flushTimeoutMs = (init['flushTimeoutMs'] as num?)?.toInt() ?? 60000;

  Future<void> flushWithTimeout(Socket socket) async {
    if (isAborted()) throw abortReason;
    final completer = Completer<void>();
    late Timer timer;
    void armFlushTimer() {
      timer = Timer(Duration(milliseconds: flushTimeoutMs), () {
        if (!completer.isCompleted) {
          try {
            socket.destroy();
          } catch (_) {}
          completer.completeError(
            TimeoutException('Connection lost while sending data.'),
          );
        }
      });
    }

    void onAbort() {
      if (!completer.isCompleted) {
        completer.completeError(
          fallbackRequested ? 'FALLBACK_TO_MAIN' : abortReason,
        );
      }
    }

    void onKeepalive() {
      if (completer.isCompleted || isAborted()) return;
      timer.cancel();
      armFlushTimer();
    }

    armFlushTimer();
    abortListeners.add(onAbort);
    keepaliveListeners.add(onKeepalive);
    socket.flush().then<void>(
      (_) {
        if (!completer.isCompleted) completer.complete();
      },
      onError: (Object err, StackTrace st) {
        if (!completer.isCompleted) completer.completeError(err, st);
      },
    );
    try {
      await completer.future;
    } finally {
      timer.cancel();
      abortListeners.remove(onAbort);
      keepaliveListeners.remove(onKeepalive);
    }
  }

  Future<ElectedDataSocket> dialWithAbortRace(
    Future<ElectedDataSocket> Function() dialFn,
  ) async {
    final result = Completer<ElectedDataSocket>();
    unawaited(
      abortSignal.future.then((_) {
        if (!result.isCompleted) {
          result.completeError(
            fallbackRequested ? 'FALLBACK_TO_MAIN' : abortReason,
          );
        }
      }),
    );
    unawaited(
      dialFn().then(
        (elected) {
          if (result.isCompleted || isAborted()) {
            try {
              elected.socket.destroy();
            } catch (_) {}
            return;
          }
          result.complete(elected);
        },
        onError: (Object err, StackTrace st) {
          if (!result.isCompleted) {
            result.completeError(err, st);
          }
        },
      ),
    );
    return result.future;
  }

  try {
    final String sessionId = (init['sessionId'] as String?) ?? '';
    late final List<Map<String, dynamic>> fileList;
    late final int totalSizeBytes;
    late final int nonEmptyFileCount;
    late final int acceptedStreams;
    late final Map<int, int> resumeOffsets;
    late final bool isDesktop;

    if (mode == 'reverseBind') {
      final bool bindTls = init['bindTls'] == true;
      final String expectedPeerIp = (init['expectedPeerIp'] as String?) ?? '';
      final String? expectedReverseToken =
          init['expectedReverseToken'] as String?;
      final String? expectedDataToken = init['expectedDataToken'] as String?;

      late final Stream<Socket> acceptStream;
      late final int boundPort;
      if (bindTls) {
        final ctx = createServerSecurityContextFromPem(
          certificatePem: init['certificatePem'] as String,
          privateKeyPem: init['privateKeyPem'] as String,
        );
        final srv = await SecureServerSocket.bind(
          InternetAddress.anyIPv4,
          0,
          ctx,
          shared: true,
        );
        reverseSecureServer = srv;
        acceptStream = srv;
        boundPort = srv.port;
      } else {
        final srv = await ServerSocket.bind(
          InternetAddress.anyIPv4,
          0,
          shared: true,
        );
        reversePlainServer = srv;
        acceptStream = srv;
        boundPort = srv.port;
      }

      reverseAcceptSub = acceptStream.listen(
        (Socket incoming) {
          suppressUnhandledSocketDone(incoming);
          final String? remoteIp = trySocketRemoteIp(incoming);
          if (isAborted() ||
              remoteIp == null ||
              (expectedPeerIp.isNotEmpty && remoteIp != expectedPeerIp) ||
              (acceptedReverseWorkers + pendingHandshakeSockets.length >=
                  expectedReverseWorkerCap)) {
            incoming.destroy();
            return;
          }
          pendingHandshakeSockets.add(incoming);
          unawaited(() async {
            BufferedSocketReader? reader;
            try {
              incoming.setOption(SocketOption.tcpNoDelay, true);
              reader = BufferedSocketReader(incoming);
              pendingHandshakeReaders.add(reader);
              final res = await reader.readJsonHeader(
                maxHeaderBytes: 64 * 1024,
                timeout: const Duration(seconds: 10),
              );
              pendingHandshakeReaders.remove(reader);
              pendingHandshakeSockets.remove(incoming);
              if (res == null ||
                  isAborted() ||
                  acceptedReverseWorkers >= expectedReverseWorkerCap) {
                await reader.cancel();
                incoming.destroy();
                return;
              }
              if (expectedReverseToken != null &&
                  expectedReverseToken.isNotEmpty &&
                  res.header['reverseToken'] != expectedReverseToken) {
                await reader.cancel();
                incoming.destroy();
                return;
              }
              if (res.header['role'] != 'data' ||
                  res.header['sessionId'] != sessionId) {
                await reader.cancel();
                incoming.destroy();
                return;
              }
              if (expectedDataToken != null &&
                  expectedDataToken.isNotEmpty &&
                  res.header['dataToken'] != expectedDataToken) {
                await reader.cancel();
                incoming.destroy();
                return;
              }

              acceptedReverseWorkers++;
              auxiliaryReaders.add(reader);
              if (!notifiedFirstWorker) {
                notifiedFirstWorker = true;
                replyPort.send(const <String, dynamic>{
                  'type': IsolateTransferMsg.workerConnected,
                });
              }
              if (acceptedReverseWorkers >= expectedReverseWorkerCap) {
                unawaited(closeReverseServers());
              }

              while (reverseDataWaiters.isNotEmpty) {
                final waiter = reverseDataWaiters.removeFirst();
                if (!waiter.isCompleted) {
                  waiter.complete(incoming);
                  return;
                }
              }
              reverseUnclaimedData.add(incoming);
            } catch (_) {
              pendingHandshakeSockets.remove(incoming);
              if (reader != null) {
                pendingHandshakeReaders.remove(reader);
                await reader.cancel();
              }
              incoming.destroy();
            }
          }());
        },
        onError: (_) {},
        cancelOnError: false,
      );

      startCompleter = Completer<Map<String, dynamic>>();
      replyPort.send(<String, dynamic>{
        'type': IsolateTransferMsg.ready,
        'cmdPort': cmdPort.sendPort,
        'boundPort': boundPort,
        'boundIsTls': bindTls,
      });

      final startMsg = await startCompleter.future;
      if (isAborted()) {
        if (fallbackRequested && !aborted) {
          replyPort.send(const <String, dynamic>{
            'type': IsolateTransferMsg.fallbackToMain,
          });
        } else {
          replyPort.send(<String, dynamic>{
            'type': IsolateTransferMsg.aborted,
            'reason': abortReason,
          });
        }
        return;
      }

      fileList = (startMsg['fileList'] as List)
          .cast<Map>()
          .map((e) => e.cast<String, dynamic>())
          .toList(growable: false);
      totalSizeBytes = (startMsg['totalSizeBytes'] as num).toInt();
      nonEmptyFileCount = (startMsg['nonEmptyFileCount'] as num).toInt();
      acceptedStreams = (startMsg['acceptedStreams'] as num).toInt();
      expectedReverseWorkerCap = acceptedStreams;
      if (acceptedReverseWorkers >= acceptedStreams) {
        unawaited(closeReverseServers());
      }
      resumeOffsets = (startMsg['resumeOffsets'] as Map).map(
        (k, v) => MapEntry((k as num).toInt(), (v as num).toInt()),
      );
      isDesktop = startMsg['isDesktop'] == true;
      flushTimeoutMs =
          (startMsg['flushTimeoutMs'] as num?)?.toInt() ?? flushTimeoutMs;
    } else {
      replyPort.send(<String, dynamic>{
        'type': IsolateTransferMsg.ready,
        'cmdPort': cmdPort.sendPort,
      });
      fileList = (init['fileList'] as List)
          .cast<Map>()
          .map((e) => e.cast<String, dynamic>())
          .toList(growable: false);
      totalSizeBytes = (init['totalSizeBytes'] as num).toInt();
      nonEmptyFileCount = (init['nonEmptyFileCount'] as num).toInt();
      acceptedStreams = (init['acceptedStreams'] as num).toInt();
      resumeOffsets = (init['resumeOffsets'] as Map).map(
        (k, v) => MapEntry((k as num).toInt(), (v as num).toInt()),
      );
      isDesktop = init['isDesktop'] == true;
    }

    final int workerChunkSize = TransferTuningProfile.resolveSenderChunkSize(
      totalSizeBytes: totalSizeBytes,
      nonEmptyFileCount: nonEmptyFileCount,
      isDesktop: isDesktop,
    );
    final stealer = ChunkWorkStealer(
      fileList,
      chunkSize: workerChunkSize,
      initialOffsets: resumeOffsets.isEmpty ? null : resumeOffsets,
    );
    final ListQueue<Uint8List> sharedSmallSlabs = ListQueue<Uint8List>();
    final prefetcher = TinyFilePrefetcher(
      stealer: stealer,
      sharedSmallSlabs: sharedSmallSlabs,
    );
    activePrefetcher = prefetcher;
    prefetcher.prime();

    final String targetIp = (init['targetIp'] as String?) ?? '';
    final int primaryPort = (init['primaryPort'] as num?)?.toInt() ?? 0;
    final bool useTls = init['useTls'] == true;
    final String? observedPeerFp = init['observedPeerFp'] as String?;
    final int? fastDataPort = (init['fastDataPort'] as num?)?.toInt();
    final int? tlsDataPort = (init['tlsDataPort'] as num?)?.toInt();
    final String? readyDataToken = init['readyDataToken'] as String?;

    // All-or-nothing port election for outbound mode: Worker 0 probes once,
    // and Workers 1..N-1 dial exclusively the winning port (eliminating
    // split-brain between dedicated-isolate port and primary-main port).
    final bool hasDedicatedPort =
        (fastDataPort != null && fastDataPort > 0) ||
        (useTls && tlsDataPort != null && tlsDataPort > 0);
    final Completer<bool> portElection = Completer<bool>();
    portElection.future.catchError((_) => false);

    Future<Socket> acquireWorkerSocket(int workerIdx) async {
      if (mode == 'reverseBind') {
        if (reverseUnclaimedData.isNotEmpty) {
          final sock = reverseUnclaimedData.removeAt(0);
          tuneTransferDataSocket(sock);
          return sock;
        }
        final c = Completer<Socket>();
        reverseDataWaiters.addLast(c);
        final sock = await c.future.timeout(
          const Duration(seconds: 15),
          onTimeout: () {
            reverseDataWaiters.remove(c);
            throw TimeoutException(
              'Timed out waiting for reverse data worker',
            );
          },
        );
        tuneTransferDataSocket(sock);
        return sock;
      }

      late final Socket sock;
      if (!hasDedicatedPort || workerIdx == 0) {
        try {
          final elected = await dialWithAbortRace(
            () => connectFastDataWithElection(
              host: targetIp,
              primaryPort: primaryPort,
              useTls: useTls,
              timeout: const Duration(
                seconds: AppConstants.connectionTimeoutSeconds,
              ),
              expectedPeerFingerprint: observedPeerFp,
              fastDataPort: fastDataPort,
              tlsDataPort: tlsDataPort,
              isAborted: isAborted,
            ),
          );
          if (!portElection.isCompleted) {
            portElection.complete(elected.usedDedicatedPort);
          }
          sock = elected.socket;
        } catch (err, st) {
          if (!portElection.isCompleted) {
            portElection.completeError(err, st);
          }
          rethrow;
        }
      } else {
        final bool useDedicated = await portElection.future;
        final elected = await dialWithAbortRace(
          () => connectFastDataWithElection(
            host: targetIp,
            primaryPort: primaryPort,
            useTls: useTls,
            timeout: const Duration(
              seconds: AppConstants.connectionTimeoutSeconds,
            ),
            expectedPeerFingerprint: observedPeerFp,
            fastDataPort: useDedicated ? fastDataPort : null,
            tlsDataPort: useDedicated ? tlsDataPort : null,
            isAborted: isAborted,
            allowFallbackToPrimary: false,
          ),
        );
        sock = elected.socket;
      }

      try {
        sock.write(
          '${jsonEncode({
            'v': 2,
            'role': 'data',
            'sessionId': sessionId,
            'workerIndex': workerIdx,
            if (readyDataToken != null && readyDataToken.isNotEmpty) 'dataToken': readyDataToken,
          })}\n',
        );
        await flushWithTimeout(sock);
        return sock;
      } catch (_) {
        try {
          sock.destroy();
        } catch (_) {}
        rethrow;
      }
    }

    void abortWorkersImmediately(Object error) {
      if (!fallbackRequested) {
        aborted = true;
      }
      firstWorkerError ??= error;
      if (!portElection.isCompleted) {
        portElection.completeError(error);
      }
      tearDownSockets(error);
    }

    try {
      await Future.wait(
        List<Future<void>>.generate(acceptedStreams, (workerIdx) async {
          if (isAborted()) return;
          Socket? workerSocket;
          RandomAccessFile? cachedRaf;
          final workerPool = SenderFrameBufferPool(
            largeSlabBytes: daphqFrameHeaderSize + workerChunkSize,
            sharedSmallSlabs: sharedSmallSlabs,
          );
          try {
            workerSocket = await acquireWorkerSocket(workerIdx);
            if (isAborted()) {
              workerSocket.destroy();
              return;
            }
            workerSockets.add(workerSocket);
            int? cachedFileIdx;
            int? cachedRafCursor;
            int buffered = 0;
            int bufferedFrames = 0;
            Future<void>? pendingFlush;
            Object? flushError;

            Future<void> awaitPendingFlush() async {
              final inflight = pendingFlush;
              if (inflight == null) return;
              pendingFlush = null;
              try {
                await inflight;
              } finally {
                workerPool.releaseInflight();
              }
              if (flushError != null) {
                throw flushError!;
              }
            }

            while (!isAborted()) {
              final workItem = prefetcher.takeNext();
              if (workItem == null) break;

              late final ChunkTask task;
              late final Uint8List frameBuf;
              late final int frameLen;

              if (workItem.prefetchedFuture != null) {
                final prefetched = await workItem.prefetchedFuture!;
                task = prefetched.task;
                frameBuf = prefetched.buffer;
                frameLen = prefetched.frameLength;
                if (isAborted()) {
                  workerPool.discardLeased(frameBuf);
                  break;
                }
              } else {
                task = workItem.chunkTask!;
                if (cachedFileIdx != task.fileIndex) {
                  await cachedRaf?.close();
                  cachedRaf = await File(task.absPath).open(
                    mode: FileMode.read,
                  );
                  cachedFileIdx = task.fileIndex;
                  cachedRafCursor = 0;
                }

                frameLen = daphqFrameHeaderSize + task.length;
                frameBuf = workerPool.acquire(frameLen);
                try {
                  if (cachedRafCursor != task.offset) {
                    await cachedRaf!.setPosition(task.offset);
                  }
                  int totalRead = 0;
                  while (totalRead < task.length) {
                    final readCount = await cachedRaf!.readInto(
                      frameBuf,
                      daphqFrameHeaderSize + totalRead,
                      frameLen,
                    );
                    if (readCount <= 0) break;
                    totalRead += readCount;
                  }
                  if (totalRead != task.length) {
                    throw "File '${p.basename(task.absPath)}' changed on disk during transfer.";
                  }
                  cachedRafCursor = task.offset + totalRead;
                } catch (_) {
                  workerPool.discardLeased(frameBuf);
                  rethrow;
                }
                if (isAborted()) {
                  workerPool.discardLeased(frameBuf);
                  break;
                }
              }

              try {
                await awaitPendingFlush();
              } catch (_) {
                workerPool.discardLeased(frameBuf);
                rethrow;
              }
              if (isAborted()) {
                workerPool.discardLeased(frameBuf);
                break;
              }

              final String lastFileName = p.basename(task.absPath);
              writeV2FrameHeaderTo(
                frameBuf,
                fileIndex: task.fileIndex,
                fileOffset: task.offset,
                payloadLength: task.length,
              );
              final Uint8List frameView = frameBuf.length == frameLen
                  ? frameBuf
                  : Uint8List.sublistView(frameBuf, 0, frameLen);
              workerSocket.add(frameView);
              workerPool.markQueued(frameBuf);
              reportBytesSent(task.length, lastFileName);
              buffered += frameLen;
              bufferedFrames++;

              if (buffered >= AppConstants.socketFlushThresholdBytes ||
                  bufferedFrames >= AppConstants.socketFlushMaxFrames) {
                buffered = 0;
                bufferedFrames = 0;
                workerPool.rotateToInflight();
                pendingFlush = flushWithTimeout(workerSocket).catchError((
                  Object err,
                ) {
                  flushError ??= err;
                });
              }
            }

            await awaitPendingFlush();
            if (buffered > 0 && !isAborted()) {
              await flushWithTimeout(workerSocket);
              workerPool.releaseActive();
            }

            if (isAborted()) {
              throw firstWorkerError ??
                  (fallbackRequested ? 'FALLBACK_TO_MAIN' : abortReason);
            }

            workerSocket.add(buildV2EofFrame());
            await flushWithTimeout(workerSocket);
          } catch (e) {
            abortWorkersImmediately(e);
          } finally {
            workerPool.clear();
            await cachedRaf?.close();
            if (workerSocket != null) {
              workerSockets.remove(workerSocket);
              if (isAborted()) {
                workerSocket.destroy();
              } else {
                try {
                  await workerSocket.close().timeout(
                    const Duration(seconds: 2),
                  );
                } catch (_) {
                  workerSocket.destroy();
                }
              }
            }
          }
        }),
      );
    } finally {
      prefetcher.cancel();
      sharedSmallSlabs.clear();
    }

    flushProgress(force: true);

    if (fallbackRequested && !aborted) {
      replyPort.send(const <String, dynamic>{
        'type': IsolateTransferMsg.fallbackToMain,
      });
      return;
    }

    if (firstWorkerError != null) {
      replyPort.send(<String, dynamic>{
        'type': IsolateTransferMsg.error,
        ...encodeIsolateTransferError(firstWorkerError!),
      });
      return;
    }

    if (aborted) {
      replyPort.send(<String, dynamic>{
        'type': IsolateTransferMsg.aborted,
        'reason': abortReason,
      });
      return;
    }

    replyPort.send(const <String, dynamic>{'type': IsolateTransferMsg.done});
  } catch (e) {
    flushProgress(force: true);
    if ((fallbackRequested || e == 'FALLBACK_TO_MAIN') && !aborted) {
      replyPort.send(const <String, dynamic>{
        'type': IsolateTransferMsg.fallbackToMain,
      });
    } else if (aborted && firstWorkerError == null) {
      replyPort.send(<String, dynamic>{
        'type': IsolateTransferMsg.aborted,
        'reason': abortReason,
      });
    } else {
      replyPort.send(<String, dynamic>{
        'type': IsolateTransferMsg.error,
        ...encodeIsolateTransferError(firstWorkerError ?? e),
      });
    }
  } finally {
    tearDownSockets(abortReason);
    cmdPort.close();
  }
}
