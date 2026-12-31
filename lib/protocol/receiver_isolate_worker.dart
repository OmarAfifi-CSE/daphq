import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/app_constants.dart';
import 'buffered_socket_reader.dart';
import 'isolate_transfer_codec.dart';
import 'parallel_file_target.dart';
import 'parallel_receive_session.dart';
import 'receive_path_planner.dart';
import 'single_stream_receiver.dart';
import 'socket_error_mapper.dart';
import 'transfer_buffer_pool.dart';
import 'transfer_socket_transport.dart';

/// Supported worker-isolate topology modes for [ReceiverIsolateHandle].
enum ReceiverIsolateMode {
  /// Forward Direct P2P / Hotspot: binds plaintext `ServerSocket` on port 0.
  bindPlain,

  /// Forward Router LAN TLS 1.3: binds pinned `SecureServerSocket` on port 0.
  bindTls,

  /// Reverse-Connect: dials `acceptedStreams` workers outbound to sender.
  reverseDial,
}

/// Terminal outcome returned by [ReceiverIsolateHandle.awaitCompletion].
class ReceiverIsolateOutcome {
  final bool fallbackToMain;
  final int totalReceivedBytes;

  const ReceiverIsolateOutcome({
    this.fallbackToMain = false,
    this.totalReceivedBytes = 0,
  });
}

/// Main-isolate controller handle for a dedicated background receiver data-plane
/// [Isolate] that owns data-worker sockets, `BufferedSocketReader` framing,
/// `ReceiverPayloadBufferPool`, `ParallelReceiveSession`, disk writes,
/// `.daphq-resume` manifest retention, and 0-byte file materialization.
class ReceiverIsolateHandle {
  final Isolate _isolate;
  final ReceivePort _mainPort;
  final ReceivePort _errorPort;
  final ReceivePort _exitPort;
  final String sessionId;
  final String expectedPeerIp;
  final String? expectedDataToken;
  SendPort? _cmdPort;

  final Completer<ReceiverIsolateOutcome> _completion =
      Completer<ReceiverIsolateOutcome>();
  final void Function(int deltaBytes, String fileName) _onProgress;
  final void Function() _onFinalizing;
  final void Function(String partialPath) _onPartialAdded;
  final void Function(String partialPath) _onPartialRemoved;

  int? _dataPort;
  int? _tlsDataPort;
  bool _hasConnectedWorker = false;
  bool _closed = false;
  bool _aborted = false;
  bool _abortedForResume = false;
  bool _completedCleanly = false;
  int _progressTick = 0;
  final Set<String> _retainedPartialPaths = <String>{};

  int? get dataPort => _dataPort;
  int? get tlsDataPort => _tlsDataPort;
  bool get hasConnectedWorker => _hasConnectedWorker;
  bool get aborted => _aborted;
  bool get abortedForResume => _abortedForResume;
  bool get completedCleanly => _completedCleanly;
  int get progressTick => _progressTick;
  Set<String> get retainedPartialPaths =>
      Set<String>.unmodifiable(_retainedPartialPaths);

  ReceiverIsolateHandle._(
    this._isolate,
    this._mainPort,
    this._errorPort,
    this._exitPort,
    this.sessionId,
    this.expectedPeerIp,
    this.expectedDataToken,
    this._onProgress,
    this._onFinalizing,
    this._onPartialAdded,
    this._onPartialRemoved,
  ) {
    _completion.future.catchError((_) => const ReceiverIsolateOutcome());
  }

  /// Checks whether an incoming fallback worker arriving on primary port 62004
  /// belongs to this session while the isolate has not yet accepted any worker.
  bool matchesFallbackDataHeader({
    required String remoteIp,
    required String? sessionId,
    required String? dataToken,
  }) {
    if (_closed || _aborted || _completedCleanly || _hasConnectedWorker) {
      return false;
    }
    if (sessionId != this.sessionId) return false;
    if (expectedPeerIp.isNotEmpty && remoteIp != expectedPeerIp) return false;
    if (expectedDataToken != null &&
        expectedDataToken!.isNotEmpty &&
        dataToken != expectedDataToken) {
      return false;
    }
    return true;
  }

