import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/app_constants.dart';
import '../fabric/smart_link_evaluator.dart';
import '../models/transfer_model.dart';
import '../security/device_identity_service.dart';
import 'tiny_file_prefetcher.dart';
import 'transfer_buffer_pool.dart';
import 'transfer_resume_store.dart';
import 'v2_protocol_framing.dart';

/// Typed exception thrown by [SenderController.sendData] carrying the
/// user-facing message and machine-readable terminal [TransferPhase].
class TransferSendException implements Exception {
  final String message;
  final TransferPhase phase;

  const TransferSendException(this.message, this.phase);

  @override
  String toString() => message;
}

/// Handles the sender side of the file transfer protocol.
///
/// Supports both v1 raw TCP streaming and v2 TLS-pinned adaptive Multi-Stream
/// (`1–4` parallel streams) + Reverse-Connect (for Windows Defender zero-prompt P2P).
class SenderController {
  Socket? _activeSocket;
  Set<Socket> _activeWorkerSockets = <Socket>{};
  Set<void Function()> _activeAbortListeners = <void Function()>{};
  ServerSocket? _reversePlainServer;
  SecureServerSocket? _reverseSecureServer;
  ServerSocket? _reverseFastDataServer;
  Completer<({Socket socket, BufferedSocketReader reader, bool peerSupportsDataAuth})?>?
      _reverseControlCompleter;
  Completer<Map<String, dynamic>>? _activeReadyCompleter;
  Completer<void>? _activeDoneCompleter;
  ListQueue<Completer<Socket>> _reverseDataWaiters =
      ListQueue<Completer<Socket>>();
  List<Socket> _reverseUnclaimedData = <Socket>[];
  bool _isCancelled = false;
  int _activeTransferSeq = 0;
  String? _cancelReason;
  bool _wasRejectedByReceiver = false;
  bool _canSendJsonCancelOnControl = false;
  Socket? _closingCancelSocket;
  Future<void> _pendingCancelFuture = Future<void>.value();
  String? _currentTargetDeviceName;

