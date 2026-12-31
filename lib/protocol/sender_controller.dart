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
import 'sender_isolate_worker.dart';
import 'single_stream_sender.dart';
import 'tiny_file_prefetcher.dart';
import 'transfer_manifest_builder.dart';
import 'transfer_protocol.dart';
import 'transfer_resume_store.dart';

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
  Completer<
    ({
      Socket socket,
      BufferedSocketReader reader,
      bool peerSupportsDataAuth,
      bool peerSupportsTlsDataPort,
    })?
  >?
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

  /// Sends files or folders to the receiver at [targetIp] (or awaits reverse
  /// outbound connections from the receiver when [listenForReverseReceiver] is true).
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
    bool useBackgroundIsolate = true,
  }) async {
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
    final List<BufferedSocketReader> auxiliaryReaders =
        <BufferedSocketReader>[];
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
    Completer<
      ({
        Socket socket,
        BufferedSocketReader reader,
        bool peerSupportsDataAuth,
        bool peerSupportsTlsDataPort,
      })?
    >?
    localReverseControlCompleter;
    Completer<Map<String, dynamic>>? localReadyCompleter;
    Completer<void>? localDoneCompleter;
    SenderIsolateHandle? activeIsolateHandle;
    void Function(int deltaBytes, String fileName)? activeProgressSink;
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
          status: 'Analyzing Files...',
          analyzeCount: 0,
          phase: TransferPhase.analyzing,
        ),
      );

      final TransferManifest manifest = await TransferManifestBuilder.build(
        paths: paths,
        resumeMinFileBytes: resumeMinFileBytes,
        isAborted: isTransferAborted,
        onAnalyzeProgress: (count) => emitUpdate(
          TransferModel(
            status: 'Analyzing...',
            analyzeCount: count,
            phase: TransferPhase.analyzing,
          ),
        ),
      );
      final List<Map<String, dynamic>> fileList = manifest.fileList;
      final List<String> emptyDirs = manifest.emptyDirs;
      totalSizeBytes = manifest.totalSizeBytes;
      final int nonEmptyFileCount = manifest.nonEmptyFileCount;
      originalName = manifest.originalName;

      final int requestedStreams = TransferTuningProfile.resolveSenderStreams(
        requestedStreams: parallelStreams,
        totalSizeBytes: totalSizeBytes.toInt(),
        nonEmptyFileCount: nonEmptyFileCount,
        adaptiveStreamScaling: adaptiveStreamScaling,
      );
      final bool isV2Requested =
          useTls ||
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
        if (isV2Requested) 'v': 2,
        if (isV2Requested) 'sessionId': sessionId,
        if (isV2Requested) 'streams': requestedStreams,
        if (isV2Requested) 'dataAuth': true,
        if (isV2Requested) 'tlsDataPortCap': true,
        if (localIdentity != null) 'senderPeerId': localIdentity.peerId,
        if (localIdentity != null) 'senderFp': localIdentity.certFingerprint,
        'fileName': originalName,
        'fileSize': totalSizeBytes,
        'senderDeviceName': senderDeviceName,
        'isFolder': manifest.isFolder,
        'files': fileList
            .map(
              (e) => <String, dynamic>{
                'path': e['path'],
                'size': e['size'],
                if (e['fp'] != null) 'fp': e['fp'],
              },
            )
            .toList(),
        if (emptyDirs.isNotEmpty) 'emptyDirs': emptyDirs,
      };

      final String preflightHeader = '${jsonEncode(metadata)}\n';
      if (preflightHeader.length > 32 * 1024 * 1024) {
        throw 'Too many files selected (${fileList.length} files). '
            'The transfer metadata is too large. '
            'Please select a subfolder instead of the entire drive root.';
      }

      emitUpdate(
        TransferModel(
          status: listenForReverseReceiver
              ? 'Waiting for direct reverse link...'
              : 'Connecting...',
          fileName: originalName,
          phase: TransferPhase.waitingAuth,
        ),
      );

      final reverseControlCompleter =
          Completer<
            ({
              Socket socket,
              BufferedSocketReader reader,
              bool peerSupportsDataAuth,
              bool peerSupportsTlsDataPort,
            })?
          >();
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
            suppressUnhandledSocketDone(incoming);
            try {
              incoming.setOption(SocketOption.tcpNoDelay, true);
            } catch (_) {}
            _dispatchReverseIncomingSocket(
              incoming: incoming,
              expectedSessionId: sessionId,
              expectedReverseToken: reverseAuthToken,
              expectedPeerIpProvider: () => expectedReversePeerIp,
              expectedDataTokenProvider: () => reverseDataToken,
              onControlConnected: (
                sock,
                reader,
                peerSupportsDataAuth,
                peerSupportsTlsDataPort,
              ) {
                final String? remoteIp = trySocketRemoteIp(sock);
                if (remoteIp != null &&
                    !reverseControlCompleter.isCompleted &&
                    !isTransferAborted()) {
                  expectedReversePeerIp = remoteIp;
                  reverseControlCompleter.complete((
                    socket: sock,
                    reader: reader,
                    peerSupportsDataAuth: peerSupportsDataAuth,
                    peerSupportsTlsDataPort: peerSupportsTlsDataPort,
                  ));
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
                final iso = activeIsolateHandle;
                if (iso != null && iso.hasConnectedWorker) {
                  unawaited(reader.cancel());
                  sock.destroy();
                  return;
                }
                if (localReverseDataWaiters.isEmpty &&
                    localReverseUnclaimedData.length >= requestedStreams) {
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
                if (iso != null && !iso.hasConnectedWorker) {
                  iso.abortForMainFallback();
                }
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
          throw 'Transfer Cancelled';
        }
        controlSocket = ctrl.socket;
        controlReader = ctrl.reader;
        final String controlPeerIp =
            trySocketRemoteIp(controlSocket) ?? expectedReversePeerIp ?? '';
        expectedReversePeerIp = controlPeerIp;

        final bool allowPlainReverseFastData =
            !useTls ||
            SmartLinkEvaluator.isPrivateDirectLinkIp(controlPeerIp) ||
            (isPrivateDirectLinkProvider?.call() ?? false);
        final bool allowReverseTlsIsolateData =
            !allowPlainReverseFastData &&
            useTls &&
            ctrl.peerSupportsTlsDataPort &&
            localIdentity != null;
        if (isV2Requested &&
            requestedStreams > 1 &&
            (allowPlainReverseFastData || allowReverseTlsIsolateData)) {
          if (useTls && ctrl.peerSupportsDataAuth) {
            reverseDataToken = generateTransferSessionId();
            metadata['dataToken'] = reverseDataToken;
          }
          bool boundInIsolate = false;
          if (useBackgroundIsolate) {
            try {
              final handle = await SenderIsolateHandle.spawnReverseBind(
                bindTls: !allowPlainReverseFastData,
                sessionId: sessionId,
                expectedPeerIp: controlPeerIp,
                expectedReverseToken: reverseAuthToken,
                expectedDataToken: reverseDataToken,
                maxStreams: requestedStreams,
                certificatePem: localIdentity?.certificatePem,
                privateKeyPem: localIdentity?.privateKeyPem,
                onProgress: (delta, name) =>
                    activeProgressSink?.call(delta, name),
              );
              activeIsolateHandle = handle;
              localAbortListeners.add(
                () => handle.abort(reason: activeAbortError().toString()),
              );
              localKeepaliveListeners.add(handle.notifyKeepalive);
              if (isTransferAborted()) {
                handle.abort(reason: activeAbortError().toString());
                throw activeAbortError();
              }
              if (handle.boundPort != null && handle.boundPort! > 0) {
                if (handle.boundIsTls) {
                  metadata['tlsDataPort'] = handle.boundPort;
                } else {
                  metadata['dataPort'] = handle.boundPort;
                }
                boundInIsolate = true;
              }
            } catch (_) {
              final stale = activeIsolateHandle;
              activeIsolateHandle = null;
              if (stale != null) {
                unawaited(stale.ensureDisposed());
              }
              if (isTransferAborted()) {
                rethrow;
              }
            }
          }
          if (!boundInIsolate && allowPlainReverseFastData) {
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
                  suppressUnhandledSocketDone(incoming);
                  final String? remoteIp = trySocketRemoteIp(incoming);
                  if (isTransferAborted() ||
                      remoteIp == null ||
                      remoteIp != controlPeerIp ||
                      (localReverseDataWaiters.isEmpty &&
                          localReverseUnclaimedData.length >=
                              requestedStreams)) {
                    incoming.destroy();
                    return;
                  }
                  _dispatchReverseIncomingSocket(
                    incoming: incoming,
                    expectedSessionId: sessionId,
                    expectedReverseToken: reverseAuthToken,
                    expectedPeerIpProvider: () => controlPeerIp,
                    expectedDataTokenProvider: () => reverseDataToken,
                    onControlConnected: (sock, rdr, _, _) {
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
              metadata['dataPort'] = fastSrv.port;
            } catch (_) {}
          }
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
          if (isTransferAborted()) throw 'Transfer Cancelled';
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

      if (isTransferAborted()) throw 'Transfer Cancelled';
      if (myTransferSeq == _activeTransferSeq) {
        _activeSocket = controlSocket;
      }

      if (useTls && !listenForReverseReceiver) {
        final peerCert = controlSocket is SecureSocket
            ? controlSocket.peerCertificate
            : null;
        if (peerCert != null) {
          observedPeerFp = DeviceIdentityService.fingerprintFromCertificate(
            peerCert,
          );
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
        metadata['senderCertPem'] = localIdentity.certificatePem;
        metadata['senderProof'] = DeviceIdentityService.signAuthProof(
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
      if (isTransferAborted()) throw 'Transfer Cancelled';
      if (senderFreqMhz != null && senderFreqMhz > 0) {
        metadata['freqMhz'] = senderFreqMhz;
      }

      final String header = '${jsonEncode(metadata)}\n';
      if (header.length > 32 * 1024 * 1024) {
        throw 'Too many files selected (${fileList.length} files). '
            'The transfer metadata is too large. '
            'Please select a subfolder instead of the entire drive root.';
      }

      try {
        controlSocket.write(header);
        await flushWithTimeout(controlSocket, isAborted: isTransferAborted);
        sentMetadataHeader = true;
      } on SocketException {
        throw 'Connection lost before sending data. Please check network/Hotspot.';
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
              if (response['status'] == 'REJECTED') {
                final reason = response['reason'];
                final String targetLabel =
                    _currentTargetDeviceName ?? 'Receiver';
                final String errorMsg = reason == 'OUT_OF_SPACE'
                    ? 'Transfer rejected by $targetLabel: Insufficient storage space.'
                    : reason == 'HEADER_TOO_LARGE'
                    ? 'Too many files — the transfer metadata is too large. Please select a subfolder instead.'
                    : reason == 'CANCELLED'
                    ? 'Transfer cancelled by $targetLabel.'
                    : reason == 'BUSY'
                    ? '$targetLabel is busy with another transfer.'
                    : 'Transfer rejected by $targetLabel.';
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
              } else if (response['s'] == 'r') {
                if (!readyCompleter.isCompleted) {
                  readyCompleter.complete(response);
                }
              } else if (response['s'] == 'd') {
                if (!doneCompleter.isCompleted) {
                  doneCompleter.complete();
                }
              } else if (response['s'] == 'k') {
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
          status:
              'Waiting for ${_currentTargetDeviceName ?? 'Receiver'} to accept...',
          fileName: originalName,
          totalSize: totalSizeBytes / 1024 / 1024,
          phase: TransferPhase.waitingAuth,
        ),
      );

      late final Map<String, dynamic> readyResponse;
      try {
        readyResponse = await readyCompleter.future.timeout(
          const Duration(minutes: AppConstants.authTimeoutMinutes),
          onTimeout: () => throw 'Timeout',
        );
      } catch (e) {
        if (e == 'Timeout') {
          throw 'Receiver disconnected or timeout before answering.';
        }
        rethrow;
      }

      final int negotiatedVersion = (readyResponse['v'] as num?)?.toInt() ?? 1;
      final int acceptedStreams =
          ((readyResponse['streams'] as num?)?.toInt() ?? 1).clamp(1, 4);
      final int? readyDataPort = (readyResponse['dataPort'] as num?)?.toInt();
      final int? readyTlsDataPort =
          (readyResponse['tlsDataPort'] as num?)?.toInt();
      final String? readyDataToken = (readyResponse['dataToken'] as String?)
          ?.trim();
      final int? readyFreqMhz = (readyResponse['freqMhz'] as num?)?.toInt();
      if (readyFreqMhz != null && readyFreqMhz > 0) {
        onPeerReportedFrequency?.call(readyFreqMhz);
      }

      observedPeerFp = await _verifyReadyIdentity(
        readyResponse: readyResponse,
        useTls: useTls,
        negotiatedVersion: negotiatedVersion,
        listenForReverseReceiver: listenForReverseReceiver,
        sessionId: sessionId,
        observedPeerFp: observedPeerFp,
        expectedPeerFingerprintProvider: expectedPeerFingerprintProvider,
        localIdentity: localIdentity,
        onVerifyPeerFingerprint: onVerifyPeerFingerprint,
        isTransferAborted: isTransferAborted,
        activeAbortError: activeAbortError,
      );

      final Map<int, int> resumeOffsets = <int, int>{};
      final rawResumeOffsets = readyResponse['resumeOffsets'];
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
          final int fileSize = fileList[fileIdx]['size'] as int;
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
      if (myTransferSeq == _activeTransferSeq &&
          negotiatedVersion >= 2 &&
          acceptedStreams > 1) {
        _canSendJsonCancelOnControl = true;
      }
      stopwatch.start();
      emitUpdate(
        TransferModel(
          status: 'Sending files...',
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
              status: 'Sending files...',
              totalSize: totalSizeBytes / 1024 / 1024,
              progress: totalSizeBytes > 0 ? sentBytes / totalSizeBytes : 0.0,
              phase: TransferPhase.sending,
            ),
          );
        });
      }

      activeProgressSink = reportBytesSent;

      if (isTransferAborted()) {
        throw activeAbortError();
      }

      if (negotiatedVersion >= 2 && acceptedStreams > 1) {
        bool completedInIsolate = false;
        final bool isDesktop =
            Platform.isWindows || Platform.isLinux || Platform.isMacOS;

        if (useBackgroundIsolate) {
          if (listenForReverseReceiver) {
            final reverseHandle = activeIsolateHandle;
            if (reverseHandle != null) {
              if (localReverseUnclaimedData.isNotEmpty &&
                  !reverseHandle.hasConnectedWorker) {
                reverseHandle.abortForMainFallback();
                await reverseHandle.ensureDisposed();
                activeIsolateHandle = null;
              } else {
                reverseHandle.startReverse(
                  fileList: fileList,
                  totalSizeBytes: totalSizeBytes.toInt(),
                  nonEmptyFileCount: nonEmptyFileCount,
                  acceptedStreams: acceptedStreams,
                  resumeOffsets: resumeOffsets,
                  isDesktop: isDesktop,
                  flushTimeoutMs: flushTimeout.inMilliseconds,
                );
                try {
                  final outcome = await reverseHandle.awaitCompletion();
                  if (!outcome.fallbackToMain) {
                    completedInIsolate = true;
                  }
                } catch (workerErr) {
                  final Object effectiveErr =
                      (!_isCancelled &&
                          controlAbortError != null &&
                          workerErr is String)
                      ? controlAbortError!
                      : workerErr;
                  await _graceWaitOnPeerAbort(
                    workerError: effectiveErr,
                    doneCompleter: doneCompleter,
                  );
                  if (!identical(effectiveErr, workerErr)) {
                    throw effectiveErr;
                  }
                  rethrow;
                } finally {
                  activeIsolateHandle = null;
                }
              }
            }
          } else {
            final bool allowFastDataPort =
                !useTls ||
                (isPrivateDirectLinkProvider?.call() ?? false) ||
                SmartLinkEvaluator.isPrivateDirectLinkIp(targetIp);
            final bool useFastDataPort =
                allowFastDataPort && readyDataPort != null && readyDataPort > 0;
            SenderIsolateHandle? outboundHandle;
            try {
              outboundHandle = await SenderIsolateHandle.spawnOutbound(
                fileList: fileList,
                totalSizeBytes: totalSizeBytes.toInt(),
                nonEmptyFileCount: nonEmptyFileCount,
                acceptedStreams: acceptedStreams,
                resumeOffsets: resumeOffsets,
                targetIp: targetIp,
                primaryPort: port,
                useTls: useTls,
                observedPeerFp: observedPeerFp,
                sessionId: sessionId,
                fastDataPort: useFastDataPort ? readyDataPort : null,
                tlsDataPort: (!useFastDataPort && useTls)
                    ? readyTlsDataPort
                    : null,
                readyDataToken: readyDataToken,
                isDesktop: isDesktop,
                flushTimeoutMs: flushTimeout.inMilliseconds,
                onProgress: reportBytesSent,
              );
              activeIsolateHandle = outboundHandle;
              localAbortListeners.add(
                () =>
                    outboundHandle?.abort(reason: activeAbortError().toString()),
              );
              localKeepaliveListeners.add(outboundHandle.notifyKeepalive);
              if (isTransferAborted()) {
                outboundHandle.abort(reason: activeAbortError().toString());
                throw activeAbortError();
              }
            } catch (_) {
              if (isTransferAborted()) {
                rethrow;
              }
              if (outboundHandle != null) {
                unawaited(outboundHandle.ensureDisposed());
              }
              outboundHandle = null;
              activeIsolateHandle = null;
            }
            if (outboundHandle != null) {
              try {
                await outboundHandle.awaitCompletion();
                completedInIsolate = true;
              } catch (workerErr) {
                final Object effectiveErr =
                    (!_isCancelled &&
                        controlAbortError != null &&
                        workerErr is String)
                    ? controlAbortError!
                    : workerErr;
                await _graceWaitOnPeerAbort(
                  workerError: effectiveErr,
                  doneCompleter: doneCompleter,
                );
                if (!identical(effectiveErr, workerErr)) {
                  throw effectiveErr;
                }
                rethrow;
              } finally {
                activeIsolateHandle = null;
              }
            }
          }
        }

        if (!completedInIsolate) {
          await _runV2WorkerPool(
            fileList: fileList,
            totalSizeBytes: totalSizeBytes.toInt(),
            nonEmptyFileCount: nonEmptyFileCount,
            acceptedStreams: acceptedStreams,
            resumeOffsets: resumeOffsets,
            listenForReverseReceiver: listenForReverseReceiver,
            targetIp: targetIp,
            port: port,
            useTls: useTls,
            observedPeerFp: observedPeerFp,
            sessionId: sessionId,
            readyDataPort: readyDataPort,
            readyTlsDataPort: readyTlsDataPort,
            readyDataToken: readyDataToken,
            isPrivateDirectLinkProvider: isPrivateDirectLinkProvider,
            localReverseUnclaimedData: localReverseUnclaimedData,
            localReverseDataWaiters: localReverseDataWaiters,
            localWorkerSockets: localWorkerSockets,
            doneCompleter: doneCompleter,
            controlAbortErrorProvider: () => controlAbortError,
            isTransferAborted: isTransferAborted,
            activeAbortError: activeAbortError,
            fireLocalAbortListeners: fireLocalAbortListeners,
            flushWithTimeout: flushWithTimeout,
            reportBytesSent: reportBytesSent,
          );
        }
      } else {
        if (activeIsolateHandle != null) {
          final unused = activeIsolateHandle;
          activeIsolateHandle = null;
          unawaited(unused.ensureDisposed());
        }
        await pumpSingleStream(
          controlSocket: controlSocket,
          fileList: fileList,
          isAborted: isTransferAborted,
          activeAbortError: activeAbortError,
          flushWithTimeout: flushWithTimeout,
          reportBytesSent: reportBytesSent,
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
          status: 'Finishing up...',
          fileName: originalName,
          speed: 0,
          transferred: finalMB,
          totalSize: finalMB,
          avgSpeed: avg.toStringAsFixed(2),
          progress: 1.0,
          phase: TransferPhase.finalizing,
        ),
      );

      await _awaitDoneWithKeepalive(
        doneCompleter: doneCompleter,
        localKeepaliveListeners: localKeepaliveListeners,
      );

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
          status: 'Transfer Complete!',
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
      final msg = 'Error: $e';
      emitUpdate(
        TransferModel(
          status: msg,
          fileName: originalName ?? '',
          phase: TransferPhase.failed,
        ),
      );
      throw TransferSendException(msg, TransferPhase.failed);
    } on HandshakeException catch (e) {
      final msg =
          'Security Alert: Peer identity verification failed (${e.message}).';
      emitUpdate(
        TransferModel(
          status: msg,
          fileName: originalName ?? '',
          phase: TransferPhase.failed,
        ),
      );
      throw TransferSendException(msg, TransferPhase.failed);
    } on TlsException catch (e) {
      final msg = 'Security Alert: TLS handshake failed (${e.message}).';
      emitUpdate(
        TransferModel(
          status: msg,
          fileName: originalName ?? '',
          phase: TransferPhase.failed,
        ),
      );
      throw TransferSendException(msg, TransferPhase.failed);
    } catch (e) {
      late final String terminalStatus;
      late final TransferPhase terminalPhase;

      if (myTransferSeq != _activeTransferSeq) {
        terminalStatus = 'Transfer Cancelled';
        terminalPhase = TransferPhase.cancelled;
      } else if (_isCancelled || e.toString().contains('Transfer Cancelled')) {
        terminalStatus = _wasRejectedByReceiver
            ? (_cancelReason ??
                  'Transfer cancelled by ${_currentTargetDeviceName ?? 'Receiver'}')
            : (_cancelReason ?? 'Transfer Cancelled');
        terminalPhase = TransferPhase.cancelled;
      } else if (_wasRejectedByReceiver) {
        terminalStatus = e.toString();
        terminalPhase = TransferPhase.cancelled;
      } else if (e.toString().contains('Receiver disconnected') ||
          e.toString().contains('Transfer Timeout')) {
        terminalStatus =
            'Transfer cancelled by ${_currentTargetDeviceName ?? 'the other device'}';
        terminalPhase = TransferPhase.cancelled;
      } else if (e is SocketException) {
        terminalStatus = mapSenderSocketError(
          e,
          peerLabel: _currentTargetDeviceName ?? 'the other device',
        );
        terminalPhase =
            _isCancelled || (sentMetadataHeader && isSocketPeerReset(e))
            ? TransferPhase.cancelled
            : TransferPhase.failed;
      } else if (e is TimeoutException) {
        terminalStatus = sentMetadataHeader
            ? 'Connection lost with ${_currentTargetDeviceName ?? 'the other device'} during transfer.'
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
          fileName: originalName ?? '',
          phase: terminalPhase,
        ),
      );
      throw TransferSendException(terminalStatus, terminalPhase);
    } finally {
      final bool isCurrentSession = myTransferSeq == _activeTransferSeq;
      if (activeIsolateHandle != null) {
        final handle = activeIsolateHandle;
        activeIsolateHandle = null;
        unawaited(handle.ensureDisposed());
      }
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

  Future<String?> _verifyReadyIdentity({
    required Map<String, dynamic> readyResponse,
    required bool useTls,
    required int negotiatedVersion,
    required bool listenForReverseReceiver,
    required String sessionId,
    required String? observedPeerFp,
    required String? Function()? expectedPeerFingerprintProvider,
    required DeviceIdentity? localIdentity,
    required Future<bool> Function(String actualFingerprint)?
    onVerifyPeerFingerprint,
    required bool Function() isTransferAborted,
    required Object Function() activeAbortError,
  }) async {
    if (!useTls || negotiatedVersion < 2) return observedPeerFp;

    final String? readyReceiverFp = (readyResponse['receiverFp'] as String?)
        ?.trim()
        .toLowerCase();
    final String? dynamicExpectedFp = expectedPeerFingerprintProvider
        ?.call()
        ?.trim()
        .toLowerCase();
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
      return observedPeerFp;
    }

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
    final String? readyPeerId = (readyResponse['receiverPeerId'] as String?)
        ?.trim()
        .toLowerCase();
    final String? readyCertPem = readyResponse['receiverCertPem'] as String?;
    final String? readyProof = readyResponse['receiverProof'] as String?;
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
    return readyReceiverFp;
  }

  Future<void> _runV2WorkerPool({
    required List<Map<String, dynamic>> fileList,
    required int totalSizeBytes,
    required int nonEmptyFileCount,
    required int acceptedStreams,
    required Map<int, int> resumeOffsets,
    required bool listenForReverseReceiver,
    required String targetIp,
    required int port,
    required bool useTls,
    required String? observedPeerFp,
    required String sessionId,
    required int? readyDataPort,
    int? readyTlsDataPort,
    required String? readyDataToken,
    required bool Function()? isPrivateDirectLinkProvider,
    required List<Socket> localReverseUnclaimedData,
    required ListQueue<Completer<Socket>> localReverseDataWaiters,
    required Set<Socket> localWorkerSockets,
    required Completer<void> doneCompleter,
    required Object? Function() controlAbortErrorProvider,
    required bool Function() isTransferAborted,
    required Object Function() activeAbortError,
    required void Function() fireLocalAbortListeners,
    required Future<void> Function(
      Socket socket, {
      required bool Function() isAborted,
    })
    flushWithTimeout,
    required void Function(int deltaBytes, String activeFileName)
    reportBytesSent,
  }) async {
    final bool isDesktop =
        Platform.isWindows || Platform.isLinux || Platform.isMacOS;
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
    prefetcher.prime();

    bool sessionAborted = false;
    Object? firstWorkerError;
    bool isWorkerAborted() => isTransferAborted() || sessionAborted;

    final bool allowFastDataPort =
        !useTls ||
        (isPrivateDirectLinkProvider?.call() ?? false) ||
        SmartLinkEvaluator.isPrivateDirectLinkIp(targetIp);
    final bool useFastDataPort =
        allowFastDataPort && readyDataPort != null && readyDataPort > 0;
    final int? dedicatedFastPort = useFastDataPort ? readyDataPort : null;
    final int? dedicatedTlsPort = (!useFastDataPort && useTls)
        ? readyTlsDataPort
        : null;
    final bool hasDedicatedPort =
        (dedicatedFastPort != null && dedicatedFastPort > 0) ||
        (dedicatedTlsPort != null && dedicatedTlsPort > 0);
    Completer<bool>? portElection;
    if (!listenForReverseReceiver && hasDedicatedPort) {
      portElection = Completer<bool>();
      unawaited(portElection.future.catchError((_) => false));
    }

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
            throw TimeoutException('Timed out waiting for reverse data worker');
          },
        );
        tuneTransferDataSocket(sock);
        return sock;
      }

      final Socket sock;
      if (portElection != null) {
        final Completer<bool> election = portElection;
        if (workerIdx == 0) {
          try {
            final elected = await connectFastDataWithElection(
              host: targetIp,
              primaryPort: port,
              useTls: useTls,
              timeout: const Duration(
                seconds: AppConstants.connectionTimeoutSeconds,
              ),
              expectedPeerFingerprint: observedPeerFp,
              fastDataPort: dedicatedFastPort,
              tlsDataPort: dedicatedTlsPort,
              isAborted: isWorkerAborted,
              allowFallbackToPrimary: true,
            );
            sock = elected.socket;
            if (!election.isCompleted) {
              election.complete(elected.usedDedicatedPort);
            }
          } catch (e) {
            if (!election.isCompleted) {
              election.completeError(e);
            }
            rethrow;
          }
        } else {
          final bool useDedicated = await election.future;
          if (isWorkerAborted()) {
            throw 'Transfer Cancelled';
          }
          final elected = await connectFastDataWithElection(
            host: targetIp,
            primaryPort: port,
            useTls: useTls,
            timeout: const Duration(
              seconds: AppConstants.connectionTimeoutSeconds,
            ),
            expectedPeerFingerprint: observedPeerFp,
            fastDataPort: useDedicated ? dedicatedFastPort : null,
            tlsDataPort: useDedicated ? dedicatedTlsPort : null,
            isAborted: isWorkerAborted,
            allowFallbackToPrimary: false,
          );
          sock = elected.socket;
        }
      } else {
        final elected = await connectFastDataWithElection(
          host: targetIp,
          primaryPort: port,
          useTls: useTls,
          timeout: const Duration(
            seconds: AppConstants.connectionTimeoutSeconds,
          ),
          expectedPeerFingerprint: observedPeerFp,
          isAborted: isWorkerAborted,
          allowFallbackToPrimary: false,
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
      final controlAbortError = controlAbortErrorProvider();
      final Object effectiveError =
          (!_isCancelled &&
              controlAbortError != null &&
              error.toString() == 'Transfer Cancelled')
          ? controlAbortError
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
            await flushWithTimeout(workerSocket, isAborted: isWorkerAborted);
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
      await _graceWaitOnPeerAbort(
        workerError: firstWorkerError!,
        doneCompleter: doneCompleter,
      );
      throw firstWorkerError!;
    }
    if (isTransferAborted()) {
      throw activeAbortError();
    }
  }

  Future<void> _graceWaitOnPeerAbort({
    required Object workerError,
    required Completer<void> doneCompleter,
  }) async {
    final bool workerLooksLikePeerAbort =
        workerError is SocketException &&
        (isSocketPeerReset(workerError) ||
            workerError.osError?.errorCode == 10053);
    if (!_isCancelled &&
        !_wasRejectedByReceiver &&
        workerLooksLikePeerAbort &&
        !doneCompleter.isCompleted) {
      try {
        await doneCompleter.future.timeout(const Duration(milliseconds: 150));
      } catch (_) {}
    }
  }

  Future<void> _awaitDoneWithKeepalive({
    required Completer<void> doneCompleter,
    required Set<void Function()> localKeepaliveListeners,
  }) async {
    if (doneCompleter.isCompleted) {
      return doneCompleter.future;
    }
    final waitDone = Completer<void>();
    late Timer doneTimer;
    void armDoneTimer() {
      doneTimer = Timer(const Duration(seconds: 60), () {
        if (!waitDone.isCompleted) {
          waitDone.completeError(
            'Timeout waiting for Receiver to finalize disk write.',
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
  }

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
        readyCompleter.completeError('Transfer Cancelled');
      }
      if (!doneCompleter.isCompleted) {
        doneCompleter.completeError('Transfer Cancelled');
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
          'Transfer cancelled by ${_currentTargetDeviceName ?? 'the other device'}';
    }
    final Object abortErr = isHardNetworkFailure
        ? disconnectError
        : 'Receiver disconnected.';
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
      bool peerSupportsTlsDataPort,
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
          res.header['reverseToken'] != expectedReverseToken) {
        await reader.cancel();
        incoming.destroy();
        return;
      }
      final role = res.header['role'] as String?;
      if (role == 'reverse_control') {
        final bool peerSupportsDataAuth = res.header['dataAuth'] == true;
        final bool peerSupportsTlsDataPort =
            res.header['tlsDataPortCap'] == true;
        onControlConnected(
          incoming,
          reader,
          peerSupportsDataAuth,
          peerSupportsTlsDataPort,
        );
      } else if (role == 'data' &&
          res.header['sessionId'] == expectedSessionId) {
        final expectedIp = expectedPeerIpProvider?.call();
        final String? remoteIp = trySocketRemoteIp(incoming);
        if (remoteIp == null ||
            (expectedIp != null &&
                expectedIp.isNotEmpty &&
                remoteIp != expectedIp)) {
          await reader.cancel();
          incoming.destroy();
          return;
        }
        final expectedToken = expectedDataTokenProvider?.call();
        if (expectedToken != null &&
            expectedToken.isNotEmpty &&
            res.header['dataToken'] != expectedToken) {
          await reader.cancel();
          incoming.destroy();
          return;
        }
        final idx = (res.header['workerIndex'] as num?)?.toInt() ?? 0;
        onDataWorkerConnected(idx, incoming, reader);
      } else {
        await reader.cancel();
        incoming.destroy();
      }
    } catch (_) {
      incoming.destroy();
    }
  }

  /// Deduplicates relative metadata paths case-insensitively within a single batch.
  static void deduplicateRelativePaths(List<Map<String, dynamic>> fileList) =>
      TransferManifestBuilder.deduplicateRelativePaths(fileList);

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
  /// transfer as user-cancelled, preserving pre-bytes Direct -> Router LAN fallback.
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
      _closingCancelSocket = activeControl;
      final cancelFuture = () async {
        try {
          activeControl.write(
            '${jsonEncode({'status': 'REJECTED', 'reason': 'CANCELLED'})}\n',
          );
          await activeControl.flush().timeout(const Duration(milliseconds: 80));
          await activeControl.close().timeout(const Duration(milliseconds: 50));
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
}