  static Future<ReceiverIsolateHandle> spawn({
    required ReceiverIsolateMode mode,
    required String sessionId,
    required String expectedControlPeerIp,
    required String? readyDataToken,
    required int acceptedStreams,
    required List<dynamic> rawFiles,
    required String saveDirectory,
    required Set<String> initialCreatedDirs,
    required int totalExpectedBytes,
    required int totalResumedBytes,
    required Map<int, int> resumeOffsets,
    required Set<int> alreadyFinalizedIndices,
    required int resumeMinFileBytes,
    required int resumeMinSavedBytes,
    required bool isDesktop,
    String? certificatePem,
    String? privateKeyPem,
    Map<String, dynamic>? reverseDialConfig,
    required void Function(int deltaBytes, String fileName) onProgress,
    required void Function() onFinalizing,
    required void Function(String partialPath) onPartialAdded,
    required void Function(String partialPath) onPartialRemoved,
  }) async {
    final List<Map<String, dynamic>> sanitizedFiles =
        List<Map<String, dynamic>>.generate(rawFiles.length, (i) {
          final entry = rawFiles[i] as Map;
          return <String, dynamic>{
            'path': entry['path'] as String,
            'size': entry['size'] as int,
            if (entry['fp'] is String) 'fp': entry['fp'] as String,
          };
        }, growable: false);

    // Pre-compute resumed partial paths before creating ports so any path
    // error cannot leak open ReceivePorts.
    final Set<String> preSeededPartials = <String>{};
    for (var i = 0; i < sanitizedFiles.length; i++) {
      if ((resumeOffsets[i] ?? 0) > 0 && !alreadyFinalizedIndices.contains(i)) {
        final savePath = ReceivePathPlanner.resolveContainmentCheckedPath(
          saveDirectory,
          sanitizedFiles[i]['path'] as String,
        );
        preSeededPartials.add('$savePath.daphq-partial');
      }
    }

    final mainPort = ReceivePort();
    final errorPort = ReceivePort();
    final exitPort = ReceivePort();
    final readyCompleter = Completer<void>();

    final Isolate isolate;
    try {
      isolate = await Isolate.spawn<Map<String, dynamic>>(
        _receiverIsolateMain,
        <String, dynamic>{
          'replyPort': mainPort.sendPort,
          'mode': mode.name,
          'sessionId': sessionId,
          'expectedPeerIp': expectedControlPeerIp,
          'readyDataToken': readyDataToken,
          'acceptedStreams': acceptedStreams,
          'rawFiles': sanitizedFiles,
          'saveDirectory': saveDirectory,
          'initialCreatedDirs': initialCreatedDirs.toList(growable: false),
          'totalExpectedBytes': totalExpectedBytes,
          'totalResumedBytes': totalResumedBytes,
          'resumeOffsets': resumeOffsets,
          'alreadyFinalizedIndices': alreadyFinalizedIndices.toList(
            growable: false,
          ),
          'resumeMinFileBytes': resumeMinFileBytes,
          'resumeMinSavedBytes': resumeMinSavedBytes,
          'isDesktop': isDesktop,
          'certificatePem': certificatePem,
          'privateKeyPem': privateKeyPem,
          'reverseDialConfig': reverseDialConfig,
        },
        onError: errorPort.sendPort,
        onExit: exitPort.sendPort,
        debugName: 'daphq_receiver_data_worker',
      );
    } catch (_) {
      mainPort.close();
      errorPort.close();
      exitPort.close();
      rethrow;
    }

    final handle = ReceiverIsolateHandle._(
      isolate,
      mainPort,
      errorPort,
      exitPort,
      sessionId,
      expectedControlPeerIp,
      readyDataToken,
      onProgress,
      onFinalizing,
      onPartialAdded,
      onPartialRemoved,
    );
    handle._retainedPartialPaths.addAll(preSeededPartials);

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

    void syncRetainedPaths(Map<String, dynamic> msg) {
      final rawPaths = msg['retainedPaths'];
      if (rawPaths is List) {
        handle._retainedPartialPaths
          ..clear()
          ..addAll(rawPaths.whereType<String>());
      } else if (!handle._abortedForResume) {
        handle._retainedPartialPaths.clear();
      }
    }

    mainPort.listen((dynamic raw) {
      if (raw is! Map) return;
      final msg = raw.cast<String, dynamic>();
      final String type = (msg['type'] as String?) ?? '';
      switch (type) {
        case IsolateTransferMsg.ready:
          handle._cmdPort = msg['cmdPort'] as SendPort?;
          handle._dataPort = (msg['dataPort'] as num?)?.toInt();
          handle._tlsDataPort = (msg['tlsDataPort'] as num?)?.toInt();
          if (!readyCompleter.isCompleted) {
            readyCompleter.complete();
          }
          break;
        case IsolateTransferMsg.workerConnected:
          handle._hasConnectedWorker = true;
          break;
        case IsolateTransferMsg.progress:
          handle._progressTick++;
          final int delta = (msg['deltaBytes'] as num?)?.toInt() ?? 0;
          final String fileName = (msg['fileName'] as String?) ?? '';
          handle._onProgress(delta, fileName);
          break;
        case IsolateTransferMsg.tick:
          handle._progressTick++;
          break;
        case IsolateTransferMsg.partialAdded:
          final String path = (msg['path'] as String?) ?? '';
          if (path.isNotEmpty) {
            handle._retainedPartialPaths.add(path);
            handle._onPartialAdded(path);
          }
          break;
        case IsolateTransferMsg.partialRetained:
          // Keep in `_retainedPartialPaths` so late explicit REJECTED/cancel
          // still deletes it, while removing from `_activePartialPaths` so
          // genuine drop `finally` does not wipe retained resume files.
          final String path = (msg['path'] as String?) ?? '';
          if (path.isNotEmpty) {
            handle._retainedPartialPaths.add(path);
            handle._onPartialRemoved(path);
          }
          break;
        case IsolateTransferMsg.partialRemoved:
          final String path = (msg['path'] as String?) ?? '';
          if (path.isNotEmpty) {
            handle._retainedPartialPaths.remove(path);
            handle._onPartialRemoved(path);
          }
          break;
        case IsolateTransferMsg.finalizing:
          handle._progressTick++;
          handle._onFinalizing();
          break;
        case IsolateTransferMsg.done:
          handle._completedCleanly = true;
          handle._retainedPartialPaths.clear();
          final int totalReceived =
              (msg['totalReceivedBytes'] as num?)?.toInt() ?? 0;
          if (!handle._completion.isCompleted) {
            handle._completion.complete(
              ReceiverIsolateOutcome(totalReceivedBytes: totalReceived),
            );
          }
          handle._cleanupPorts();
          break;
        case IsolateTransferMsg.fallbackToMain:
          handle._aborted = true;
          if (!handle._completion.isCompleted) {
            handle._completion.complete(
              const ReceiverIsolateOutcome(fallbackToMain: true),
            );
          }
          handle._cleanupPorts();
          break;
        case IsolateTransferMsg.aborted:
          handle._aborted = true;
          handle._abortedForResume = msg['retainedForResume'] == true;
          syncRetainedPaths(msg);
          final Object err = msg['errorKind'] != null
              ? decodeIsolateTransferError(msg)
              : (handle._abortedForResume
                    ? const SocketException(
                        'Connection interrupted during transfer',
                      )
                    : ((msg['reason'] as String?) ?? 'Transfer Cancelled'));
          finishError(err);
          break;
        case IsolateTransferMsg.error:
          handle._aborted = true;
          handle._abortedForResume = msg['retainedForResume'] == true;
          syncRetainedPaths(msg);
          finishError(decodeIsolateTransferError(msg));
          break;
      }
    });

    errorPort.listen((dynamic err) {
      handle._aborted = true;
      finishError('Receiver data isolate crashed: $err', killIsolate: true);
    });

    exitPort.listen((dynamic _) {
      if (!readyCompleter.isCompleted) {
        readyCompleter.completeError('Receiver data isolate exited before ready');
      }
      if (!handle._completion.isCompleted) {
        handle._aborted = true;
        handle._completion.completeError(
          handle._abortedForResume
              ? const SocketException('Connection interrupted during transfer')
              : 'Transfer Cancelled',
        );
      }
      handle._cleanupPorts();
    });

    try {
      await readyCompleter.future.timeout(const Duration(seconds: 5));
      return handle;
    } catch (_) {
      unawaited(handle.abort(retainForResume: false));
      rethrow;
    }
  }