  /// Sends files or folders to the receiver at [targetIp] (or awaits reverse outbound
  /// connections from the receiver when [listenForReverseReceiver] is true).
  Future<void> sendData({
    required List<String> paths,
    required String targetIp,
    required String targetDeviceName,
    required String senderDeviceName,
    required Function(TransferModel) onUpdate,
    int port = AppConstants.transferPort,
    bool useTls = false,
    String? expectedPeerFingerprint,
    String? Function()? expectedPeerFingerprintProvider,
    DeviceIdentity? localIdentity,
    int parallelStreams = 1,
    bool adaptiveStreamScaling = false,
    int resumeMinFileBytes = daphqResumeMinFileBytes,
    bool listenForReverseReceiver = false,
    String? reverseAuthToken,
    Duration reverseConnectTimeout = const Duration(seconds: 30),
    void Function(int boundPort)? onReverseListening,
    int? Function()? directFrequencyProvider,
    Future<int?> Function()? resolveDirectFrequency,
    bool Function()? isPrivateDirectLinkProvider,
    void Function(int frequencyMhz)? onPeerReportedFrequency,
    Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
    Duration flushTimeout = const Duration(seconds: 60),
  }) async {
    // Supersede any lingering prior transfer waiters so an immediately retried
    // send wakes up an unwinding prior session cleanly without leaking timers.
    final int myTransferSeq = ++_activeTransferSeq;
    _fireActiveAbortListeners();
    if (_activeReadyCompleter != null && !_activeReadyCompleter!.isCompleted) {
      _activeReadyCompleter!.completeError('Transfer Cancelled');
    }
    _activeReadyCompleter = null;
    if (_activeDoneCompleter != null && !_activeDoneCompleter!.isCompleted) {
      _activeDoneCompleter!.completeError('Transfer Cancelled');
    }
    _activeDoneCompleter = null;
    if (_reverseControlCompleter != null &&
        !_reverseControlCompleter!.isCompleted) {
      _reverseControlCompleter!.completeError('Transfer Cancelled');
    }
    _reverseControlCompleter = null;
    for (final waiter in _reverseDataWaiters.toList()) {
      if (!waiter.isCompleted) {
        waiter.completeError('Transfer Cancelled');
      }
    }
    _reverseDataWaiters.clear();
    _isCancelled = false;
    _cancelReason = null;
    _wasRejectedByReceiver = false;
    _canSendJsonCancelOnControl = false;
    _currentTargetDeviceName = targetDeviceName;

    Socket? controlSocket;
    BufferedSocketReader? controlReader;
    final List<BufferedSocketReader> auxiliaryReaders = <BufferedSocketReader>[];
    StreamSubscription<Socket>? reverseAcceptSub;
    StreamSubscription<Socket>? reverseFastAcceptSub;
    ServerSocket? localReversePlainServer;
    SecureServerSocket? localReverseSecureServer;
    ServerSocket? localReverseFastDataServer;
    final Set<Socket> localWorkerSockets = <Socket>{};
    final Set<void Function()> localAbortListeners = <void Function()>{};
    final Set<void Function()> localKeepaliveListeners = <void Function()>{};
    final ListQueue<Completer<Socket>> localReverseDataWaiters =
        ListQueue<Completer<Socket>>();
    final List<Socket> localReverseUnclaimedData = <Socket>[];
    Completer<({Socket socket, BufferedSocketReader reader, bool peerSupportsDataAuth})?>?
        localReverseControlCompleter;
    Completer<Map<String, dynamic>>? localReadyCompleter;
    Completer<void>? localDoneCompleter;
    final Stopwatch stopwatch = Stopwatch();
    int sentBytes = 0;
    int resumedBytes = 0;
    double totalSizeBytes = 0;
    String? originalName;
    bool sentMetadataHeader = false;
    Object? controlAbortError;
    bool isTransferAborted() =>
        _isCancelled ||
        myTransferSeq != _activeTransferSeq ||
        controlAbortError != null;
    Object activeAbortError() =>
        controlAbortError ?? _cancelReason ?? 'Transfer Cancelled';
    void emitUpdate(TransferModel model) {
      if (myTransferSeq == _activeTransferSeq) {
        onUpdate(model);
      }
    }

    try {
      emitUpdate(
        TransferModel(
          status: "Analyzing Files...",
          analyzeCount: 0,
          phase: TransferPhase.analyzing,
        ),
      );

      // 1. Prepare file list & empty subfolder list from multiple paths
      final List<Map<String, dynamic>> fileList = [];
      final Set<String> allRelativeDirs = <String>{};
      final Set<String> nonEmptyDirs = <String>{};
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
        if (isTransferAborted()) return;
        final results = await Future.wait(
          batch.map((f) async {
            try {
              final size = await f.length();
              final relPath = p
                  .relative(f.path, from: fromPath)
                  .replaceAll(r'\', '/');
              return <String, dynamic>{
                "absPath": f.path,
                "path": relPath,
                "size": size,
              };
            } catch (_) {
              return null;
            }
          }),
        );
        for (final r in results) {
          if (r != null) {
            fileList.add(r);
            markAncestorsNonEmpty(r["path"] as String);
            totalSizeBytes += r["size"] as int;
          }
        }
      }

      for (final String path in paths) {
        if (isTransferAborted()) break;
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

          await for (final entity
              in dir
                  .list(recursive: true, followLinks: false)
                  .handleError((_) {})) {
            if (isTransferAborted()) break;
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
                emitUpdate(
                  TransferModel(
                    status: "Analyzing...",
                    analyzeCount: discoveredCount,
                    phase: TransferPhase.analyzing,
                  ),
                );
              }

              if (batch.length >= batchSize) {
                await flushBatch(batch, fromPath);
                batch.clear();
              }
            }
          }
          if (!isTransferAborted()) {
            await flushBatch(batch, fromPath);
          }
        } else {
          final file = File(path);
          final size = await file.length();
          final fileName = p.basename(file.path);
          fileList.add({"absPath": file.path, "path": fileName, "size": size});
          totalSizeBytes += size;
        }
      }

      if (isTransferAborted()) throw "Transfer Cancelled";

      deduplicateRelativePaths(fileList);

      // Keep only leaf empty directories so recursive creation restores the full
      // folder tree cleanly without redundant metadata entries.
      final candidateEmptyDirs = allRelativeDirs
          .where((d) => !nonEmptyDirs.contains(d))
          .toList()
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
        throw "No files found in selection.";
      }

      String resolveName(String path) {
        final base = p.basename(path);
        if (base.isEmpty || base == r'\' || base == '/') {
          return path.replaceAll(RegExp(r'[\\/]+$'), '');
        }
        return base;
      }

      originalName = paths.length == 1
          ? resolveName(paths[0])
          : "${resolveName(paths[0])} and ${paths.length - 1} more";

      int nonEmptyFileCount = 0;
      final List<Map<String, dynamic>> resumeCandidates =
          <Map<String, dynamic>>[];
      for (final entry in fileList) {
        final int sz = entry["size"] as int;
        if (sz > 0) {
          nonEmptyFileCount++;
          if (resumeMinFileBytes > 0 && sz >= resumeMinFileBytes) {
            resumeCandidates.add(entry);
          }
        }
      }

      // Compute fast head/mid/tail SHA-256 fingerprints only for large files
      // eligible for Phase 4B resume (bounded batches of 16, <1 ms per file).
      if (resumeCandidates.isNotEmpty) {
        const int fpBatch = 16;
        for (int i = 0; i < resumeCandidates.length; i += fpBatch) {
          if (isTransferAborted()) throw "Transfer Cancelled";
          final end = (i + fpBatch < resumeCandidates.length)
              ? i + fpBatch
              : resumeCandidates.length;
          final slice = resumeCandidates.sublist(i, end);
          await Future.wait(
            slice.map((entry) async {
              final fp = await TransferResumeStore.computeFastFileFingerprint(
                entry["absPath"] as String,
                entry["size"] as int,
              );
              if (fp != null) {
                entry["fp"] = fp;
              }
            }),
          );
        }
      }

      if (isTransferAborted()) throw "Transfer Cancelled";

      final int requestedStreams = TransferTuningProfile.resolveSenderStreams(
        requestedStreams: parallelStreams,
        totalSizeBytes: totalSizeBytes.toInt(),
        nonEmptyFileCount: nonEmptyFileCount,
        adaptiveStreamScaling: adaptiveStreamScaling,
      );
      final bool isV2Requested = useTls ||
          requestedStreams > 1 ||
          localIdentity != null ||
          listenForReverseReceiver;
      final String sessionId = generateTransferSessionId();

      final String? initialExpectedFp =
          (expectedPeerFingerprint != null &&
                  expectedPeerFingerprint.trim().isNotEmpty)
              ? expectedPeerFingerprint.trim().toLowerCase()
              : null;

      final Map<String, dynamic> metadata = {
        if (isV2Requested) "v": 2,
        if (isV2Requested) "sessionId": sessionId,
        if (isV2Requested) "streams": requestedStreams,
        if (isV2Requested) "dataAuth": true,
        if (localIdentity != null) "senderPeerId": localIdentity.peerId,
        if (localIdentity != null) "senderFp": localIdentity.certFingerprint,
        "fileName": originalName,
        "fileSize": totalSizeBytes,
        "senderDeviceName": senderDeviceName,
        "isFolder":
            paths.length > 1 || FileSystemEntity.isDirectorySync(paths[0]),
        "files": fileList
            .map(
              (e) => <String, dynamic>{
                "path": e["path"],
                "size": e["size"],
                if (e["fp"] != null) "fp": e["fp"],
              },
            )
            .toList(),
        if (emptyDirs.isNotEmpty) "emptyDirs": emptyDirs,
      };

      final String preflightHeader = "${jsonEncode(metadata)}\n";

      if (preflightHeader.length > 32 * 1024 * 1024) {
        throw "Too many files selected (${fileList.length} files). "
            "The transfer metadata is too large. "
            "Please select a subfolder instead of the entire drive root.";
      }

      emitUpdate(
        TransferModel(
          status: listenForReverseReceiver
              ? "Waiting for direct reverse link..."
              : "Connecting...",
          fileName: originalName,
          phase: TransferPhase.waitingAuth,
        ),
      );

      final Completer<({Socket socket, BufferedSocketReader reader, bool peerSupportsDataAuth})?>
          reverseControlCompleter =
          Completer<({Socket socket, BufferedSocketReader reader, bool peerSupportsDataAuth})?>();
      reverseControlCompleter.future.catchError((_) => null);
      localReverseControlCompleter = reverseControlCompleter;
      _reverseControlCompleter = reverseControlCompleter;
      _reverseDataWaiters = localReverseDataWaiters;
      _reverseUnclaimedData = localReverseUnclaimedData;
      _activeWorkerSockets = localWorkerSockets;
      _activeAbortListeners = localAbortListeners;

      void fireLocalAbortListeners() {
        for (final cb in localAbortListeners.toList()) {
          cb();
        }
        localAbortListeners.clear();
      localKeepaliveListeners.clear();
      }

      Future<void> flushWithTimeout(
        Socket socket, {
        required bool Function() isAborted,
      }) async {
        if (isAborted()) {
          throw activeAbortError();
        }
        final done = Completer<void>();
        bool timedOut = false;

        void onAbort() {
          if (!done.isCompleted) {
            done.complete();
          }
        }

        localAbortListeners.add(onAbort);
        late Timer timer;
        void armTimer() {
          timer = Timer(flushTimeout, () {
            timedOut = true;
            if (!done.isCompleted) {
              done.complete();
            }
          });
        }

        void onKeepalive() {
          if (done.isCompleted || timedOut) return;
          timer.cancel();
          armTimer();
        }

        armTimer();
        localKeepaliveListeners.add(onKeepalive);

        socket.flush().then<void>(
          (_) {
            if (!done.isCompleted) {
              done.complete();
            }
          },
          onError: (Object err, StackTrace st) {
            if (!done.isCompleted) {
              done.completeError(err, st);
            }
          },
        );

        try {
          await done.future;
        } finally {
          timer.cancel();
          localAbortListeners.remove(onAbort);
          localKeepaliveListeners.remove(onKeepalive);
        }

        if (isAborted()) {
          throw activeAbortError();
        }
        if (timedOut) {
          try {
            socket.destroy();
          } catch (_) {}
          throw TimeoutException('Connection lost while sending data.');
        }
      }

      String? observedPeerFp = initialExpectedFp;
      String? expectedReversePeerIp;
      String? reverseDataToken;

      if (listenForReverseReceiver) {
        final tlsContext = useTls ? localIdentity?.createServerContext() : null;
        final bound = await bindTransferServer(
          port: port,
          retryDelay: const Duration(milliseconds: 250),
          maxAttempts: 4,
          isCancelled: isTransferAborted,
          onAttempt: (_, _) {},
          tlsContext: tlsContext,
        );
        localReversePlainServer = bound.plain;
        localReverseSecureServer = bound.secure;
        if (myTransferSeq == _activeTransferSeq) {
          _reversePlainServer = localReversePlainServer;
          _reverseSecureServer = localReverseSecureServer;
        }
        if (isTransferAborted() ||
            (localReverseSecureServer == null &&
                localReversePlainServer == null)) {
          throw activeAbortError();
        }
        final int boundPort =
            localReverseSecureServer?.port ??
            localReversePlainServer?.port ??
            port;
        final Stream<Socket> acceptStream =
            localReverseSecureServer ?? localReversePlainServer!;

        reverseAcceptSub = acceptStream.listen(
          (incoming) {
            incoming.setOption(SocketOption.tcpNoDelay, true);
            _dispatchReverseIncomingSocket(
              incoming: incoming,
              expectedSessionId: sessionId,
              expectedReverseToken: reverseAuthToken,
              expectedPeerIpProvider: () => expectedReversePeerIp,
              expectedDataTokenProvider: () => reverseDataToken,
              onControlConnected: (sock, reader, peerSupportsDataAuth) {
                if (!reverseControlCompleter.isCompleted &&
                    !isTransferAborted()) {
                  expectedReversePeerIp = sock.remoteAddress.address;
                  reverseControlCompleter.complete(
                    (
                      socket: sock,
                      reader: reader,
                      peerSupportsDataAuth: peerSupportsDataAuth,
                    ),
                  );
                } else {
                  unawaited(reader.cancel());
                  sock.destroy();
                }
              },
              onDataWorkerConnected: (workerIdx, sock, reader) {
                if (isTransferAborted()) {
                  unawaited(reader.cancel());
                  sock.destroy();
                  return;
                }
                auxiliaryReaders.add(reader);
                _deliverReverseDataSocket(
                  sock,
                  waiters: localReverseDataWaiters,
                  unclaimed: localReverseUnclaimedData,
                );
              },
            );
          },
          onError: (_) {},
          cancelOnError: false,
        );

        onReverseListening?.call(boundPort);
        final ctrl = await reverseControlCompleter.future.timeout(
          reverseConnectTimeout,
        );
        if (ctrl == null) {
          throw "Transfer Cancelled";
        }
        controlSocket = ctrl.socket;
        controlReader = ctrl.reader;
        final String controlPeerIp = controlSocket.remoteAddress.address;
        expectedReversePeerIp = controlPeerIp;

        final bool allowPlainReverseFastData =
            !useTls ||
            SmartLinkEvaluator.isPrivateDirectLinkIp(controlPeerIp) ||
            (isPrivateDirectLinkProvider?.call() ?? false);
        if (isV2Requested &&
            requestedStreams > 1 &&
            allowPlainReverseFastData) {
          if (useTls && ctrl.peerSupportsDataAuth) {
            reverseDataToken = generateTransferSessionId();
            metadata["dataToken"] = reverseDataToken;
          }
          try {
            final fastSrv = await ServerSocket.bind(
              InternetAddress.anyIPv4,
              0,
              shared: true,
            );
            localReverseFastDataServer = fastSrv;
            if (myTransferSeq == _activeTransferSeq) {
              _reverseFastDataServer = fastSrv;
            }
            reverseFastAcceptSub = fastSrv.listen(
              (Socket incoming) {
                if (isTransferAborted() ||
                    incoming.remoteAddress.address != controlPeerIp) {
                  incoming.destroy();
                  return;
                }
                _dispatchReverseIncomingSocket(
                  incoming: incoming,
                  expectedSessionId: sessionId,
                  expectedReverseToken: reverseAuthToken,
                  expectedPeerIpProvider: () => controlPeerIp,
                  expectedDataTokenProvider: () => reverseDataToken,
                  onControlConnected: (sock, rdr, _) {
                    unawaited(rdr.cancel());
                    sock.destroy();
                  },
                  onDataWorkerConnected: (workerIdx, sock, rdr) {
                    if (isTransferAborted()) {
                      unawaited(rdr.cancel());
                      sock.destroy();
                      return;
                    }
                    auxiliaryReaders.add(rdr);
                    _deliverReverseDataSocket(
                      sock,
                      waiters: localReverseDataWaiters,
                      unclaimed: localReverseUnclaimedData,
                    );
                  },
                );
              },
              onError: (_) {},
              cancelOnError: false,
            );
            metadata["dataPort"] = fastSrv.port;
          } catch (_) {}
        }
      } else {
        final bool isDirectLink = directFrequencyProvider != null;
        final int maxConnectAttempts = isDirectLink ? 5 : 1;
        final DateTime connectDeadline = DateTime.now().add(
          const Duration(seconds: AppConstants.connectionTimeoutSeconds),
        );
        Socket? connected;
        Object? lastConnectError;
        StackTrace? lastConnectSt;

        for (int attempt = 1; attempt <= maxConnectAttempts; attempt++) {
          if (isTransferAborted()) throw "Transfer Cancelled";
          final Duration remaining = connectDeadline.difference(DateTime.now());
          if (remaining <= Duration.zero) break;
          final Duration attemptTimeout = isDirectLink
              ? (remaining < const Duration(seconds: 6)
                    ? remaining
                    : const Duration(seconds: 6))
              : remaining;
          try {
            connected = await connectTransferSocket(
              host: targetIp,
              port: port,
              useTls: useTls,
              timeout: attemptTimeout,
              expectedPeerFingerprint: initialExpectedFp,
              onVerifyPeerFingerprint: useTls
                  ? (actualFp) async {
                      observedPeerFp = actualFp.trim().toLowerCase();
                      if (onVerifyPeerFingerprint != null) {
                        return onVerifyPeerFingerprint(actualFp);
                      }
                      return true;
                    }
                  : onVerifyPeerFingerprint,
            );
            break;
          } on SocketException catch (e, st) {
            lastConnectError = e;
            lastConnectSt = st;
            if (attempt >= maxConnectAttempts || isTransferAborted()) rethrow;
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
        }
        if (connected == null) {
          if (lastConnectError != null && lastConnectSt != null) {
            Error.throwWithStackTrace(lastConnectError, lastConnectSt);
          }
          throw TimeoutException('Direct connection timed out');
        }
        controlSocket = connected;
        controlReader = BufferedSocketReader(controlSocket);
      }

      if (isTransferAborted()) throw "Transfer Cancelled";
      if (myTransferSeq == _activeTransferSeq) {
        _activeSocket = controlSocket;
      }

      if (useTls && !listenForReverseReceiver) {
        final peerCert = controlSocket is SecureSocket
            ? controlSocket.peerCertificate
            : null;
        if (peerCert != null) {
          observedPeerFp =
              DeviceIdentityService.fingerprintFromCertificate(peerCert);
        }
        if (observedPeerFp == null || observedPeerFp!.isEmpty) {
          throw const HandshakeException('Missing receiver TLS certificate');
        }
      }

      if (localIdentity != null && isV2Requested) {
        final String serverFpForProof = listenForReverseReceiver
            ? (useTls ? localIdentity.certFingerprint : 'plain')
            : (useTls ? observedPeerFp! : 'plain');
        final String proofMessage = DeviceIdentityService.buildAuthProofMessage(
          sessionId: sessionId,
          senderPeerId: localIdentity.peerId,
          senderFingerprint: localIdentity.certFingerprint,
          serverFingerprint: serverFpForProof,
        );
        metadata["senderCertPem"] = localIdentity.certificatePem;
        metadata["senderProof"] = DeviceIdentityService.signAuthProof(
          privateKeyPem: localIdentity.privateKeyPem,
          message: proofMessage,
        );
      }

      int? senderFreqMhz = directFrequencyProvider?.call();
      if ((senderFreqMhz == null || senderFreqMhz <= 0) &&
          resolveDirectFrequency != null) {
        try {
          senderFreqMhz = await resolveDirectFrequency();
        } catch (_) {}
      }
      if (isTransferAborted()) throw "Transfer Cancelled";
      if (senderFreqMhz != null && senderFreqMhz > 0) {
        metadata["freqMhz"] = senderFreqMhz;
      }

      final String header = "${jsonEncode(metadata)}\n";
      if (header.length > 32 * 1024 * 1024) {
        throw "Too many files selected (${fileList.length} files). "
            "The transfer metadata is too large. "
            "Please select a subfolder instead of the entire drive root.";
      }

      try {
        controlSocket.write(header);
        await flushWithTimeout(controlSocket, isAborted: isTransferAborted);
        sentMetadataHeader = true;
      } on SocketException {
        throw "Connection lost before sending data. Please check network/Hotspot.";
      }

      final Completer<Map<String, dynamic>> readyCompleter = Completer();
      final Completer<void> doneCompleter = Completer();
      readyCompleter.future.catchError((_) => <String, dynamic>{});
      doneCompleter.future.catchError((_) {});
      localReadyCompleter = readyCompleter;
      localDoneCompleter = doneCompleter;
      if (myTransferSeq == _activeTransferSeq) {
        _activeReadyCompleter = readyCompleter;
        _activeDoneCompleter = doneCompleter;
      }

      unawaited(
        controlReader.drainLines(
          onLine: (line) {
            try {
              final Map<String, dynamic> response =
                  jsonDecode(line) as Map<String, dynamic>;
              if (response["status"] == "REJECTED") {
                final reason = response["reason"];
                final String targetLabel =
                    _currentTargetDeviceName ?? 'Receiver';
                final String errorMsg = reason == "OUT_OF_SPACE"
                    ? "Transfer rejected by $targetLabel: Insufficient storage space."
                    : reason == "HEADER_TOO_LARGE"
                    ? "Too many files — the transfer metadata is too large. Please select a subfolder instead."
                    : reason == "CANCELLED"
                    ? "Transfer cancelled by $targetLabel."
                    : reason == "BUSY"
                    ? "$targetLabel is busy with another transfer."
                    : "Transfer rejected by $targetLabel.";
                if (!readyCompleter.isCompleted) {
                  readyCompleter.completeError(errorMsg);
                }
                if (!doneCompleter.isCompleted) {
                  doneCompleter.completeError(errorMsg);
                }
                if (myTransferSeq != _activeTransferSeq) {
                  try {
                    controlSocket?.destroy();
                  } catch (_) {}
                  return;
                }
                _isCancelled = true;
                _wasRejectedByReceiver = true;
                _cancelReason = errorMsg;
                _abortInflightTransport(
                  errorMsg,
                  transferSeq: myTransferSeq,
                  controlSocket: controlSocket,
                );
              } else if (response["s"] == "r") {
                if (!readyCompleter.isCompleted) {
                  readyCompleter.complete(response);
                }
              } else if (response["s"] == "d") {
                if (!doneCompleter.isCompleted) {
                  doneCompleter.complete();
                }
              } else if (response["s"] == "k") {
                for (final cb in localKeepaliveListeners.toList()) {
                  cb();
                }
              }
            } catch (_) {}
          },
          onError: (err) => _handleControlChannelDisconnect(
            transferSeq: myTransferSeq,
            readyCompleter: readyCompleter,
            doneCompleter: doneCompleter,
            controlSocket: controlSocket,
            disconnectError: err,
            onControlAbort: (abortErr) {
              controlAbortError ??= abortErr;
            },
          ),
          onDone: () => _handleControlChannelDisconnect(
            transferSeq: myTransferSeq,
            readyCompleter: readyCompleter,
            doneCompleter: doneCompleter,
            controlSocket: controlSocket,
            onControlAbort: (abortErr) {
              controlAbortError ??= abortErr;
            },
          ),
        ),
      );

      emitUpdate(
        TransferModel(
          status: "Waiting for ${_currentTargetDeviceName ?? 'Receiver'} to accept...",
          fileName: originalName,
          totalSize: totalSizeBytes / 1024 / 1024,
          phase: TransferPhase.waitingAuth,
        ),
      );

      late final Map<String, dynamic> readyResponse;
      try {
        readyResponse = await readyCompleter.future.timeout(
          const Duration(minutes: AppConstants.authTimeoutMinutes),
          onTimeout: () => throw "Timeout",
        );
      } catch (e) {
        if (e == "Timeout") {
          throw "Receiver disconnected or timeout before answering.";
        }
        rethrow;
      }

      final int negotiatedVersion = (readyResponse["v"] as num?)?.toInt() ?? 1;
      final int acceptedStreams =
          ((readyResponse["streams"] as num?)?.toInt() ?? 1).clamp(1, 4);
      final int? readyDataPort = (readyResponse["dataPort"] as num?)?.toInt();
      final String? readyDataToken =
          (readyResponse["dataToken"] as String?)?.trim();
      final int? readyFreqMhz = (readyResponse["freqMhz"] as num?)?.toInt();
      if (readyFreqMhz != null && readyFreqMhz > 0) {
        onPeerReportedFrequency?.call(readyFreqMhz);
      }

      if (useTls && negotiatedVersion >= 2) {
        final String? readyReceiverFp =
            (readyResponse["receiverFp"] as String?)?.trim().toLowerCase();
        final String? dynamicExpectedFp =
            expectedPeerFingerprintProvider?.call()?.trim().toLowerCase();
        final String? effectiveExpectedFp =
            (dynamicExpectedFp != null && dynamicExpectedFp.isNotEmpty)
                ? dynamicExpectedFp
                : observedPeerFp;

        if (!listenForReverseReceiver) {
          if (readyReceiverFp != null &&
              readyReceiverFp.isNotEmpty &&
              effectiveExpectedFp != null &&
              readyReceiverFp != effectiveExpectedFp) {
            throw const HandshakeException(
              'Receiver READY identity does not match TLS certificate',
            );
          }
        } else {
          if (readyReceiverFp == null || readyReceiverFp.length != 64) {
            throw const HandshakeException(
              'Missing receiver certificate fingerprint in reverse READY',
            );
          }
          if (effectiveExpectedFp != null &&
              effectiveExpectedFp.isNotEmpty &&
              readyReceiverFp != effectiveExpectedFp) {
            throw const HandshakeException(
              'Reverse receiver certificate fingerprint mismatch',
            );
          }
          final String? readyPeerId =
              (readyResponse["receiverPeerId"] as String?)?.trim().toLowerCase();
          final String? readyCertPem =
              readyResponse["receiverCertPem"] as String?;
          final String? readyProof = readyResponse["receiverProof"] as String?;
          if (localIdentity != null) {
            if (readyPeerId == null ||
                readyPeerId.isEmpty ||
                readyCertPem == null ||
                readyProof == null ||
                readyProof.isEmpty) {
              throw const HandshakeException(
                'Missing reverse receiver ECDSA identity proof',
              );
            }
            final bool proofOk = DeviceIdentityService.verifySignedPeerProof(
              sessionOrRequestId: sessionId,
              senderPeerId: readyPeerId,
              senderFp: readyReceiverFp,
              senderCertPem: readyCertPem,
              senderProof: readyProof,
              serverFpForProof: localIdentity.certFingerprint,
            );
            if (!proofOk) {
              throw const HandshakeException(
                'Reverse receiver ECDSA identity proof invalid',
              );
            }
          }
          observedPeerFp = readyReceiverFp;
          if (onVerifyPeerFingerprint != null) {
            final allowed = await onVerifyPeerFingerprint(readyReceiverFp);
            if (isTransferAborted()) {
              throw activeAbortError();
            }
            if (!allowed) {
              throw const HandshakeException(
                'Reverse receiver TLS certificate rejected by trust policy',
              );
            }
          }
        }
      }

      final Map<int, int> resumeOffsets = <int, int>{};
      final rawResumeOffsets = readyResponse["resumeOffsets"];
      if (negotiatedVersion >= 2 &&
          acceptedStreams > 1 &&
          rawResumeOffsets is Map) {
        for (final entry in rawResumeOffsets.entries) {
          final int? fileIdx = int.tryParse(entry.key.toString());
          final int? offset = (entry.value as num?)?.toInt();
          if (fileIdx == null ||
              offset == null ||
              fileIdx < 0 ||
              fileIdx >= fileList.length) {
            continue;
          }
          final int fileSize = fileList[fileIdx]["size"] as int;
          if (offset > 0 && offset <= fileSize) {
            resumeOffsets[fileIdx] = offset;
          }
        }
      }
      resumedBytes = resumeOffsets.values.fold<int>(0, (sum, v) => sum + v);
      sentBytes = resumedBytes;

      if (isTransferAborted()) {
        throw activeAbortError();
      }
      // Control socket is strictly JSON-only ONLY after READY negotiates v2
      // multi-stream (streams > 1); never inject JSON cancel frames on a
      // single-stream / v1 raw payload socket.
      if (myTransferSeq == _activeTransferSeq &&
          negotiatedVersion >= 2 &&
          acceptedStreams > 1) {
        _canSendJsonCancelOnControl = true;
      }
      stopwatch.start();
      emitUpdate(
        TransferModel(
          status: "Sending files...",
          fileName: originalName,
          transferred: sentBytes / 1024 / 1024,
          totalSize: totalSizeBytes / 1024 / 1024,
          progress: totalSizeBytes > 0 ? sentBytes / totalSizeBytes : 0.0,
          phase: TransferPhase.sending,
        ),
      );

      final speedTracker = TransferSpeedTracker();

      void reportBytesSent(int deltaBytes, String activeFileName) {
        sentBytes += deltaBytes;
        speedTracker.recordBytes(deltaBytes, activeFileName, (speed, fileName) {
          emitUpdate(
            TransferModel(
              speed: speed,
              transferred: sentBytes / 1024 / 1024,
              fileName: fileName,
              status: "Sending files...",
              totalSize: totalSizeBytes / 1024 / 1024,
              progress: totalSizeBytes > 0 ? sentBytes / totalSizeBytes : 0.0,
              phase: TransferPhase.sending,
            ),
          );
        });
      }

      if (negotiatedVersion >= 2 && acceptedStreams > 1) {
        final bool isDesktop =
            Platform.isWindows || Platform.isLinux || Platform.isMacOS;
        final int workerChunkSize = TransferTuningProfile.resolveSenderChunkSize(
          totalSizeBytes: totalSizeBytes.toInt(),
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
        prefetcher.prime();

        bool sessionAborted = false;
        Object? firstWorkerError;
        bool isWorkerAborted() => isTransferAborted() || sessionAborted;

        Future<Socket> acquireWorkerSocket(int workerIdx) async {
          if (listenForReverseReceiver) {
            if (localReverseUnclaimedData.isNotEmpty) {
              final sock = localReverseUnclaimedData.removeAt(0);
              tuneTransferDataSocket(sock);
              return sock;
            }
            final c = Completer<Socket>();
            localReverseDataWaiters.addLast(c);
            final sock = await c.future.timeout(
              const Duration(seconds: 15),
              onTimeout: () {
                localReverseDataWaiters.remove(c);
                throw TimeoutException(
                  'Timed out waiting for reverse data worker',
                );
              },
            );
            tuneTransferDataSocket(sock);
            return sock;
          }

          final bool allowFastDataPort =
              !useTls ||
              (isPrivateDirectLinkProvider?.call() ?? false) ||
              SmartLinkEvaluator.isPrivateDirectLinkIp(targetIp);
          final bool useFastDataPort =
              allowFastDataPort && readyDataPort != null && readyDataPort > 0;
          final Socket sock = await connectFastDataWithTlsFallback(
            host: targetIp,
            primaryPort: port,
            useTls: useTls,
            timeout: const Duration(
              seconds: AppConstants.connectionTimeoutSeconds,
            ),
            expectedPeerFingerprint: observedPeerFp,
            fastDataPort: useFastDataPort ? readyDataPort : null,
            isAborted: isWorkerAborted,
          );
          try {
            sock.write(
              '${jsonEncode({
                "v": 2,
                "role": "data",
                "sessionId": sessionId,
                "workerIndex": workerIdx,
                if (readyDataToken != null && readyDataToken.isNotEmpty)
                  "dataToken": readyDataToken,
              })}\n',
            );
            await flushWithTimeout(sock, isAborted: isWorkerAborted);
            return sock;
          } catch (_) {
            try {
              sock.destroy();
            } catch (_) {}
            rethrow;
          }
        }

        void abortWorkersImmediately(Object error) {
          sessionAborted = true;
          prefetcher.cancel();
          final Object effectiveError =
              (!_isCancelled &&
                      controlAbortError != null &&
                      error.toString() == 'Transfer Cancelled')
                  ? controlAbortError!
                  : error;
          firstWorkerError ??= effectiveError;
          fireLocalAbortListeners();
          for (final waiter in localReverseDataWaiters.toList()) {
            if (!waiter.isCompleted) {
              waiter.completeError(error);
            }
          }
          localReverseDataWaiters.clear();
          for (final ws in localWorkerSockets.toList()) {
            try {
              ws.destroy();
            } catch (_) {}
          }
        }

        try {
          await Future.wait(
            List<Future<void>>.generate(acceptedStreams, (workerIdx) async {
              if (isWorkerAborted()) return;
              Socket? workerSocket;
              RandomAccessFile? cachedRaf;
              final workerPool = SenderFrameBufferPool(
                largeSlabBytes: daphqFrameHeaderSize + workerChunkSize,
                sharedSmallSlabs: sharedSmallSlabs,
              );
              try {
                workerSocket = await acquireWorkerSocket(workerIdx);
                if (isWorkerAborted()) {
                  workerSocket.destroy();
                  return;
                }
                localWorkerSockets.add(workerSocket);
                int? cachedFileIdx;
                int? cachedRafCursor;
                int buffered = 0;
                int bufferedFrames = 0;
                String lastFileName = '';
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

                while (!isWorkerAborted()) {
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
                    if (isWorkerAborted()) {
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

                    // Read payload into a reusable slab disjoint from both
                    // activeBank and inflightBank while any prior socket flush
                    // drains over TLS/TCP.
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
                    if (isWorkerAborted()) {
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
                  if (isWorkerAborted()) {
                    workerPool.discardLeased(frameBuf);
                    break;
                  }

                  lastFileName = p.basename(task.absPath);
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
                    pendingFlush = flushWithTimeout(
                      workerSocket,
                      isAborted: isWorkerAborted,
                    ).catchError((Object err) {
                      flushError ??= err;
                    });
                  }
                }

                await awaitPendingFlush();
                if (buffered > 0 && !isWorkerAborted()) {
                  await flushWithTimeout(
                    workerSocket,
                    isAborted: isWorkerAborted,
                  );
                  workerPool.releaseActive();
                }

                if (isWorkerAborted()) {
                  throw firstWorkerError ?? activeAbortError();
                }

                workerSocket.add(buildV2EofFrame());
                await flushWithTimeout(
                  workerSocket,
                  isAborted: isWorkerAborted,
                );
              } catch (e) {
                abortWorkersImmediately(e);
              } finally {
                workerPool.clear();
                await cachedRaf?.close();
                if (workerSocket != null) {
                  localWorkerSockets.remove(workerSocket);
                  if (isWorkerAborted()) {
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
        if (firstWorkerError != null) {
          // If a data worker saw a peer reset / Winsock abort (10053) just
          // milliseconds before TLS control delivered REJECTED (CANCELLED),
          // wait briefly for the control channel so a real peer cancellation
          // isn't misreported as a Wi-Fi failure (while non-reset network
          // errors like ENETUNREACH 101 skip the grace wait).
          final bool workerLooksLikePeerAbort =
              firstWorkerError is SocketException &&
              (isSocketPeerReset(firstWorkerError as SocketException) ||
                  (firstWorkerError as SocketException).osError?.errorCode ==
                      10053);
          if (!_isCancelled &&
              !_wasRejectedByReceiver &&
              workerLooksLikePeerAbort &&
              !doneCompleter.isCompleted) {
            try {
              await doneCompleter.future.timeout(
                const Duration(milliseconds: 150),
              );
            } catch (_) {}
          }
          throw firstWorkerError!;
        }
        if (isTransferAborted()) {
          throw activeAbortError();
        }
      } else {
        // Legacy v1 single-socket raw payload pump
        int bytesBuffered = 0;
        int filesBuffered = 0;
        for (final f in fileList) {
          if (isTransferAborted()) throw activeAbortError();
          final File fileToRead = File(f["absPath"] as String);
          final int fileSize = f["size"] as int;
          if (fileSize == 0) {
            reportBytesSent(0, p.basename(f["path"] as String));
            continue;
          }
          int bytesSentForFile = 0;

          if (fileSize <= 64 * 1024) {
            try {
              final bytes = await fileToRead.readAsBytes();
              if (isTransferAborted()) throw activeAbortError();
              if (bytes.length != fileSize) {
                throw "File '${p.basename(f["absPath"] as String)}' changed on disk during transfer.";
              }
              controlSocket.add(bytes);
              bytesSentForFile = bytes.length;
              bytesBuffered += bytes.length;
              filesBuffered++;

              if (bytesBuffered >= AppConstants.socketFlushThresholdBytes ||
                  filesBuffered >= AppConstants.socketFlushMaxFrames) {
                await flushWithTimeout(
                  controlSocket,
                  isAborted: isTransferAborted,
                );
                bytesBuffered = 0;
                filesBuffered = 0;
              }
              reportBytesSent(bytes.length, p.basename(f["path"] as String));
            } catch (e) {
              if (isTransferAborted()) throw activeAbortError();
              if (e is SocketException) {
                if (isSocketPeerReset(e)) {
                  throw "Receiver disconnected during transfer.";
                }
                rethrow;
              }
              if (e.toString().contains("reset by peer")) {
                throw "Receiver disconnected during transfer.";
              }
              rethrow;
            }
          } else {
            final reader = fileToRead.openRead();
            await for (final chunk in reader) {
              if (isTransferAborted()) throw activeAbortError();
              bytesSentForFile += chunk.length;
              if (bytesSentForFile > fileSize) {
                throw "File '${p.basename(f["absPath"] as String)}' grew on disk during transfer.";
              }
              try {
                controlSocket.add(chunk);
                bytesBuffered += chunk.length;
                if (bytesBuffered >= AppConstants.socketFlushThresholdBytes) {
                  await flushWithTimeout(
                    controlSocket,
                    isAborted: isTransferAborted,
                  );
                  bytesBuffered = 0;
                  filesBuffered = 0;
                }
              } catch (e) {
                if (isTransferAborted()) throw activeAbortError();
                if (e is SocketException) {
                  if (isSocketPeerReset(e)) {
                    throw "Receiver disconnected during transfer.";
                  }
                  rethrow;
                }
                if (e.toString().contains("reset by peer")) {
                  throw "Receiver disconnected during transfer.";
                }
                rethrow;
              }

              if (isTransferAborted()) throw activeAbortError();
              reportBytesSent(chunk.length, p.basename(f["path"] as String));
            }
            if (bytesSentForFile != fileSize) {
              throw "File '${p.basename(f["absPath"] as String)}' changed on disk during transfer.";
            }
          }
        }
        await flushWithTimeout(
          controlSocket,
          isAborted: isTransferAborted,
        );
      }

      if (isTransferAborted()) {
        throw activeAbortError();
      }
      stopwatch.stop();
      final double finalMB = totalSizeBytes / 1024 / 1024;
      final double newlySentMB =
          ((sentBytes - resumedBytes).clamp(0, sentBytes)) / 1024 / 1024;
      final double elapsedSec = stopwatch.elapsedMilliseconds / 1000.0;
      final double avg = elapsedSec > 0.001 ? (newlySentMB / elapsedSec) : 0.0;

      emitUpdate(
        TransferModel(
          status: "Finishing up...",
          fileName: originalName,
          speed: 0,
          transferred: finalMB,
          totalSize: finalMB,
          avgSpeed: avg.toStringAsFixed(2),
          progress: 1.0,
          phase: TransferPhase.finalizing,
        ),
      );

      await () async {
        if (doneCompleter.isCompleted) {
          return doneCompleter.future;
        }
        final waitDone = Completer<void>();
        late Timer doneTimer;
        void armDoneTimer() {
          doneTimer = Timer(const Duration(seconds: 60), () {
            if (!waitDone.isCompleted) {
              waitDone.completeError(
                "Timeout waiting for Receiver to finalize disk write.",
              );
            }
          });
        }

        void onKeepalive() {
          if (waitDone.isCompleted) return;
          doneTimer.cancel();
          armDoneTimer();
        }

        armDoneTimer();
        localKeepaliveListeners.add(onKeepalive);
        doneCompleter.future.then<void>(
          (_) {
            if (!waitDone.isCompleted) waitDone.complete();
          },
          onError: (Object err, StackTrace st) {
            if (!waitDone.isCompleted) waitDone.completeError(err, st);
          },
        );
        try {
          await waitDone.future;
        } finally {
          doneTimer.cancel();
          localKeepaliveListeners.remove(onKeepalive);
        }
      }();

      // Receiver has confirmed all files are finalized on disk ("s":"d").
      // Teardown socket errors after DONE must never fail a completed transfer.
      try {
        await controlReader.cancel();
      } catch (_) {}
      try {
        await controlSocket.close().timeout(const Duration(seconds: 1));
      } catch (_) {}

      emitUpdate(
        TransferModel(
          status: "Transfer Complete!",
          transferred: finalMB,
          totalSize: finalMB,
          avgSpeed: avg.toStringAsFixed(2),
          totalTime: elapsedSec.toStringAsFixed(1),
          fileName: originalName,
          progress: 1.0,
          phase: TransferPhase.done,
        ),
      );
    } on PathAccessException catch (e) {
      final msg = "Error: $e";
      emitUpdate(
        TransferModel(
          status: msg,
          fileName: originalName ?? "",
          phase: TransferPhase.failed,
        ),
      );
      throw TransferSendException(msg, TransferPhase.failed);
    } on HandshakeException catch (e) {
      final msg =
          "Security Alert: Peer identity verification failed (${e.message}).";
      emitUpdate(
        TransferModel(
          status: msg,
          fileName: originalName ?? "",
          phase: TransferPhase.failed,
        ),
      );
      throw TransferSendException(msg, TransferPhase.failed);
    } on TlsException catch (e) {
      final msg = "Security Alert: TLS handshake failed (${e.message}).";
      emitUpdate(
        TransferModel(
          status: msg,
          fileName: originalName ?? "",
          phase: TransferPhase.failed,
        ),
      );
      throw TransferSendException(msg, TransferPhase.failed);
    } catch (e) {
      late final String terminalStatus;
      late final TransferPhase terminalPhase;

      if (myTransferSeq != _activeTransferSeq) {
        terminalStatus = "Transfer Cancelled";
        terminalPhase = TransferPhase.cancelled;
      } else if (_isCancelled || e.toString().contains("Transfer Cancelled")) {
        terminalStatus = _wasRejectedByReceiver
            ? (_cancelReason ??
                "Transfer cancelled by ${_currentTargetDeviceName ?? 'Receiver'}")
            : (_cancelReason ?? "Transfer Cancelled");
        terminalPhase = TransferPhase.cancelled;
      } else if (_wasRejectedByReceiver) {
        terminalStatus = e.toString();
        terminalPhase = TransferPhase.cancelled;
      } else if (e.toString().contains("Receiver disconnected") ||
          e.toString().contains("Transfer Timeout")) {
        terminalStatus =
            "Transfer cancelled by ${_currentTargetDeviceName ?? 'the other device'}";
        terminalPhase = TransferPhase.cancelled;
      } else if (e is SocketException) {
        terminalStatus = _mapSocketError(e);
        terminalPhase =
            _isCancelled || (sentMetadataHeader && isSocketPeerReset(e))
            ? TransferPhase.cancelled
            : TransferPhase.failed;
      } else if (e is TimeoutException) {
        terminalStatus = sentMetadataHeader
            ? "Connection lost with ${_currentTargetDeviceName ?? 'the other device'} during transfer."
            : "Couldn't reach ${_currentTargetDeviceName ?? 'the other device'}. Make sure both devices are connected to the same Wi-Fi or Hotspot.";
        terminalPhase = TransferPhase.failed;
      } else {
        final raw = e.toString();
        terminalStatus = raw.startsWith('Error: ') ? raw.substring(7) : raw;
        terminalPhase = TransferPhase.failed;
      }

      emitUpdate(
        TransferModel(
          status: terminalStatus,
          transferred: sentBytes / 1024 / 1024,
          totalSize: totalSizeBytes / 1024 / 1024,
          progress: totalSizeBytes > 0 ? sentBytes / totalSizeBytes : 0.0,
          fileName: originalName ?? "",
          phase: terminalPhase,
        ),
      );
      throw TransferSendException(terminalStatus, terminalPhase);
    } finally {
      final bool isCurrentSession = myTransferSeq == _activeTransferSeq;
      for (final cb in localAbortListeners.toList()) {
        cb();
      }
      localAbortListeners.clear();
      localKeepaliveListeners.clear();
      if (isCurrentSession &&
          identical(_activeAbortListeners, localAbortListeners)) {
        _activeAbortListeners = <void Function()>{};
      }
      if (localReadyCompleter != null && !localReadyCompleter.isCompleted) {
        localReadyCompleter.completeError('Transfer Cancelled');
      }
      if (localDoneCompleter != null && !localDoneCompleter.isCompleted) {
        localDoneCompleter.completeError('Transfer Cancelled');
      }
      if (isCurrentSession) {
        if (identical(_activeReadyCompleter, localReadyCompleter)) {
          _activeReadyCompleter = null;
        }
        if (identical(_activeDoneCompleter, localDoneCompleter)) {
          _activeDoneCompleter = null;
        }
      }
      if (localReverseControlCompleter != null &&
          !localReverseControlCompleter.isCompleted) {
        localReverseControlCompleter.completeError('Transfer Cancelled');
      }
      if (isCurrentSession &&
          identical(_reverseControlCompleter, localReverseControlCompleter)) {
        _reverseControlCompleter = null;
      }
      for (final waiter in localReverseDataWaiters.toList()) {
        if (!waiter.isCompleted) {
          waiter.completeError('Transfer Cancelled');
        }
      }
      localReverseDataWaiters.clear();
      for (final sock in localReverseUnclaimedData) {
        try {
          sock.destroy();
        } catch (_) {}
      }
      localReverseUnclaimedData.clear();

      try {
        await reverseAcceptSub?.cancel();
      } catch (_) {}
      try {
        await reverseFastAcceptSub?.cancel();
      } catch (_) {}
      try {
        await localReverseSecureServer?.close();
      } catch (_) {}
      try {
        await localReversePlainServer?.close();
      } catch (_) {}
      try {
        await localReverseFastDataServer?.close();
      } catch (_) {}
      if (isCurrentSession) {
        if (identical(_reverseSecureServer, localReverseSecureServer)) {
          _reverseSecureServer = null;
        }
        if (identical(_reversePlainServer, localReversePlainServer)) {
          _reversePlainServer = null;
        }
        if (identical(_reverseFastDataServer, localReverseFastDataServer)) {
          _reverseFastDataServer = null;
        }
      }

      for (final r in auxiliaryReaders) {
        try {
          await r.cancel();
        } catch (_) {}
      }
      auxiliaryReaders.clear();
      for (final ws in localWorkerSockets.toList()) {
        try {
          ws.destroy();
        } catch (_) {}
      }
      localWorkerSockets.clear();
      if (!identical(_closingCancelSocket, controlSocket)) {
        try {
          await controlReader?.cancel();
        } catch (_) {}
        try {
          controlSocket?.destroy();
        } catch (_) {}
      } else {
        final readerToCancel = controlReader;
        unawaited(
          _pendingCancelFuture.whenComplete(() async {
            try {
              await readerToCancel?.cancel();
            } catch (_) {}
          }),
        );
      }
      if (isCurrentSession) {
        if (identical(_activeSocket, controlSocket)) {
          _activeSocket = null;
        }
        _canSendJsonCancelOnControl = false;
        _isCancelled = false;
      }
    }
  }

  /// Handles abrupt control socket errors/closures prior to terminal `DONE`
  /// completion so in-flight workers and reverse waiters abort immediately.
  void _handleControlChannelDisconnect({
    required int transferSeq,
    required Completer<Map<String, dynamic>> readyCompleter,
    required Completer<void> doneCompleter,
    Socket? controlSocket,
    Object? disconnectError,
    void Function(Object error)? onControlAbort,
  }) {
    if (transferSeq != _activeTransferSeq) {
      try {
        controlSocket?.destroy();
      } catch (_) {}
      if (!readyCompleter.isCompleted) {
        readyCompleter.completeError("Transfer Cancelled");
      }
      if (!doneCompleter.isCompleted) {
        doneCompleter.completeError("Transfer Cancelled");
      }
      return;
    }
    if (readyCompleter.isCompleted && doneCompleter.isCompleted) {
      return;
    }
    final bool isHardNetworkFailure =
        disconnectError is SocketException &&
        !isSocketPeerReset(disconnectError);
    if (readyCompleter.isCompleted &&
        !doneCompleter.isCompleted &&
        !isHardNetworkFailure) {
      _isCancelled = true;
      _cancelReason ??=
          "Transfer cancelled by ${_currentTargetDeviceName ?? 'the other device'}";
    }
    final Object abortErr =
        isHardNetworkFailure ? disconnectError : "Receiver disconnected.";
    onControlAbort?.call(abortErr);
    _abortInflightTransport(
      abortErr,
      transferSeq: transferSeq,
      controlSocket: controlSocket,
    );
    if (!readyCompleter.isCompleted) {
      readyCompleter.completeError(abortErr);
    }
    if (!doneCompleter.isCompleted) {
      doneCompleter.completeError(abortErr);
    }
  }

  /// Tears down any pending reverse-connect waiters, unclaimed sockets,
  /// worker data sockets, and control socket immediately so the sender exits
  /// without waiting for socket timeouts when the receiver rejects or cancels.
  void _abortInflightTransport(
    Object error, {
    required int transferSeq,
    Socket? controlSocket,
  }) {
    if (transferSeq != _activeTransferSeq) {
      try {
        controlSocket?.destroy();
      } catch (_) {}
      return;
    }
    _fireActiveAbortListeners();
    if (_reverseControlCompleter != null &&
        !_reverseControlCompleter!.isCompleted) {
      _reverseControlCompleter!.completeError(error);
    }
    _reverseControlCompleter = null;
    for (final waiter in _reverseDataWaiters.toList()) {
      if (!waiter.isCompleted) {
        waiter.completeError(error);
      }
    }
    _reverseDataWaiters.clear();
    for (final sock in _reverseUnclaimedData.toList()) {
      try {
        sock.destroy();
      } catch (_) {}
    }
    _reverseUnclaimedData.clear();
    for (final ws in _activeWorkerSockets.toList()) {
      try {
        ws.destroy();
      } catch (_) {}
    }
    _activeWorkerSockets.clear();
    try {
      controlSocket?.destroy();
    } catch (_) {}
    try {
      _activeSocket?.destroy();
    } catch (_) {}
    _activeSocket = null;
    unawaited(_reverseSecureServer?.close());
    unawaited(_reversePlainServer?.close());
    unawaited(_reverseFastDataServer?.close());
    _reverseSecureServer = null;
    _reversePlainServer = null;
    _reverseFastDataServer = null;
  }

  void _dispatchReverseIncomingSocket({
    required Socket incoming,
    required String expectedSessionId,
    String? expectedReverseToken,
    String? Function()? expectedPeerIpProvider,
    String? Function()? expectedDataTokenProvider,
    required void Function(
      Socket socket,
      BufferedSocketReader reader,
      bool peerSupportsDataAuth,
    )
        onControlConnected,
    required void Function(
      int workerIndex,
      Socket socket,
      BufferedSocketReader reader,
    )
        onDataWorkerConnected,
  }) async {
    try {
      suppressUnhandledSocketDone(incoming);
      final reader = BufferedSocketReader(incoming);
      final res = await reader.readJsonHeader(
        maxHeaderBytes: 64 * 1024,
        timeout: const Duration(seconds: 10),
      );
      if (res == null) {
        incoming.destroy();
        return;
      }
      if (expectedReverseToken != null &&
          expectedReverseToken.isNotEmpty &&
          res.header["reverseToken"] != expectedReverseToken) {
        await reader.cancel();
        incoming.destroy();
        return;
      }
      final role = res.header["role"] as String?;
      if (role == "reverse_control") {
        final bool peerSupportsDataAuth = res.header["dataAuth"] == true;
        onControlConnected(incoming, reader, peerSupportsDataAuth);
      } else if (role == "data" &&
          res.header["sessionId"] == expectedSessionId) {
        final expectedIp = expectedPeerIpProvider?.call();
        if (expectedIp != null &&
            expectedIp.isNotEmpty &&
            incoming.remoteAddress.address != expectedIp) {
          await reader.cancel();
          incoming.destroy();
          return;
        }
        final expectedToken = expectedDataTokenProvider?.call();
        if (expectedToken != null &&
            expectedToken.isNotEmpty &&
            res.header["dataToken"] != expectedToken) {
          await reader.cancel();
          incoming.destroy();
          return;
        }
        final idx = (res.header["workerIndex"] as num?)?.toInt() ?? 0;
        onDataWorkerConnected(idx, incoming, reader);
      } else {
        await reader.cancel();
        incoming.destroy();
      }
    } catch (_) {
      incoming.destroy();
    }
  }

  /// Deduplicates relative metadata paths case-insensitively within a single batch
  /// (plan T-009) so case-insensitive filesystems (Windows/Android) never
  /// overwrite files like `Report.pdf` and `report.pdf`.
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

  void _deliverReverseDataSocket(
    Socket sock, {
    required ListQueue<Completer<Socket>> waiters,
    required List<Socket> unclaimed,
  }) {
    while (waiters.isNotEmpty) {
      final waiter = waiters.removeFirst();
      if (!waiter.isCompleted) {
        waiter.complete(sock);
        return;
      }
    }
    unclaimed.add(sock);
  }

  /// Monotonic session sequence for the currently running transfer.
  int get activeTransferSeq => _activeTransferSeq;

  /// Fails a pending reverse-connect listener setup without marking the
  /// transfer as user-cancelled, so pre-bytes Direct fallback to Router LAN
  /// remains intact. When [expectedTransferSeq] is supplied, stale calls from
  /// a cancelled prior transfer are ignored safely.
  void failReverseSetup(
    Object error, [
    StackTrace? stackTrace,
    int? expectedTransferSeq,
  ]) {
    if (expectedTransferSeq != null &&
        expectedTransferSeq != _activeTransferSeq) {
      return;
    }
    if (_reverseControlCompleter != null &&
        !_reverseControlCompleter!.isCompleted) {
      _reverseControlCompleter!.completeError(error, stackTrace);
    }
    for (final waiter in _reverseDataWaiters.toList()) {
      if (!waiter.isCompleted) {
        waiter.completeError(error, stackTrace);
      }
    }
    _reverseDataWaiters.clear();
  }

  /// Cancels an active send operation.
  void cancel({String? reason}) {
    _isCancelled = true;
    _cancelReason = reason;
    _fireActiveAbortListeners();
    final cancelErr = reason ?? 'Transfer Cancelled';
    if (_activeReadyCompleter != null && !_activeReadyCompleter!.isCompleted) {
      _activeReadyCompleter!.completeError(cancelErr);
    }
    if (_activeDoneCompleter != null && !_activeDoneCompleter!.isCompleted) {
      _activeDoneCompleter!.completeError(cancelErr);
    }
    if (_reverseControlCompleter != null &&
        !_reverseControlCompleter!.isCompleted) {
      _reverseControlCompleter!.completeError(cancelErr);
    }
    for (final waiter in _reverseDataWaiters.toList()) {
      if (!waiter.isCompleted) {
        waiter.completeError(cancelErr);
      }
    }
    _reverseDataWaiters.clear();
    for (final sock in _reverseUnclaimedData) {
      try {
        sock.destroy();
      } catch (_) {}
    }
    _reverseUnclaimedData.clear();
    _reversePlainServer?.close();
    _reverseSecureServer?.close();
    _reverseFastDataServer?.close();
    final activeControl = _activeSocket;
    final bool notifyPeerCancel = _canSendJsonCancelOnControl;
    _activeSocket = null;
    _canSendJsonCancelOnControl = false;
    if (activeControl != null && notifyPeerCancel) {
      // Queue explicit CANCELLED on the JSON-only v2 control socket BEFORE
      // destroying worker sockets so the receiver observes REJECTED cleanly
      // and deletes partials immediately instead of retaining them for resume.
      _closingCancelSocket = activeControl;
      final cancelFuture = () async {
        try {
          activeControl.write(
            '${jsonEncode({"status": "REJECTED", "reason": "CANCELLED"})}\n',
          );
          await activeControl.flush().timeout(
            const Duration(milliseconds: 80),
          );
          await activeControl.close().timeout(
            const Duration(milliseconds: 50),
          );
        } catch (_) {
        } finally {
          try {
            activeControl.destroy();
          } catch (_) {}
          if (identical(_closingCancelSocket, activeControl)) {
            _closingCancelSocket = null;
          }
        }
      }();
      _pendingCancelFuture = cancelFuture;
      unawaited(cancelFuture);
    } else if (activeControl != null) {
      try {
        activeControl.destroy();
      } catch (_) {}
    }
    for (final ws in _activeWorkerSockets.toList()) {
      try {
        ws.destroy();
      } catch (_) {}
    }
    _activeWorkerSockets.clear();
  }

  void _fireActiveAbortListeners() {
    for (final cb in _activeAbortListeners.toList()) {
      cb();
    }
    _activeAbortListeners.clear();
  }

  /// Maps a [SocketException] to a user-friendly error message.
  String _mapSocketError(SocketException e) {
    final msg = e.message.toLowerCase();
    final osError = e.osError?.errorCode;
    final peerLabel = _currentTargetDeviceName ?? 'the other device';

    if (osError == 111 ||
        osError == 10061 ||
        msg.contains("connection refused")) {
      return "$peerLabel isn't ready to receive yet. Make sure Daphq is open and discoverable on $peerLabel.";
    } else if (osError == 113 ||
        osError == 112 ||
        osError == 10060 ||
        osError == 10065) {
      return "Couldn't reach $peerLabel. Make sure both devices are connected to the same Wi-Fi or Hotspot.";
    } else if (osError == 101 ||
        osError == 10051 ||
        osError == 10053 ||
        osError == 10050 ||
        msg.contains("network is unreachable") ||
        msg.contains("software caused connection abort")) {
      return "Wi-Fi connection was interrupted. Please reconnect and try again.";
    } else if (isSocketPeerReset(e)) {
      return "Transfer cancelled by $peerLabel.";
    } else {
      return "Connection lost with $peerLabel. Please check your Wi-Fi or Hotspot and try again.";
    }
  }
}