  /// Signals the isolate to start awaiting workers (or dialing reverse workers)
  /// immediately after `READY` has been flushed on the control socket.
  void start() {
    if (_closed || _aborted) return;
    _cmdPort?.send(const <String, dynamic>{
      'cmd': IsolateTransferMsg.cmdStart,
    });
  }

  /// Requests non-destructive handoff of an unused isolate listener when
  /// workers fell back to primary port `62004`. Returns `true` ONLY if the
  /// isolate confirmed `fallbackToMain` with zero connected workers; returns
  /// `false` if the isolate had already accepted a worker or aborted.
  Future<bool> requestMainFallbackHandoff() async {
    if (_closed || _aborted || _completedCleanly || _hasConnectedWorker) {
      return false;
    }
    if (_cmdPort != null) {
      _cmdPort!.send(const <String, dynamic>{
        'cmd': IsolateTransferMsg.cmdFallbackToMain,
      });
    } else if (!_completion.isCompleted) {
      _aborted = true;
      _completion.complete(const ReceiverIsolateOutcome(fallbackToMain: true));
      _cleanupPorts();
      try {
        _isolate.kill(priority: Isolate.immediate);
      } catch (_) {}
      return true;
    }
    try {
      final outcome = await _completion.future.timeout(
        const Duration(seconds: 2),
      );
      return outcome.fallbackToMain;
    } catch (_) {
      return false;
    }
  }

  /// Aborts the receiver isolate, either deleting partials immediately
  /// (`retainForResume: false`) or flushing atomic `.daphq-resume` manifests
  /// (`retainForResume: true`) before awaiting shutdown.
  Future<void> abort({
    required bool retainForResume,
    String? reason,
    bool isUserCancel = true,
    Object? causeError,
  }) async {
    _aborted = true;
    if (!_closed && _cmdPort != null) {
      _cmdPort!.send(<String, dynamic>{
        'cmd': IsolateTransferMsg.cmdAbort,
        'retainForResume': retainForResume,
        'isUserCancel': isUserCancel,
        'reason': reason ?? 'Transfer Cancelled',
        if (causeError != null)
          'causeError': encodeIsolateTransferError(causeError),
      });
    } else if (!_completion.isCompleted) {
      _completion.completeError(
        causeError ?? (reason ?? 'Transfer Cancelled'),
      );
      _cleanupPorts();
      try {
        _isolate.kill(priority: Isolate.immediate);
      } catch (_) {}
      return;
    }

    try {
      await _completion.future.timeout(const Duration(seconds: 5));
    } catch (_) {
      if (!_completion.isCompleted) {
        _completion.completeError(
          causeError ??
              (retainForResume
                  ? const SocketException(
                      'Connection interrupted during transfer',
                    )
                  : (reason ?? 'Transfer Cancelled')),
        );
      }
      if (!_closed) {
        try {
          _isolate.kill(priority: Isolate.immediate);
        } catch (_) {}
        _cleanupPorts();
      }
    }
  }

  /// Waits for all data workers, `finalizeAndVerify`, and 0-byte creation to
  /// finish inside the background isolate.
  Future<ReceiverIsolateOutcome> awaitCompletion() => _completion.future;

  void _cleanupPorts() {
    if (_closed) return;
    _closed = true;
    _cmdPort = null;
    _mainPort.close();
    _errorPort.close();
    _exitPort.close();
  }
}

@pragma('vm:entry-point')
Future<void> _receiverIsolateMain(Map<String, dynamic> init) async {
  final SendPort replyPort = init['replyPort'] as SendPort;
  final ReceivePort cmdPort = ReceivePort();

  final String modeName = (init['mode'] as String?) ?? 'bindPlain';
  final String sessionId = (init['sessionId'] as String?) ?? '';
  final String expectedPeerIp = (init['expectedPeerIp'] as String?) ?? '';
  final String? readyDataToken = init['readyDataToken'] as String?;
  final int acceptedStreams = (init['acceptedStreams'] as num).toInt();
  final List<Map<String, dynamic>> rawFiles = (init['rawFiles'] as List)
      .cast<Map>()
      .map((e) => e.cast<String, dynamic>())
      .toList(growable: false);
  final String saveDirectory = init['saveDirectory'] as String;
  final Set<String> createdDirs = (init['initialCreatedDirs'] as List)
      .cast<String>()
      .toSet();
  final int totalExpectedBytes = (init['totalExpectedBytes'] as num).toInt();
  final int totalResumedBytes = (init['totalResumedBytes'] as num).toInt();
  final Map<int, int> resumeOffsets = (init['resumeOffsets'] as Map).map(
    (k, v) => MapEntry((k as num).toInt(), (v as num).toInt()),
  );
  final Set<int> alreadyFinalizedIndices =
      (init['alreadyFinalizedIndices'] as List)
          .map((e) => (e as num).toInt())
          .toSet();
  final int resumeMinFileBytes = (init['resumeMinFileBytes'] as num).toInt();
  final int resumeMinSavedBytes = (init['resumeMinSavedBytes'] as num).toInt();
  final bool isDesktop = init['isDesktop'] == true;
  final Map<String, dynamic>? reverseDialConfig =
      (init['reverseDialConfig'] as Map?)?.cast<String, dynamic>();

  bool abortedByCommand = false;
  bool userCancelled = false;
  bool fallbackRequested = false;
  bool retainRequested = false;
  bool notifiedWorkerConnected = false;
  String cancelReason = 'Transfer Cancelled';
  Object? controlCauseError;

  final Completer<void> startCompleter = Completer<void>();
  final Completer<void> abortSignal = Completer<void>();
  ServerSocket? plainServer;
  SecureServerSocket? tlsServer;
  StreamSubscription<Socket>? serverSub;
  ParallelReceiveSession? session;
  Timer? diskKeepaliveTimer;
  final Set<Socket> pendingSockets = <Socket>{};
  final Set<BufferedSocketReader> pendingReaders = <BufferedSocketReader>{};
  final Set<String> activePartialPaths = <String>{};
  final Set<String> retainedPartialPaths = <String>{};
  final Set<String> zeroBytePartialPaths = <String>{};
  final List<Future<void>> closeFutures = <Future<void>>[];
  int acceptedWorkers = 0;

  // Batched progress reporter (<= 10 msgs/sec) to keep UI thread completely idle.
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

  void recordProgress(int deltaBytes, String fileName) {
    if (abortedByCommand || fallbackRequested) return;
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

  Future<void> closeDedicatedServer({bool destroyPending = false}) async {
    try {
      await serverSub?.cancel();
    } catch (_) {}
    serverSub = null;
    try {
      await plainServer?.close();
    } catch (_) {}
    plainServer = null;
    try {
      await tlsServer?.close();
    } catch (_) {}
    tlsServer = null;
    if (destroyPending) {
      for (final s in pendingSockets.toList()) {
        try {
          s.destroy();
        } catch (_) {}
      }
      pendingSockets.clear();
      for (final r in pendingReaders.toList()) {
        unawaited(r.cancel());
      }
      pendingReaders.clear();
    }
  }

  void signalAbort() {
    if (!abortSignal.isCompleted) {
      abortSignal.complete();
    }
  }

  cmdPort.listen((dynamic raw) {
    if (raw is! Map) return;
    final String cmd = (raw['cmd'] as String?) ?? '';
    switch (cmd) {
      case IsolateTransferMsg.cmdStart:
        if (!startCompleter.isCompleted) {
          startCompleter.complete();
        }
        break;
      case IsolateTransferMsg.cmdFallbackToMain:
        // Never kill an active isolate session that already accepted a worker
        // or already received an explicit abort/cancel command.
        if (notifiedWorkerConnected || abortedByCommand) return;
        fallbackRequested = true;
        signalAbort();
        if (!startCompleter.isCompleted) {
          startCompleter.complete();
        }
        unawaited(closeDedicatedServer(destroyPending: true));
        final s = session;
        if (s != null && !s.aborted && !s.completedCleanly) {
          unawaited(s.disposeForHandoff());
        }
        break;
      case IsolateTransferMsg.cmdAbort:
        abortedByCommand = true;
        final bool isUser = raw['isUserCancel'] != false;
        if (isUser) {
          userCancelled = true;
        }
        retainRequested = !userCancelled && (raw['retainForResume'] == true);
        cancelReason = (raw['reason'] as String?) ?? 'Transfer Cancelled';
        if (raw['causeError'] is Map) {
          controlCauseError ??= decodeIsolateTransferError(
            (raw['causeError'] as Map).cast<String, dynamic>(),
          );
        }
        signalAbort();
        if (!startCompleter.isCompleted) {
          startCompleter.complete();
        }
        unawaited(closeDedicatedServer(destroyPending: true));
        final s = session;
        if (s != null && !s.completedCleanly) {
          unawaited(s.abort(retainForResume: retainRequested));
        }
        break;
    }
  });

  Future<ElectedDataSocket> dialWithAbortRace(
    Future<ElectedDataSocket> Function() dialFn,
  ) async {
    final result = Completer<ElectedDataSocket>();
    unawaited(
      abortSignal.future.then((_) {
        if (!result.isCompleted) {
          result.completeError(
            fallbackRequested ? 'FALLBACK_TO_MAIN' : cancelReason,
          );
        }
      }),
    );
    unawaited(
      dialFn().then(
        (elected) {
          if (result.isCompleted || abortedByCommand || fallbackRequested) {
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
    // Bind dedicated plain/TLS server BEFORE creating file targets so any bind
    // failure can never touch pre-existing resumed partial files on disk.
    int? boundPlainPort;
    int? boundTlsPort;
    Stream<Socket>? acceptStream;
    if (modeName == ReceiverIsolateMode.bindTls.name) {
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
      tlsServer = srv;
      acceptStream = srv;
      boundTlsPort = srv.port;
    } else if (modeName == ReceiverIsolateMode.bindPlain.name) {
      final srv = await ServerSocket.bind(
        InternetAddress.anyIPv4,
        0,
        shared: true,
      );
      plainServer = srv;
      acceptStream = srv;
      boundPlainPort = srv.port;
    }

    final Map<String, Future<void>> dirCreateFutures = <String, Future<void>>{};
    Future<void> ensureParentDir(String dirPath) async {
      if (createdDirs.contains(dirPath)) return;
      final inFlight = dirCreateFutures[dirPath];
      if (inFlight != null) {
        await inFlight;
        return;
      }
      final future = Directory(dirPath).create(recursive: true).then((_) {
        createdDirs.add(dirPath);
      });
      dirCreateFutures[dirPath] = future;
      try {
        await future;
      } finally {
        if (identical(dirCreateFutures[dirPath], future)) {
          dirCreateFutures.remove(dirPath);
        }
      }
    }

    int nonEmptyFileCount = 0;
    for (final fileMeta in rawFiles) {
      if ((fileMeta['size'] as int) > 0) {
        nonEmptyFileCount++;
      }
    }
    final watermarks = TransferTuningProfile.resolveReceiverWatermarks(
      totalExpectedBytes: totalExpectedBytes,
      nonEmptyFileCount: nonEmptyFileCount,
      isDesktop: isDesktop,
    );
    final bufferPool = ReceiverPayloadBufferPool(
      maxPooledBytes: watermarks.maxPendingWriteBytes,
    );

    late final ParallelReceiveSession activeSession;
    final List<ParallelFileTarget> targets = <ParallelFileTarget>[];
    for (var i = 0; i < rawFiles.length; i++) {
      final fileMeta = rawFiles[i];
      final savePath = ReceivePathPlanner.resolveContainmentCheckedPath(
        saveDirectory,
        fileMeta['path'] as String,
      );
      targets.add(
        ParallelFileTarget(
          partialPath: '$savePath.daphq-partial',
          targetPath: savePath,
          targetSize: fileMeta['size'] as int,
          fingerprint: fileMeta['fp'] as String?,
          initialVerifiedOffset: resumeOffsets[i] ?? 0,
          alreadyFinalizedOnDisk: alreadyFinalizedIndices.contains(i),
          resumeMinFileBytes: resumeMinFileBytes,
          resumeMinSavedBytes: resumeMinSavedBytes,
          onPartialCreated: (path) {
            activePartialPaths.add(path);
            replyPort.send(<String, dynamic>{
              'type': IsolateTransferMsg.partialAdded,
              'path': path,
            });
          },
          onPartialRetained: (path) {
            activePartialPaths.remove(path);
            retainedPartialPaths.add(path);
            replyPort.send(<String, dynamic>{
              'type': IsolateTransferMsg.partialRetained,
              'path': path,
            });
          },
          onPartialFinalized: (path) {
            activePartialPaths.remove(path);
            // If this partial was just retained for resume, `partialRetained`
            // already updated main isolate without wiping `_retainedPartialPaths`.
            if (retainedPartialPaths.contains(path)) return;
            replyPort.send(<String, dynamic>{
              'type': IsolateTransferMsg.partialRemoved,
              'path': path,
            });
          },
          ensureParentDir: ensureParentDir,
          onBytesWritten: (bytes) => activeSession.releaseWriteBudget(bytes),
          onDiskActivity: () => activeSession.recordDiskActivity(),
          onPayloadConsumed: bufferPool.release,
          onPumpStarted: () => activeSession.onPumpStarted(),
          onPumpFinished: () => activeSession.onPumpFinished(),
          shouldFallbackOutOfOrder: () =>
              activeSession.shouldFallbackOutOfOrder,
          onWriteError: (err) => activeSession.notifyWriteError(err),
        ),
      );
    }

    activeSession = ParallelReceiveSession(
      sessionId: sessionId,
      expectedPeerIp: expectedPeerIp,
      expectedDataToken: readyDataToken,
      expectedStreams: acceptedStreams,
      fileTargets: targets,
      totalExpectedBytes: totalExpectedBytes,
      watermarks: watermarks,
      bufferPool: bufferPool,
      chunkTimeout: const Duration(
        seconds: AppConstants.payloadChunkTimeoutSeconds,
      ),
      isCancelled: () => abortedByCommand || fallbackRequested,
      initialReceivedBytes: totalResumedBytes,
      onProgress: recordProgress,
    );
    session = activeSession;

    // Forward internal disk-write / finalize progress ticks every 2.5s so the
    // main isolate's 5s keepalive timer (`{"s":"k"}`) never starves during
    // write-budget backpressure or slow Android FUSE / SD card / AV finalize.
    bool isFinalizingOnDisk = false;
    int lastForwardedDiskTick = activeSession.progressTick;
    diskKeepaliveTimer = Timer.periodic(
      const Duration(milliseconds: 2500),
      (_) {
        if (abortedByCommand || fallbackRequested) return;
        final cur = activeSession.progressTick;
        if (cur != lastForwardedDiskTick || isFinalizingOnDisk) {
          lastForwardedDiskTick = cur;
          replyPort.send(const <String, dynamic>{
            'type': IsolateTransferMsg.tick,
          });
        }
      },
    );

    void notifyWorkerConnectedOnce() {
      if (notifiedWorkerConnected) return;
      notifiedWorkerConnected = true;
      replyPort.send(const <String, dynamic>{
        'type': IsolateTransferMsg.workerConnected,
      });
    }

    if (acceptStream != null) {
      serverSub = acceptStream.listen(
        (Socket dataClient) {
          suppressUnhandledSocketDone(dataClient);
          final String? remoteIp = trySocketRemoteIp(dataClient);
          if (abortedByCommand ||
              fallbackRequested ||
              activeSession.completedCleanly ||
              remoteIp == null ||
              (acceptedWorkers + pendingSockets.length >= acceptedStreams) ||
              (expectedPeerIp.isNotEmpty && remoteIp != expectedPeerIp)) {
            dataClient.destroy();
            return;
          }
          pendingSockets.add(dataClient);
          unawaited(() async {
            final dataReader = BufferedSocketReader(
              dataClient,
              highWaterMarkBytes: watermarks.readerHighWaterMarkBytes,
              lowWaterMarkBytes: watermarks.readerLowWaterMarkBytes,
            );
            pendingReaders.add(dataReader);
            try {
              final headerResult = await dataReader.readJsonHeader(
                maxHeaderBytes: 64 * 1024,
                timeout: const Duration(
                  seconds: AppConstants.transferTimeoutSeconds,
                ),
              );
              pendingReaders.remove(dataReader);
              pendingSockets.remove(dataClient);
              if (headerResult == null) {
                await dataReader.cancel();
                dataClient.destroy();
                return;
              }
              final Map<String, dynamic> hdr = headerResult.header;
              final bool tokenOk =
                  readyDataToken == null ||
                  readyDataToken.isEmpty ||
                  hdr['dataToken'] == readyDataToken;
              if (hdr['role'] != 'data' ||
                  hdr['sessionId'] != sessionId ||
                  !tokenOk ||
                  activeSession.aborted ||
                  activeSession.completedCleanly ||
                  fallbackRequested ||
                  acceptedWorkers >= acceptedStreams) {
                try {
                  dataClient.write(
                    '${jsonEncode({'status': 'REJECTED', 'reason': 'INVALID_SESSION'})}\n',
                  );
                  await dataClient.flush().timeout(
                    const Duration(milliseconds: 250),
                    onTimeout: () {},
                  );
                } catch (_) {}
                await dataReader.cancel();
                dataClient.destroy();
                return;
              }
              acceptedWorkers++;
              notifyWorkerConnectedOnce();
              if (acceptedWorkers >= acceptedStreams) {
                unawaited(closeDedicatedServer());
              }
              await activeSession.runWorkerConnection(
                socket: dataClient,
                reader: dataReader,
              );
            } catch (_) {
              pendingReaders.remove(dataReader);
              pendingSockets.remove(dataClient);
              await dataReader.cancel();
              dataClient.destroy();
            }
          }());
        },
        onError: (_) {},
        cancelOnError: false,
      );
    }

    replyPort.send(<String, dynamic>{
      'type': IsolateTransferMsg.ready,
      'cmdPort': cmdPort.sendPort,
      'dataPort': boundPlainPort,
      'tlsDataPort': boundTlsPort,
    });

    await startCompleter.future;

    if (fallbackRequested && !abortedByCommand) {
      await closeDedicatedServer(destroyPending: true);
      await activeSession.disposeForHandoff();
      replyPort.send(const <String, dynamic>{
        'type': IsolateTransferMsg.fallbackToMain,
      });
      return;
    }

    if (abortedByCommand) {
      await closeDedicatedServer(destroyPending: true);
      await activeSession.abort(retainForResume: retainRequested);
      if (userCancelled && !retainRequested) {
        await activeSession.abort(retainForResume: false);
      }
      flushProgress(force: true);
      replyPort.send(<String, dynamic>{
        'type': IsolateTransferMsg.aborted,
        'retainedForResume': activeSession.abortedForResume,
        if (activeSession.abortedForResume)
          'retainedPaths': retainedPartialPaths.toList(growable: false),
        'reason': cancelReason,
        if (controlCauseError != null)
          ...encodeIsolateTransferError(controlCauseError!),
      });
      return;
    }

    // Reverse-Connect outbound data worker dialing inside the background isolate
    // with all-or-nothing Worker-0 port election (eliminates split-brain).
    if (modeName == ReceiverIsolateMode.reverseDial.name &&
        reverseDialConfig != null) {
      final String targetIp = reverseDialConfig['ip'] as String;
      final int primaryPort = (reverseDialConfig['primaryPort'] as num).toInt();
      final bool useTls = reverseDialConfig['useTls'] == true;
      final String? expectedFp =
          reverseDialConfig['expectedFingerprint'] as String?;
      final String? reverseToken =
          reverseDialConfig['reverseToken'] as String?;
      final int? fastDataPort = (reverseDialConfig['fastDataPort'] as num?)
          ?.toInt();
      final int? tlsDataPort = (reverseDialConfig['tlsDataPort'] as num?)
          ?.toInt();
      final String? metaDataToken =
          reverseDialConfig['metaDataToken'] as String?;
      final bool hasDedicatedPort =
          (fastDataPort != null && fastDataPort > 0) ||
          (useTls && tlsDataPort != null && tlsDataPort > 0);
      final Completer<bool> portElection = Completer<bool>();
      portElection.future.catchError((_) => false);

      for (var w = 0; w < acceptedStreams; w++) {
        final workerIdx = w;
        unawaited(() async {
          Socket? workerSocket;
          try {
            if (!hasDedicatedPort || workerIdx == 0) {
              try {
                final elected = await dialWithAbortRace(
                  () => connectFastDataWithElection(
                    host: targetIp,
                    primaryPort: primaryPort,
                    useTls: useTls,
                    timeout: const Duration(seconds: 15),
                    expectedPeerFingerprint: expectedFp,
                    fastDataPort: fastDataPort,
                    tlsDataPort: tlsDataPort,
                    isAborted: () =>
                        activeSession.aborted ||
                        abortedByCommand ||
                        fallbackRequested,
                  ),
                );
                if (!portElection.isCompleted) {
                  portElection.complete(elected.usedDedicatedPort);
                }
                workerSocket = elected.socket;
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
                  timeout: const Duration(seconds: 15),
                  expectedPeerFingerprint: expectedFp,
                  fastDataPort: useDedicated ? fastDataPort : null,
                  tlsDataPort: useDedicated ? tlsDataPort : null,
                  isAborted: () =>
                      activeSession.aborted ||
                      abortedByCommand ||
                      fallbackRequested,
                  allowFallbackToPrimary: false,
                ),
              );
              workerSocket = elected.socket;
            }

            pendingSockets.add(workerSocket);
            workerSocket.write(
              '${jsonEncode({
                'v': 2,
                'role': 'data',
                'sessionId': sessionId,
                'workerIndex': workerIdx,
                if (reverseToken != null && reverseToken.isNotEmpty) 'reverseToken': reverseToken,
                if (metaDataToken != null && metaDataToken.isNotEmpty) 'dataToken': metaDataToken,
              })}\n',
            );
            await workerSocket.flush().timeout(const Duration(seconds: 5));
            pendingSockets.remove(workerSocket);
            notifyWorkerConnectedOnce();
            final sock = workerSocket;
            workerSocket = null;
            await activeSession.runWorkerConnection(
              socket: sock,
              reader: BufferedSocketReader(
                sock,
                highWaterMarkBytes: watermarks.readerHighWaterMarkBytes,
                lowWaterMarkBytes: watermarks.readerLowWaterMarkBytes,
              ),
            );
          } catch (e) {
            if (workerSocket != null) {
              pendingSockets.remove(workerSocket);
              try {
                workerSocket.destroy();
              } catch (_) {}
            }
            if (!activeSession.aborted && !activeSession.completedCleanly) {
              signalAbort();
              if (userCancelled || fallbackRequested) {
                await activeSession.abort(retainForResume: false);
              } else {
                activeSession.notifyWriteError(e);
              }
            }
          }
        }());
      }
    }

    await activeSession.awaitWorkers(
      idleConnectTimeout: Duration(
        seconds: modeName == ReceiverIsolateMode.reverseDial.name ? 15 : 10,
      ),
    );
    await closeDedicatedServer(destroyPending: true);

    if (fallbackRequested && !abortedByCommand) {
      await activeSession.disposeForHandoff();
      replyPort.send(const <String, dynamic>{
        'type': IsolateTransferMsg.fallbackToMain,
      });
      return;
    }

    if (!userCancelled && activeSession.firstWorkerError is SocketException) {
      throw activeSession.firstWorkerError!;
    }
    if (!userCancelled && controlCauseError is SocketException) {
      throw controlCauseError!;
    }
    if (!userCancelled && activeSession.abortedForResume) {
      throw const SocketException('Connection interrupted during transfer');
    }
    if (abortedByCommand || activeSession.aborted) {
      await activeSession.abort(retainForResume: retainRequested);
      if (userCancelled && !retainRequested) {
        await activeSession.abort(retainForResume: false);
      }
      flushProgress(force: true);
      replyPort.send(<String, dynamic>{
        'type': IsolateTransferMsg.aborted,
        'retainedForResume': activeSession.abortedForResume,
        if (activeSession.abortedForResume)
          'retainedPaths': retainedPartialPaths.toList(growable: false),
        'reason': cancelReason,
        if (controlCauseError != null)
          ...encodeIsolateTransferError(controlCauseError!),
      });
      return;
    }

    flushProgress(force: true);
    isFinalizingOnDisk = true;
    replyPort.send(const <String, dynamic>{
      'type': IsolateTransferMsg.finalizing,
    });

    await activeSession.finalizeAndVerify();

    if (abortedByCommand || activeSession.aborted) {
      await activeSession.abort(retainForResume: retainRequested);
      if (userCancelled && !retainRequested) {
        await activeSession.abort(retainForResume: false);
      }
      flushProgress(force: true);
      replyPort.send(<String, dynamic>{
        'type': IsolateTransferMsg.aborted,
        'retainedForResume': activeSession.abortedForResume,
        if (activeSession.abortedForResume)
          'retainedPaths': retainedPartialPaths.toList(growable: false),
        'reason': cancelReason,
        if (controlCauseError != null)
          ...encodeIsolateTransferError(controlCauseError!),
      });
      return;
    }

    // Materialize 0-byte files inside the background isolate after all payload
    // streams verify cleanly, keeping thousands of empty files off UI thread.
    for (final entry in rawFiles) {
      if (abortedByCommand || fallbackRequested) {
        throw controlCauseError ?? cancelReason;
      }
      if ((entry['size'] as int) == 0) {
        final zeroPath = ReceivePathPlanner.resolveContainmentCheckedPath(
          saveDirectory,
          entry['path'] as String,
        );
        final parentPath = p.dirname(zeroPath);
        if (!createdDirs.contains(parentPath)) {
          await Directory(parentPath).create(recursive: true);
          createdDirs.add(parentPath);
        }
        final partialPath = '$zeroPath.daphq-partial';
        zeroBytePartialPaths.add(partialPath);
        closeFutures.add(
          SingleStreamReceiver.finalizeBufferedFile(
            partialPath: partialPath,
            targetPath: zeroPath,
            bytes: Uint8List(0),
            isCancelled: () => abortedByCommand || fallbackRequested,
            activePartialPaths: zeroBytePartialPaths,
          ),
        );
        if (closeFutures.length >= 64) {
          await Future.wait(closeFutures);
          closeFutures.clear();
          replyPort.send(const <String, dynamic>{
            'type': IsolateTransferMsg.tick,
          });
        }
      }
    }
    if (closeFutures.isNotEmpty) {
      await Future.wait(closeFutures);
      closeFutures.clear();
    }

    replyPort.send(<String, dynamic>{
      'type': IsolateTransferMsg.done,
      'totalReceivedBytes': activeSession.receivedBytes,
    });
  } catch (e) {
    await closeDedicatedServer(destroyPending: true);
    if (closeFutures.isNotEmpty) {
      await Future.wait(closeFutures.map((f) => f.catchError((_) {})));
      closeFutures.clear();
    }
    for (final zp in zeroBytePartialPaths.toList()) {
      await SingleStreamReceiver.safeDeleteFileAsync(zp);
    }
    zeroBytePartialPaths.clear();

    if (fallbackRequested && !abortedByCommand) {
      if (session != null && !session.completedCleanly) {
        await session.disposeForHandoff();
      }
      replyPort.send(const <String, dynamic>{
        'type': IsolateTransferMsg.fallbackToMain,
      });
      return;
    }

    Object effectiveErr;
    if (!userCancelled && session?.firstWorkerError is SocketException) {
      effectiveErr = session!.firstWorkerError!;
    } else if (!userCancelled && controlCauseError != null) {
      effectiveErr = controlCauseError!;
    } else if (!userCancelled &&
        abortedByCommand &&
        retainRequested &&
        e is! SocketException &&
        e is! TimeoutException) {
      // Preserve resume retention when control disconnect interrupts finalize.
      effectiveErr = const SocketException(
        'Connection interrupted during transfer',
      );
    } else {
      effectiveErr = e;
    }

    final bool isNetworkDrop =
        effectiveErr is SocketException || effectiveErr is TimeoutException;
    final bool retain = userCancelled
        ? false
        : (abortedByCommand ? retainRequested : isNetworkDrop);

    if (session != null && !session.completedCleanly) {
      await session.abort(retainForResume: retain);
      // Re-check in case explicit user cancel arrived during manifest write.
      if (userCancelled && !retainRequested) {
        await session.abort(retainForResume: false);
        retainedPartialPaths.clear();
      }
    }
    if (!retain || (userCancelled && !retainRequested)) {
      for (final partial in activePartialPaths.toList()) {
        await SingleStreamReceiver.safeDeleteFileAsync(partial);
      }
      activePartialPaths.clear();
    }

    flushProgress(force: true);
    replyPort.send(<String, dynamic>{
      'type': IsolateTransferMsg.error,
      'retainedForResume': session?.abortedForResume ?? false,
      if (session?.abortedForResume ?? false)
        'retainedPaths': retainedPartialPaths.toList(growable: false),
      ...encodeIsolateTransferError(effectiveErr),
    });
  } finally {
    signalAbort();
    diskKeepaliveTimer?.cancel();
    await closeDedicatedServer(destroyPending: true);
    cmdPort.close();
  }
}
