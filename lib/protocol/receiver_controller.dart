import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:storage_space/storage_space.dart';

import '../core/app_constants.dart';
import '../fabric/smart_link_evaluator.dart';
import '../models/transfer_model.dart';
import '../security/device_identity_service.dart';
import 'parallel_file_target.dart';
import 'parallel_receive_session.dart';
import 'receive_path_planner.dart';
import 'single_stream_receiver.dart';
import 'transfer_protocol.dart';
import 'transfer_resume_store.dart';

export '../models/transfer_model.dart' show TransferPhase;
export 'protocol_constants.dart' show TransferAuthRequest;

/// Handles the receiver side of the file transfer protocol.
///
/// Binds a plain TCP or TLS 1.3 server (or connects outbound in Reverse-Connect
/// mode), accepts incoming connections, validates metadata & peer trust/SAS,
/// authorizes, and delegates streaming writes to [ParallelReceiveSession] /
/// [SingleStreamReceiver] with atomic `.daphq-partial` commits.
class ReceiverController {
  ServerSocket? _plainServer;
  SecureServerSocket? _secureServer;
  Socket? _activeClient;
  Socket? _closingRejectionSocket;
  Future<void> _pendingRejectionFuture = Future<void>.value();
  Socket? _closingFinalAckSocket;
  BufferedSocketReader? _closingFinalAckReader;
  Future<void> _pendingFinalAckFuture = Future<void>.value();
  bool _hasPendingFinalAck = false;
  int _finalAckSeq = 0;

  BufferedSocketReader? _activeClientReader;
  IOSink? _activeSink;
  String? _activePartialPath;
  final Set<String> _activePartialPaths = <String>{};
  ParallelReceiveSession? _activeV2Session;
  bool _hasActiveTransfer = false;
  bool? _activeTransferIsPrivateDirect;
  void Function()? _activeAuthDismissCallback;
  bool _isCancelled = false;
  String? _cancelReason;
  bool _isActiveTransferCancelled = false;
  String? _activeTransferCancelReason;
  String? _currentSenderDeviceName;
  Map<String, dynamic>? lastReceivedMetadata;
  TransferPhase currentPhase = TransferPhase.idle;

  Future<void> waitForPendingRejection() => _pendingRejectionFuture;
  bool get hasPendingFinalAck => _hasPendingFinalAck;
  Future<void> waitForPendingFinalAck() => _pendingFinalAckFuture;
  bool get hasActiveTransfer => _hasActiveTransfer;
  bool? get activeTransferIsPrivateDirect => _activeTransferIsPrivateDirect;
  bool get isActiveTransferCancelled =>
      _isActiveTransferCancelled || _isCancelled;

  /// Releases any deferred final-ACK socket/reader immediately.
  Future<void> abortPendingFinalAck() async {
    _finalAckSeq++;
    final pendingSocket = _closingFinalAckSocket;
    final pendingReader = _closingFinalAckReader;
    _closingFinalAckSocket = null;
    _closingFinalAckReader = null;
    _hasPendingFinalAck = false;
    try {
      await pendingReader?.cancel();
    } catch (_) {}
    try {
      pendingSocket?.destroy();
    } catch (_) {}
  }

  /// Returns `true` when the server socket is actively bound to `0.0.0.0`,
  /// automatically listening across newly added or switched IPv4 links.
  bool get isListeningOnAnyIpv4 {
    final secure = _secureServer;
    if (secure != null) return secure.address == InternetAddress.anyIPv4;
    final plain = _plainServer;
    if (plain != null) return plain.address == InternetAddress.anyIPv4;
    return false;
  }

  /// Starts listening for incoming transfers over TCP or TLS (`tlsContext != null`).
  Future<void> startReceiver({
    required String saveDirectory,
    required String deviceName,
    required Function(TransferModel) onUpdate,
    Future<bool> Function(
      String senderIp,
      String senderDeviceName,
      int fileCount,
      double totalSizeMB,
    )?
    onRequestAuth,
    required void Function() onDone,
    void Function()? onAuthDismissed,
    int port = AppConstants.transferPort,
    void Function(int boundPort)? onListening,
    Future<int?> Function()? freeBytesProvider,
    SecurityContext? tlsContext,
    DeviceIdentity? localIdentity,
    Future<bool> Function(TransferAuthRequest request)? onRequestAuthV2,
    Future<Map<String, dynamic>> Function(DirectControlRequest request)?
    onDirectControlRequest,
    int? Function()? directFrequencyProvider,
    Future<int?> Function()? resolveDirectFrequency,
    bool Function()? isPrivateDirectLinkProvider,
    bool Function(String peerIp)? isPrivateDirectLinkForPeer,
    void Function(int frequencyMhz)? onPeerReportedFrequency,
    bool Function()? isBusyProvider,
    int maxParallelStreams = 4,
    int resumeMinFileBytes = daphqResumeMinFileBytes,
    int resumeMinSavedBytes = daphqResumeMinSavedBytes,
    Duration resumeTtl = daphqResumeDefaultTtl,
  }) async {
    _isCancelled = false;
    _cancelReason = null;
    currentPhase = TransferPhase.idle;
    final Set<String> createdDirs = {};

    try {
      final bool hadOpenServer = _plainServer != null || _secureServer != null;
      await _closeServers();
      if (hadOpenServer) {
        await Future.delayed(const Duration(milliseconds: 200));
      }

      late final ({ServerSocket? plain, SecureServerSocket? secure}) bound;
      try {
        bound = await bindTransferServer(
          port: port,
          fallbackPorts: port == AppConstants.transferPort
              ? AppConstants.transferFallbackPorts
              : const <int>[],
          retryDelay: const Duration(seconds: 1),
          maxAttempts: 5,
          isCancelled: () => _isCancelled,
          tlsContext: tlsContext,
          onAttempt: (attempt, total) {
            onUpdate(
              TransferModel(
                status: 'Initializing Server (Attempt $attempt/$total)...',
                phase: TransferPhase.idle,
              ),
            );
          },
        );
      } catch (lastError) {
        if (!_isCancelled) {
          throw 'Could not bind server. Please check your network or Hotspot.\n\nTip: Try turning your Hotspot off and on again to reset the connection. (${lastError is SocketException ? lastError.message : lastError})';
        }
        return;
      }

      _plainServer = bound.plain;
      _secureServer = bound.secure;
      final int? boundPort = _secureServer?.port ?? _plainServer?.port;
      if ((_plainServer == null && _secureServer == null) || _isCancelled) {
        return;
      }

      onListening?.call(boundPort!);
      unawaited(
        TransferResumeStore.pruneExpired(
          saveDirectory,
          ttl: resumeTtl,
          isActivePartial: _activePartialPaths.contains,
        ),
      );
      currentPhase = TransferPhase.idle;
      onUpdate(TransferModel(status: '', phase: TransferPhase.idle));

      final Stream<Socket> rawAcceptStream = _secureServer ?? _plainServer!;
      final Stream<Socket> acceptStream = rawAcceptStream.handleError((_) {});
      await for (final Socket client in acceptStream) {
        unawaited(
          _dispatchAcceptedSocket(
            client: client,
            saveDirectory: saveDirectory,
            deviceName: deviceName,
            createdDirs: createdDirs,
            onUpdate: onUpdate,
            onRequestAuth: onRequestAuth,
            onRequestAuthV2: onRequestAuthV2,
            onDirectControlRequest: onDirectControlRequest,
            onAuthDismissed: onAuthDismissed,
            freeBytesProvider: freeBytesProvider,
            localIdentity: localIdentity,
            isTlsConnection: tlsContext != null,
            directFrequencyProvider: directFrequencyProvider,
            resolveDirectFrequency: resolveDirectFrequency,
            isPrivateDirectLinkProvider: isPrivateDirectLinkProvider,
            isPrivateDirectLinkForPeer: isPrivateDirectLinkForPeer,
            onPeerReportedFrequency: onPeerReportedFrequency,
            isBusyProvider: isBusyProvider,
            maxParallelStreams: maxParallelStreams,
            resumeMinFileBytes: resumeMinFileBytes,
            resumeMinSavedBytes: resumeMinSavedBytes,
            resumeTtl: resumeTtl,
          ),
        );
      }
    } on PathAccessException {
      currentPhase = TransferPhase.failed;
      onUpdate(
        TransferModel(
          status: 'Error: Permission Denied',
          phase: TransferPhase.failed,
        ),
      );
    } catch (e) {
      _handleOuterReceiverError(e, onUpdate);
    } finally {
      _activeAuthDismissCallback?.call();
      _activeAuthDismissCallback = null;
      _activeClient = null;
      _activeClientReader = null;
      _activeSink = null;
      _hasActiveTransfer = false;
      _activeTransferIsPrivateDirect = null;
      _isCancelled = false;
      onDone();
    }
  }

  /// Reverse-Connect mode: Windows receiver dials outbound TCP/TLS to an
  /// Android sender, avoiding Windows Defender Public inbound firewall blocks.
  Future<void> acceptReverseTransfer({
    required String senderIp,
    required int port,
    required String saveDirectory,
    required String deviceName,
    required Function(TransferModel) onUpdate,
    Future<bool> Function(
      String senderIp,
      String senderDeviceName,
      int fileCount,
      double totalSizeMB,
    )?
    onRequestAuth,
    Future<bool> Function(TransferAuthRequest request)? onRequestAuthV2,
    void Function()? onAuthDismissed,
    bool useTls = false,
    String? expectedSenderFingerprint,
    String? reverseAuthToken,
    DeviceIdentity? localIdentity,
    Future<int?> Function()? freeBytesProvider,
    int? directFrequencyMhz,
    bool isPrivateDirectLink = false,
    void Function(int frequencyMhz)? onPeerReportedFrequency,
    bool Function()? isAborted,
    Future<void>? abortSignal,
    bool Function()? isBusyProvider,
    int maxParallelStreams = 4,
    int resumeMinFileBytes = daphqResumeMinFileBytes,
    int resumeMinSavedBytes = daphqResumeMinSavedBytes,
    Duration resumeTtl = daphqResumeDefaultTtl,
    void Function()? onDone,
  }) async {
    if (_hasActiveTransfer ||
        _activeClient != null ||
        _activeSink != null ||
        (isAborted?.call() ?? false) ||
        (isBusyProvider?.call() ?? false)) {
      return;
    }
    _isCancelled = false;
    _cancelReason = null;
    _isActiveTransferCancelled = false;
    _activeTransferCancelReason = null;
    final Set<String> createdDirs = <String>{};

    Socket? controlSocket;
    BufferedSocketReader? reader;
    bool ownsActiveSlot = false;
    bool bailedBecauseBusy = false;
    bool abortedLocally = false;
    bool finished = false;
    bool isAbortedNow() =>
        _isCancelled ||
        _isActiveTransferCancelled ||
        abortedLocally ||
        (isAborted?.call() ?? false);

    if (abortSignal != null) {
      unawaited(
        abortSignal.then((_) {
          if (finished) return;
          abortedLocally = true;
          if (ownsActiveSlot) {
            if (currentPhase != TransferPhase.done) {
              cancelActiveTransfer(reason: 'Direct session closed');
            }
          } else {
            unawaited(reader?.cancel());
            try {
              controlSocket?.destroy();
            } catch (_) {}
          }
        }),
      );
    }

    try {
      String? pinnedSenderFp =
          (expectedSenderFingerprint != null &&
              expectedSenderFingerprint.trim().isNotEmpty)
          ? expectedSenderFingerprint.trim().toLowerCase()
          : null;

      const int maxConnectAttempts = 6;
      final DateTime connectDeadline = DateTime.now().add(
        const Duration(seconds: 8),
      );
      for (int attempt = 0; attempt < maxConnectAttempts; attempt++) {
        if (isAbortedNow()) return;
        if (isBusyProvider?.call() ?? false) {
          bailedBecauseBusy = true;
          return;
        }
        try {
          controlSocket = await connectTransferSocket(
            host: senderIp,
            port: port,
            useTls: useTls,
            timeout: const Duration(seconds: 6),
            expectedPeerFingerprint: pinnedSenderFp,
            onVerifyPeerFingerprint: (useTls && pinnedSenderFp == null)
                ? (actualFp) async {
                    pinnedSenderFp = actualFp.trim().toLowerCase();
                    return pinnedSenderFp!.isNotEmpty;
                  }
                : null,
          );
          break;
        } on HandshakeException {
          rethrow;
        } on TlsException {
          rethrow;
        } on SocketException {
          if (isBusyProvider?.call() ?? false) {
            bailedBecauseBusy = true;
            return;
          }
          if (attempt + 1 >= maxConnectAttempts ||
              DateTime.now().isAfter(connectDeadline) ||
              isAbortedNow()) {
            rethrow;
          }
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
      }
      if (controlSocket == null) return;

      if (isAbortedNow()) {
        controlSocket.destroy();
        return;
      }

      if (useTls &&
          pinnedSenderFp == null &&
          controlSocket is SecureSocket &&
          controlSocket.peerCertificate != null) {
        pinnedSenderFp = DeviceIdentityService.fingerprintFromCertificate(
          controlSocket.peerCertificate!,
        );
      }

      controlSocket.write(
        '${jsonEncode({
          'v': 2,
          'role': 'reverse_control',
          'dataAuth': true,
          if (reverseAuthToken != null && reverseAuthToken.isNotEmpty) 'reverseToken': reverseAuthToken,
          if (localIdentity != null) 'receiverPeerId': localIdentity.peerId,
          if (localIdentity != null) 'receiverFp': localIdentity.certFingerprint,
        })}\n',
      );
      await controlSocket.flush();

      reader = BufferedSocketReader(controlSocket);
      final headerResult = await reader.readJsonHeader(
        maxHeaderBytes: 32 * 1024 * 1024,
        timeout: const Duration(seconds: AppConstants.transferTimeoutSeconds),
      );
      if (headerResult == null || isAbortedNow()) {
        await reader.cancel();
        controlSocket.destroy();
        return;
      }

      if (_hasActiveTransfer ||
          _activeClient != null ||
          _activeSink != null ||
          (isBusyProvider?.call() ?? false)) {
        bailedBecauseBusy = true;
        await reader.cancel();
        await _sendRejectionAndClose(controlSocket, reason: 'BUSY');
        return;
      }

      ownsActiveSlot = true;
      _hasActiveTransfer = true;
      _activeClient = controlSocket;
      _activeClientReader = reader;
      _activeAuthDismissCallback = onAuthDismissed;

      await _handleTransferSession(
        client: controlSocket,
        reader: reader,
        metadata: headerResult.header,
        initialPayload: headerResult.initialPayload,
        saveDirectory: saveDirectory,
        deviceName: deviceName,
        createdDirs: createdDirs,
        onUpdate: onUpdate,
        onRequestAuth: onRequestAuth,
        onRequestAuthV2: onRequestAuthV2,
        onAuthDismissed: onAuthDismissed,
        freeBytesProvider: freeBytesProvider,
        localIdentity: localIdentity,
        isTlsConnection: useTls,
        directFrequencyProvider: directFrequencyMhz != null
            ? () => directFrequencyMhz
            : null,
        isPrivateDirectLinkProvider: () =>
            isPrivateDirectLink ||
            SmartLinkEvaluator.isPrivateDirectLinkIp(senderIp) ||
            (directFrequencyMhz != null && directFrequencyMhz > 0),
        onPeerReportedFrequency: onPeerReportedFrequency,
        maxParallelStreams: maxParallelStreams,
        resumeMinFileBytes: resumeMinFileBytes,
        resumeMinSavedBytes: resumeMinSavedBytes,
        resumeTtl: resumeTtl,
        reverseConnectTarget: (
          ip: senderIp,
          port: port,
          useTls: useTls,
          expectedFingerprint: pinnedSenderFp,
          reverseToken: reverseAuthToken,
        ),
      );
    } catch (e) {
      if (!bailedBecauseBusy && ownsActiveSlot) {
        _handleOuterReceiverError(e, onUpdate);
      }
    } finally {
      finished = true;
      if (ownsActiveSlot) {
        _activeAuthDismissCallback?.call();
        _activeAuthDismissCallback = null;
        _hasActiveTransfer = false;
        _activeTransferIsPrivateDirect = null;
        _activeClient = null;
        _activeClientReader = null;
        _activeSink = null;
      } else {
        try {
          await reader?.cancel();
        } catch (_) {}
        try {
          controlSocket?.destroy();
        } catch (_) {}
      }
      final bool concurrentTransferActive =
          !ownsActiveSlot &&
          (_hasActiveTransfer ||
              _activeClient != null ||
              _activeSink != null ||
              (isBusyProvider?.call() ?? false));
      if (!bailedBecauseBusy &&
          !concurrentTransferActive &&
          !abortedLocally &&
          !(isAborted?.call() ?? false)) {
        onDone?.call();
      }
    }
  }

  Future<void> _dispatchAcceptedSocket({
    required Socket client,
    required String saveDirectory,
    required String deviceName,
    required Set<String> createdDirs,
    required Function(TransferModel) onUpdate,
    required Future<bool> Function(String, String, int, double)? onRequestAuth,
    required Future<bool> Function(TransferAuthRequest)? onRequestAuthV2,
    required Future<Map<String, dynamic>> Function(DirectControlRequest)?
    onDirectControlRequest,
    required void Function()? onAuthDismissed,
    required Future<int?> Function()? freeBytesProvider,
    required DeviceIdentity? localIdentity,
    required bool isTlsConnection,
    int? Function()? directFrequencyProvider,
    Future<int?> Function()? resolveDirectFrequency,
    bool Function()? isPrivateDirectLinkProvider,
    bool Function(String peerIp)? isPrivateDirectLinkForPeer,
    void Function(int frequencyMhz)? onPeerReportedFrequency,
    bool Function()? isBusyProvider,
    required int maxParallelStreams,
    required int resumeMinFileBytes,
    required int resumeMinSavedBytes,
    required Duration resumeTtl,
  }) async {
    try {
      client.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    suppressUnhandledSocketDone(client);
    final reader = BufferedSocketReader(client);
    try {
      final headerResult = await reader.readJsonHeader(
        maxHeaderBytes: 32 * 1024 * 1024,
        timeout: const Duration(seconds: AppConstants.transferTimeoutSeconds),
      );
      if (headerResult == null) {
        client.destroy();
        return;
      }

      final Map<String, dynamic> header = headerResult.header;
      if (header['role'] == 'data') {
        final session = _activeV2Session;
        final String? sid = header['sessionId'] as String?;
        final bool ipAllowed =
            session?.expectedPeerIp == null ||
            session!.expectedPeerIp!.isEmpty ||
            client.remoteAddress.address == session.expectedPeerIp;
        final bool tokenAllowed =
            session?.expectedDataToken == null ||
            session!.expectedDataToken!.isEmpty ||
            header['dataToken'] == session.expectedDataToken;
        if (session == null ||
            sid != session.sessionId ||
            session.aborted ||
            !ipAllowed ||
            !tokenAllowed) {
          try {
            client.write(
              '${jsonEncode({'status': 'REJECTED', 'reason': 'INVALID_SESSION'})}\n',
            );
            await client.flush();
          } catch (_) {}
          client.destroy();
          return;
        }
        await session.runWorkerConnection(socket: client, reader: reader);
        return;
      }

      if (header['role'] == 'direct_control') {
        await _handleDirectControlSocket(
          client: client,
          reader: reader,
          header: header,
          localIdentity: localIdentity,
          isTlsConnection: isTlsConnection,
          onDirectControlRequest: onDirectControlRequest,
        );
        return;
      }

      if (_hasActiveTransfer ||
          _activeClient != null ||
          _activeSink != null ||
          (isBusyProvider?.call() ?? false)) {
        try {
          client.write(
            '${jsonEncode({'status': 'REJECTED', 'reason': 'BUSY'})}\n',
          );
          await client.flush();
          client.destroy();
        } catch (_) {}
        return;
      }

      _hasActiveTransfer = true;
      _activeClient = client;
      _activeClientReader = reader;
      _activeAuthDismissCallback = onAuthDismissed;
      _isActiveTransferCancelled = false;
      _activeTransferCancelReason = null;

      await _handleTransferSession(
        client: client,
        reader: reader,
        metadata: header,
        initialPayload: headerResult.initialPayload,
        saveDirectory: saveDirectory,
        deviceName: deviceName,
        createdDirs: createdDirs,
        onUpdate: onUpdate,
        onRequestAuth: onRequestAuth,
        onRequestAuthV2: onRequestAuthV2,
        onAuthDismissed: onAuthDismissed,
        freeBytesProvider: freeBytesProvider,
        localIdentity: localIdentity,
        isTlsConnection: isTlsConnection,
        directFrequencyProvider: directFrequencyProvider,
        resolveDirectFrequency: resolveDirectFrequency,
        isPrivateDirectLinkProvider: isPrivateDirectLinkProvider,
        isPrivateDirectLinkForPeer: isPrivateDirectLinkForPeer,
        onPeerReportedFrequency: onPeerReportedFrequency,
        maxParallelStreams: maxParallelStreams,
        resumeMinFileBytes: resumeMinFileBytes,
        resumeMinSavedBytes: resumeMinSavedBytes,
        resumeTtl: resumeTtl,
      );
    } on FormatException catch (e) {
      if (e.message == 'HEADER_TOO_LARGE') {
        try {
          client.write(
            '${jsonEncode({'status': 'REJECTED', 'reason': 'HEADER_TOO_LARGE'})}\n',
          );
          await client.flush();
          client.destroy();
        } catch (_) {}
        currentPhase = TransferPhase.idle;
        onUpdate(TransferModel(status: '', phase: TransferPhase.idle));
      } else {
        client.destroy();
      }
    } catch (_) {
      client.destroy();
    }
  }

  Future<void> _handleDirectControlSocket({
    required Socket client,
    required BufferedSocketReader reader,
    required Map<String, dynamic> header,
    required DeviceIdentity? localIdentity,
    required bool isTlsConnection,
    required Future<Map<String, dynamic>> Function(DirectControlRequest)?
    onDirectControlRequest,
  }) async {
    Future<void> writeJsonAndClose(Map<String, dynamic> body) async {
      try {
        client.write('${jsonEncode(body)}\n');
        await client.flush();
      } catch (_) {}
      try {
        await reader.cancel();
      } catch (_) {}
      client.destroy();
    }

    final String requestId = (header['requestId'] as String?) ?? '';
    final String action = (header['action'] as String?) ?? '';
    final String? senderPeerId = (header['peerId'] as String?)
        ?.trim()
        .toLowerCase();
    final String? senderFp = (header['senderFp'] as String?)
        ?.trim()
        .toLowerCase();
    final String? senderCertPem = header['senderCertPem'] as String?;
    final String? senderProof = header['senderProof'] as String?;
    final String senderDeviceName =
        ((header['peerName'] as String?)?.trim().isNotEmpty ?? false)
        ? (header['peerName'] as String).trim()
        : 'Unknown Device';

    final bool verified =
        isTlsConnection &&
        localIdentity != null &&
        DeviceIdentityService.verifySignedPeerProof(
          sessionOrRequestId: requestId,
          senderPeerId: senderPeerId,
          senderFp: senderFp,
          senderCertPem: senderCertPem,
          senderProof: senderProof,
          serverFpForProof: localIdentity.certFingerprint.trim().toLowerCase(),
        );

    if (!verified || requestId.isEmpty || action.isEmpty) {
      await writeJsonAndClose({'ok': false, 'error': 'unverifiedSender'});
      return;
    }

    if (onDirectControlRequest == null) {
      await writeJsonAndClose({'ok': false, 'error': 'unsupported'});
      return;
    }

    if ((_hasActiveTransfer || _activeClient != null || _activeSink != null) &&
        action != 'teardown' &&
        action != 'joinFailed') {
      await writeJsonAndClose({'ok': false, 'error': 'busy'});
      return;
    }

    final req = DirectControlRequest(
      requestId: requestId,
      senderIp: client.remoteAddress.address,
      senderPeerId: senderPeerId!,
      senderDeviceName: senderDeviceName,
      senderFingerprint: senderFp,
      action: action,
      ssid: header['ssid'] as String?,
      psk: header['psk'] as String?,
      hostIp: header['hostIp'] as String?,
      port: (header['port'] as num?)?.toInt() ?? 62004,
      useReverseConnect: header['reverseConnect'] == true,
      frequencyMhz: (header['frequencyMhz'] as num?)?.toInt(),
      reverseToken: header['reverseToken'] as String?,
      targetRequestId: header['targetRequestId'] as String?,
      senderCanHost5g: header['senderCanHost5g'] as bool?,
      isIdentityVerified: true,
    );

    try {
      final response = await onDirectControlRequest(req);
      await writeJsonAndClose(response);
    } catch (e) {
      await writeJsonAndClose({'ok': false, 'error': e.toString()});
    }
  }

  Future<void> _handleTransferSession({
    required Socket client,
    required BufferedSocketReader reader,
    required Map<String, dynamic> metadata,
    required Uint8List initialPayload,
    required String saveDirectory,
    required String deviceName,
    required Set<String> createdDirs,
    required Function(TransferModel) onUpdate,
    required Future<bool> Function(String, String, int, double)? onRequestAuth,
    required Future<bool> Function(TransferAuthRequest)? onRequestAuthV2,
    required void Function()? onAuthDismissed,
    required Future<int?> Function()? freeBytesProvider,
    required DeviceIdentity? localIdentity,
    required bool isTlsConnection,
    int? Function()? directFrequencyProvider,
    Future<int?> Function()? resolveDirectFrequency,
    bool Function()? isPrivateDirectLinkProvider,
    bool Function(String peerIp)? isPrivateDirectLinkForPeer,
    void Function(int frequencyMhz)? onPeerReportedFrequency,
    required int maxParallelStreams,
    required int resumeMinFileBytes,
    required int resumeMinSavedBytes,
    required Duration resumeTtl,
    ({
      String ip,
      int port,
      bool useTls,
      String? expectedFingerprint,
      String? reverseToken,
    })?
    reverseConnectTarget,
  }) async {
    int totalExpectedBytes = 0;
    int received = 0;
    int totalResumedBytes = 0;
    bool explicitRemoteCancel = false;
    final Completer<void> remoteCancelCompleter = Completer<void>();
    String? originalName;
    final Stopwatch stopwatch = Stopwatch();
    ParallelReceiveSession? v2Session;

    final List<Future<void>> closeFutures = [];
    try {
      lastReceivedMetadata = metadata;
      originalName = metadata['fileName']?.toString();
      _currentSenderDeviceName =
          metadata['senderDeviceName']?.toString() ?? 'the other device';
      final String expectedControlPeerIp = client.remoteAddress.address;
      final bool isPrivateDirectLink =
          SmartLinkEvaluator.isPrivateDirectLinkIp(expectedControlPeerIp) ||
          (isPrivateDirectLinkForPeer?.call(expectedControlPeerIp) ?? false) ||
          (isPrivateDirectLinkProvider?.call() ?? false);
      _activeTransferIsPrivateDirect = isPrivateDirectLink;

      final rawFiles = metadata['files'];
      final rawEmptyDirs = metadata['emptyDirs'];
      final List<String> emptyDirsInput = <String>[];
      if (rawEmptyDirs != null) {
        if (rawEmptyDirs is! List) {
          throw 'Invalid emptyDirs entry in transfer metadata.';
        }
        for (final dirEntry in rawEmptyDirs) {
          if (dirEntry is! String || dirEntry.trim().isEmpty) {
            throw 'Invalid emptyDirs entry in transfer metadata.';
          }
          emptyDirsInput.add(dirEntry);
        }
      }
      if (rawFiles is! List || (rawFiles.isEmpty && emptyDirsInput.isEmpty)) {
        throw 'No valid files in transfer metadata.';
      }
      totalExpectedBytes = 0;
      for (final entry in rawFiles) {
        if (entry is! Map ||
            entry['path'] is! String ||
            entry['size'] is! int ||
            (entry['size'] as int) < 0) {
          throw 'Invalid file entry in transfer metadata.';
        }
        totalExpectedBytes += entry['size'] as int;
      }
      final double totalSizeMB = totalExpectedBytes / 1024 / 1024;

      final Future<int?> freeSpaceBytesFuture = freeBytesProvider != null
          ? freeBytesProvider().catchError((_) => null)
          : getStorageSpace(lowOnSpaceThreshold: 0, fractionDigits: 1)
                .timeout(const Duration(milliseconds: 1500))
                .then<int?>((val) => val.free)
                .catchError((_) => null);

      currentPhase = TransferPhase.waitingAuth;
      final String? senderPeerId = (metadata['senderPeerId'] as String?)
          ?.trim()
          .toLowerCase();
      final String? senderFp = (metadata['senderFp'] as String?)
          ?.trim()
          .toLowerCase();
      final String? senderCertPem = metadata['senderCertPem'] as String?;
      final String? senderProof = metadata['senderProof'] as String?;

      bool isIdentityVerified = false;
      if (isTlsConnection && senderFp != null && senderFp.length == 64) {
        String? reverseTlsFp;
        if (reverseConnectTarget != null &&
            client is SecureSocket &&
            client.peerCertificate != null) {
          reverseTlsFp = DeviceIdentityService.fingerprintFromCertificate(
            client.peerCertificate!,
          );
        }
        final String? serverFpForProof = reverseConnectTarget != null
            ? (reverseTlsFp ??
                  reverseConnectTarget.expectedFingerprint
                      ?.trim()
                      .toLowerCase())
            : localIdentity?.certFingerprint.trim().toLowerCase();

        final bool proofOk = DeviceIdentityService.verifySignedPeerProof(
          sessionOrRequestId: (metadata['sessionId'] as String?) ?? '',
          senderPeerId: senderPeerId,
          senderFp: senderFp,
          senderCertPem: senderCertPem,
          senderProof: senderProof,
          serverFpForProof: serverFpForProof,
        );

        if (reverseConnectTarget != null) {
          final bool matchesReverseTls =
              reverseTlsFp != null && reverseTlsFp == senderFp;
          isIdentityVerified =
              matchesReverseTls && (senderProof == null || proofOk);
        } else {
          isIdentityVerified = proofOk;
        }
      }

      final bool isAccepted =
          await (onRequestAuthV2 != null
                  ? onRequestAuthV2(
                      TransferAuthRequest(
                        senderIp: client.remoteAddress.address,
                        senderDeviceName:
                            _currentSenderDeviceName ?? 'Unknown Device',
                        fileCount: rawFiles.isNotEmpty
                            ? rawFiles.length
                            : emptyDirsInput.length,
                        totalSizeMB: totalSizeMB,
                        senderPeerId: senderPeerId,
                        senderFingerprint: senderFp,
                        isTls: isTlsConnection,
                        isReverseConnect: reverseConnectTarget != null,
                        isIdentityVerified: isIdentityVerified,
                      ),
                    )
                  : (onRequestAuth != null
                        ? onRequestAuth(
                            client.remoteAddress.address,
                            _currentSenderDeviceName ?? 'Unknown Device',
                            rawFiles.isNotEmpty
                                ? rawFiles.length
                                : emptyDirsInput.length,
                            totalSizeMB,
                          )
                        : Future<bool>.value(false)))
              .timeout(
                const Duration(minutes: AppConstants.authTimeoutMinutes),
                onTimeout: () {
                  onAuthDismissed?.call();
                  return false;
                },
              );

      if (!isAccepted || _isCancelled || _isActiveTransferCancelled) {
        await _sendRejectionAndClose(client, backgroundLinger: true);
        currentPhase = TransferPhase.idle;
        onUpdate(
          TransferModel(status: 'Transfer Rejected', phase: TransferPhase.idle),
        );
        return;
      }

      currentPhase = TransferPhase.receiving;
      onUpdate(
        TransferModel(
          status: 'Connecting & Starting...',
          totalSize: totalSizeMB,
          progress: 0.0,
          fileName: originalName ?? '',
          phase: TransferPhase.receiving,
        ),
      );

      final int requestedVersion = (metadata['v'] as num?)?.toInt() ?? 1;
      final int requestedStreams = ((metadata['streams'] as num?)?.toInt() ?? 1)
          .clamp(1, 4);
      final String? sessionId = metadata['sessionId'] as String?;
      final int acceptedStreams =
          (requestedVersion >= 2 &&
              requestedStreams > 1 &&
              sessionId != null &&
              totalExpectedBytes > 0)
          ? requestedStreams.clamp(1, maxParallelStreams)
          : 1;

      late final Set<String> resumedDirRoots;
      try {
        resumedDirRoots = ReceivePathPlanner.prepareTargetPaths(
          saveDirectory,
          metadata,
          allowResume: acceptedStreams > 1,
          resumeTtl: resumeTtl,
        );
      } catch (_) {
        await _sendRejectionAndClose(
          client,
          reason: 'INVALID_PATH',
          backgroundLinger: true,
        );
        rethrow;
      }

      final Map<int, int> resumeOffsets = <int, int>{};
      final Set<int> alreadyFinalizedIndices = <int>{};
      if (acceptedStreams > 1 && sessionId != null) {
        totalResumedBytes = await _discoverResumeOffsets(
          rawFiles: rawFiles,
          saveDirectory: saveDirectory,
          resumedDirRoots: resumedDirRoots,
          resumeMinFileBytes: resumeMinFileBytes,
          resumeTtl: resumeTtl,
          resumeOffsets: resumeOffsets,
          alreadyFinalizedIndices: alreadyFinalizedIndices,
        );
      }
      received = totalResumedBytes;

      try {
        final int? freeBytes = await freeSpaceBytesFuture;
        final int remainingBytesNeeded =
            (totalExpectedBytes - totalResumedBytes).clamp(
              0,
              totalExpectedBytes,
            );
        if (freeBytes != null && freeBytes < remainingBytesNeeded) {
          await _sendRejectionAndClose(
            client,
            reason: 'OUT_OF_SPACE',
            backgroundLinger: true,
          );
          currentPhase = TransferPhase.failed;
          final freeMb = (freeBytes / 1024 / 1024).toStringAsFixed(1);
          final needMb = (remainingBytesNeeded / 1024 / 1024).toStringAsFixed(
            1,
          );
          onUpdate(
            TransferModel(
              status:
                  'Not enough space (need $needMb MB, $freeMb MB available).',
              phase: TransferPhase.failed,
            ),
          );
          return;
        }
      } catch (_) {}

      final speedTracker = TransferSpeedTracker();

      if (isPrivateDirectLink) {
        final int? metaFreqMhz = (metadata['freqMhz'] as num?)?.toInt();
        if (metaFreqMhz != null && metaFreqMhz > 0) {
          onPeerReportedFrequency?.call(metaFreqMhz);
        }
      }

      String? readyDataToken;
      if (acceptedStreams > 1 && sessionId != null) {
        final bool allowPlainFastDataPort =
            !isTlsConnection || isPrivateDirectLink;
        if (reverseConnectTarget == null &&
            isTlsConnection &&
            metadata['dataAuth'] == true) {
          readyDataToken = generateTransferSessionId();
        }
        v2Session = await _buildV2Session(
          sessionId: sessionId,
          expectedControlPeerIp: expectedControlPeerIp,
          readyDataToken: readyDataToken,
          acceptedStreams: acceptedStreams,
          rawFiles: rawFiles,
          saveDirectory: saveDirectory,
          createdDirs: createdDirs,
          totalExpectedBytes: totalExpectedBytes,
          totalSizeMB: totalSizeMB,
          totalResumedBytes: totalResumedBytes,
          resumeOffsets: resumeOffsets,
          alreadyFinalizedIndices: alreadyFinalizedIndices,
          resumeMinFileBytes: resumeMinFileBytes,
          resumeMinSavedBytes: resumeMinSavedBytes,
          allowPlainFastDataPort:
              reverseConnectTarget == null && allowPlainFastDataPort,
          speedTracker: speedTracker,
          onBytesReceived: (deltaBytes) => received += deltaBytes,
          onUpdate: onUpdate,
          receivedBytesProvider: () => received,
        );
        _activeV2Session = v2Session;
      }

      String? receiverProof;
      if (localIdentity != null &&
          reverseConnectTarget != null &&
          isTlsConnection &&
          requestedVersion >= 2) {
        final serverFpForReady =
            reverseConnectTarget.expectedFingerprint?.trim().toLowerCase() ??
            '';
        if (serverFpForReady.length == 64) {
          final proofMsg = DeviceIdentityService.buildAuthProofMessage(
            sessionId: sessionId ?? 'v2',
            senderPeerId: localIdentity.peerId,
            senderFingerprint: localIdentity.certFingerprint,
            serverFingerprint: serverFpForReady,
          );
          receiverProof = DeviceIdentityService.signAuthProof(
            privateKeyPem: localIdentity.privateKeyPem,
            message: proofMsg,
          );
        }
      }

      int? readyFreqMhz;
      if (isPrivateDirectLink) {
        readyFreqMhz = directFrequencyProvider?.call();
        if ((readyFreqMhz == null || readyFreqMhz <= 0) &&
            resolveDirectFrequency != null) {
          try {
            readyFreqMhz = await resolveDirectFrequency();
          } catch (_) {}
        }
      }
      if (_isCancelled || _isActiveTransferCancelled) {
        throw _activeTransferCancelReason ??
            _cancelReason ??
            'Transfer Cancelled';
      }
      final int? readyFastDataPort = v2Session?.fastDataServer?.port;
      final Map<String, int>? readyResumeOffsets = resumeOffsets.isEmpty
          ? null
          : <String, int>{
              for (final e in resumeOffsets.entries) e.key.toString(): e.value,
            };
      try {
        client.write(
          '${jsonEncode({
            's': 'r',
            if (requestedVersion >= 2) 'v': 2,
            if (requestedVersion >= 2) 'streams': acceptedStreams,
            if (readyFastDataPort != null && readyFastDataPort > 0) 'dataPort': readyFastDataPort,
            if (readyDataToken != null && readyDataToken.isNotEmpty) 'dataToken': readyDataToken,
            'resumeOffsets': ?readyResumeOffsets,
            if (readyFreqMhz != null && readyFreqMhz > 0) 'freqMhz': readyFreqMhz,
            if (requestedVersion >= 2 && localIdentity != null) 'receiverPeerId': localIdentity.peerId,
            if (requestedVersion >= 2 && localIdentity != null) 'receiverFp': localIdentity.certFingerprint,
            if (receiverProof != null && localIdentity != null) 'receiverCertPem': localIdentity.certificatePem,
            'receiverProof': ?receiverProof,
          })}\n',
        );
        await client.flush();
        stopwatch.start();
        if (totalResumedBytes > 0) {
          onUpdate(
            TransferModel(
              transferred: received / 1024 / 1024,
              totalSize: totalSizeMB,
              progress: totalExpectedBytes > 0
                  ? received / totalExpectedBytes
                  : 0.0,
              fileName: originalName ?? '',
              status: 'Receiving files...',
              phase: TransferPhase.receiving,
            ),
          );
        }
      } catch (_) {
        throw 'Sender disconnected before starting.';
      }

      if (v2Session != null) {
        await _executeV2Receive(
          client: client,
          reader: reader,
          activeV2: v2Session,
          sessionId: sessionId!,
          metadata: metadata,
          rawFiles: rawFiles,
          acceptedStreams: acceptedStreams,
          saveDirectory: saveDirectory,
          createdDirs: createdDirs,
          closeFutures: closeFutures,
          totalSizeMB: totalSizeMB,
          originalName: originalName,
          reverseConnectTarget: reverseConnectTarget,
          isPrivateDirectLinkProvider: isPrivateDirectLinkProvider,
          onRemoteCancel: () {
            explicitRemoteCancel = true;
            if (!remoteCancelCompleter.isCompleted) {
              remoteCancelCompleter.complete();
            }
          },
          isExplicitRemoteCancel: () => explicitRemoteCancel,
          receivedBytesProvider: () => received,
          onUpdate: onUpdate,
        );
      } else {
        await SingleStreamReceiver.receive(
          reader: reader,
          initialPayload: initialPayload,
          rawFiles: rawFiles,
          totalExpectedBytes: totalExpectedBytes,
          saveDirectory: saveDirectory,
          createdDirs: createdDirs,
          closeFutures: closeFutures,
          activePartialPaths: _activePartialPaths,
          isCancelled: () => _isCancelled || _isActiveTransferCancelled,
          cancelMessage: () =>
              _activeTransferCancelReason ??
              _cancelReason ??
              'Transfer Cancelled',
          senderLabel: _currentSenderDeviceName ?? 'the other device',
          setActiveSink: (sink) => _activeSink = sink,
          setActivePartialPath: (path) => _activePartialPath = path,
          clearActivePartialPathIfSame: (partialPath) {
            if (identical(_activePartialPath, partialPath)) {
              _activePartialPath = null;
            }
          },
          onBytesReceived: (deltaBytes, fileName) {
            received += deltaBytes;
            speedTracker.recordBytes(deltaBytes, fileName, (speed, name) {
              onUpdate(
                TransferModel(
                  speed: speed,
                  transferred: received / 1024 / 1024,
                  fileName: name,
                  status: 'Receiving Data...',
                  totalSize: totalSizeMB,
                  progress: totalExpectedBytes > 0
                      ? received / totalExpectedBytes
                      : 0.0,
                  phase: TransferPhase.receiving,
                ),
              );
            });
          },
          onFinalizing: () {
            currentPhase = TransferPhase.finalizing;
            onUpdate(
              TransferModel(
                status: 'Finishing up...',
                transferred: received / 1024 / 1024,
                totalSize: totalSizeMB,
                progress: 1.0,
                fileName: originalName ?? '',
                phase: TransferPhase.finalizing,
              ),
            );
          },
        );
      }

      // Materialize empty subdirectories only after all payload data succeeds.
      final finalizedEmptyDirs = metadata['emptyDirs'];
      if (!_isCancelled &&
          !_isActiveTransferCancelled &&
          finalizedEmptyDirs is List &&
          finalizedEmptyDirs.isNotEmpty) {
        for (final dirEntry in finalizedEmptyDirs) {
          if (_isCancelled || _isActiveTransferCancelled) {
            throw _activeTransferCancelReason ??
                _cancelReason ??
                'Transfer Cancelled';
          }
          if (dirEntry is! String) continue;
          final dirPath = ReceivePathPlanner.resolveContainmentCheckedPath(
            saveDirectory,
            dirEntry,
          );
          if (!createdDirs.contains(dirPath) &&
              !FileSystemEntity.isFileSync(dirPath)) {
            await Directory(dirPath).create(recursive: true);
            createdDirs.add(dirPath);
          }
        }
      }

      if (_isCancelled || _isActiveTransferCancelled) {
        throw _activeTransferCancelReason ??
            _cancelReason ??
            'Transfer Cancelled';
      }

      if (identical(_activeClient, client)) _activeClient = null;
      if (identical(_activeClientReader, reader)) _activeClientReader = null;
      await _sendFinalAckAndClose(client, reader);

      stopwatch.stop();
      final double finalMB = received / 1024 / 1024;
      final double newlyReceivedMB =
          ((received - totalResumedBytes).clamp(0, received)) / 1024 / 1024;
      final double elapsedSec = stopwatch.elapsedMilliseconds / 1000.0;
      final double avgSpeed = elapsedSec > 0.001
          ? (newlyReceivedMB / elapsedSec)
          : 0.0;
      currentPhase = TransferPhase.done;

      onUpdate(
        TransferModel(
          status: 'Transfer Complete!',
          transferred: finalMB,
          totalSize: finalMB,
          progress: 1.0,
          avgSpeed: avgSpeed.toStringAsFixed(2),
          totalTime: elapsedSec.toStringAsFixed(1),
          fileName: originalName ?? 'Multiple Items',
          phase: TransferPhase.done,
        ),
      );
    } on PathAccessException {
      currentPhase = TransferPhase.failed;
      onUpdate(
        TransferModel(
          status: 'Error: Permission Denied',
          totalSize: totalExpectedBytes / 1024 / 1024,
          fileName: originalName ?? '',
          phase: TransferPhase.failed,
        ),
      );
    } catch (e) {
      if (v2Session != null && !v2Session.completedCleanly) {
        if (!_isCancelled &&
            !_isActiveTransferCancelled &&
            !explicitRemoteCancel &&
            e is SocketException) {
          try {
            await remoteCancelCompleter.future.timeout(
              const Duration(milliseconds: 60),
            );
          } catch (_) {}
        }
        final bool isNetworkDrop =
            e is SocketException ||
            e is TimeoutException ||
            e == 'Sender disconnected before starting.';
        final bool retainForResume =
            !_isCancelled &&
            !_isActiveTransferCancelled &&
            !explicitRemoteCancel &&
            isNetworkDrop;
        await v2Session.abort(retainForResume: retainForResume);
      }

      _emitSessionError(
        error: e,
        explicitRemoteCancel: explicitRemoteCancel,
        received: received,
        totalExpectedBytes: totalExpectedBytes,
        originalName: originalName,
        onUpdate: onUpdate,
      );
    } finally {
      try {
        onAuthDismissed?.call();
        if (_activeSink != null) {
          try {
            await _activeSink!.close();
          } catch (_) {}
          _activeSink = null;
        }
        if (v2Session != null && !v2Session.completedCleanly) {
          if (!v2Session.aborted) {
            await v2Session.abort(retainForResume: false);
          } else {
            await v2Session.abort(
              retainForResume:
                  !_isCancelled &&
                  !_isActiveTransferCancelled &&
                  !explicitRemoteCancel,
            );
          }
        }
        if (closeFutures.isNotEmpty) {
          await Future.wait(closeFutures.map((f) => f.catchError((_) {})));
          closeFutures.clear();
        }
        for (final partial in _activePartialPaths.toList()) {
          await SingleStreamReceiver.safeDeleteFileAsync(partial);
        }
        _activePartialPaths.clear();
        if (_activePartialPath != null) {
          await SingleStreamReceiver.safeDeleteFileAsync(_activePartialPath!);
          _activePartialPath = null;
        }
        if (!identical(_closingFinalAckReader, reader)) {
          await reader.cancel();
        }
      } catch (_) {}
      if (identical(_activeV2Session, v2Session)) {
        _activeV2Session = null;
      }
      _activeAuthDismissCallback = null;
      _activeClient = null;
      _activeClientReader = null;
      _activeSink = null;
      _hasActiveTransfer = false;
      _activeTransferIsPrivateDirect = null;
      try {
        await waitForPendingRejection();
        if (!identical(_closingRejectionSocket, client) &&
            !identical(_closingFinalAckSocket, client)) {
          client.destroy();
        }
      } catch (_) {}
    }
  }

  Future<int> _discoverResumeOffsets({
    required List<dynamic> rawFiles,
    required String saveDirectory,
    required Set<String> resumedDirRoots,
    required int resumeMinFileBytes,
    required Duration resumeTtl,
    required Map<int, int> resumeOffsets,
    required Set<int> alreadyFinalizedIndices,
  }) async {
    int totalResumedBytes = 0;
    for (var i = 0; i < rawFiles.length; i++) {
      final fileMeta = rawFiles[i];
      final int targetSize = fileMeta['size'] as int;
      final String? fp = fileMeta['fp'] as String?;
      if (fp == null ||
          fp.isEmpty ||
          targetSize <= 0 ||
          targetSize < resumeMinFileBytes) {
        continue;
      }
      final String relPath = fileMeta['path'] as String;
      final String savePath = ReceivePathPlanner.resolveContainmentCheckedPath(
        saveDirectory,
        relPath,
      );
      final segments = p.posix.split(relPath);
      final bool inResumedRoot =
          segments.length > 1 && resumedDirRoots.contains(segments.first);
      if (inResumedRoot) {
        final existingTarget = File(savePath);
        if (await existingTarget.exists()) {
          try {
            if (await existingTarget.length() == targetSize) {
              final existingFp =
                  await TransferResumeStore.computeFastFileFingerprint(
                    savePath,
                    targetSize,
                  );
              if (existingFp == fp) {
                resumeOffsets[i] = targetSize;
                alreadyFinalizedIndices.add(i);
                totalResumedBytes += targetSize;
                continue;
              }
            }
          } catch (_) {}
        }
      }

      final String partialPath = '$savePath.daphq-partial';
      final int verifiedOffset =
          await TransferResumeStore.readValidResumeOffset(
            partialPath: partialPath,
            expectedFingerprint: fp,
            expectedTargetSize: targetSize,
            ttl: resumeTtl,
          );
      if (verifiedOffset > 0 && verifiedOffset < targetSize) {
        resumeOffsets[i] = verifiedOffset;
        totalResumedBytes += verifiedOffset;
      }
    }
    return totalResumedBytes;
  }

  Future<ParallelReceiveSession> _buildV2Session({
    required String sessionId,
    required String expectedControlPeerIp,
    required String? readyDataToken,
    required int acceptedStreams,
    required List<dynamic> rawFiles,
    required String saveDirectory,
    required Set<String> createdDirs,
    required int totalExpectedBytes,
    required double totalSizeMB,
    required int totalResumedBytes,
    required Map<int, int> resumeOffsets,
    required Set<int> alreadyFinalizedIndices,
    required int resumeMinFileBytes,
    required int resumeMinSavedBytes,
    required bool allowPlainFastDataPort,
    required TransferSpeedTracker speedTracker,
    required void Function(int deltaBytes) onBytesReceived,
    required int Function() receivedBytesProvider,
    required Function(TransferModel) onUpdate,
  }) async {
    final Map<String, Future<void>> dirCreateFutures = <String, Future<void>>{};
    Future<void> ensureV2ParentDir(String dirPath) async {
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
    final bool isDesktop =
        Platform.isWindows || Platform.isLinux || Platform.isMacOS;
    final watermarks = TransferTuningProfile.resolveReceiverWatermarks(
      totalExpectedBytes: totalExpectedBytes,
      nonEmptyFileCount: nonEmptyFileCount,
      isDesktop: isDesktop,
    );
    final bufferPool = ReceiverPayloadBufferPool(
      maxPooledBytes: watermarks.maxPendingWriteBytes,
    );

    late ParallelReceiveSession session;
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
          onPartialCreated: _activePartialPaths.add,
          onPartialFinalized: _activePartialPaths.remove,
          ensureParentDir: ensureV2ParentDir,
          onBytesWritten: (bytes) => session.releaseWriteBudget(bytes),
          onPayloadConsumed: bufferPool.release,
          onPumpStarted: () => session.onPumpStarted(),
          onPumpFinished: () => session.onPumpFinished(),
          shouldFallbackOutOfOrder: () => session.shouldFallbackOutOfOrder,
          onWriteError: (err) => session.notifyWriteError(err),
        ),
      );
    }

    session = ParallelReceiveSession(
      sessionId: sessionId,
      expectedPeerIp: expectedControlPeerIp,
      expectedDataToken: readyDataToken,
      expectedStreams: acceptedStreams,
      fileTargets: targets,
      totalExpectedBytes: totalExpectedBytes,
      watermarks: watermarks,
      bufferPool: bufferPool,
      chunkTimeout: const Duration(
        seconds: AppConstants.payloadChunkTimeoutSeconds,
      ),
      isCancelled: () => _isCancelled || _isActiveTransferCancelled,
      initialReceivedBytes: totalResumedBytes,
      onProgress: (deltaBytes, activeFileName) {
        if (_isCancelled || _isActiveTransferCancelled) return;
        onBytesReceived(deltaBytes);
        final currentReceived = receivedBytesProvider();
        speedTracker.recordBytes(deltaBytes, activeFileName, (speed, name) {
          onUpdate(
            TransferModel(
              speed: speed,
              transferred: currentReceived / 1024 / 1024,
              fileName: name,
              status: 'Receiving files...',
              totalSize: totalSizeMB,
              progress: totalExpectedBytes > 0
                  ? currentReceived / totalExpectedBytes
                  : 0.0,
              phase: TransferPhase.receiving,
            ),
          );
        });
      },
    );

    if (allowPlainFastDataPort) {
      try {
        final fastSrv = await ServerSocket.bind(
          InternetAddress.anyIPv4,
          0,
          shared: true,
        );
        session.fastDataServer = fastSrv;
        session.fastDataSub = fastSrv.listen(
          (Socket dataClient) {
            if (dataClient.remoteAddress.address != expectedControlPeerIp) {
              dataClient.destroy();
              return;
            }
            unawaited(() async {
              final dataReader = BufferedSocketReader(
                dataClient,
                highWaterMarkBytes: watermarks.readerHighWaterMarkBytes,
                lowWaterMarkBytes: watermarks.readerLowWaterMarkBytes,
              );
              try {
                final headerResult = await dataReader.readJsonHeader(
                  maxHeaderBytes: 64 * 1024,
                  timeout: const Duration(
                    seconds: AppConstants.transferTimeoutSeconds,
                  ),
                );
                if (headerResult == null) {
                  await dataReader.cancel();
                  dataClient.destroy();
                  return;
                }
                final Map<String, dynamic> hdr = headerResult.header;
                final bool tokenOk =
                    readyDataToken == null ||
                    hdr['dataToken'] == readyDataToken;
                if (hdr['role'] != 'data' ||
                    hdr['sessionId'] != session.sessionId ||
                    !tokenOk ||
                    session.aborted) {
                  try {
                    dataClient.write(
                      '${jsonEncode({'status': 'REJECTED', 'reason': 'INVALID_SESSION'})}\n',
                    );
                    await dataClient.flush();
                  } catch (_) {}
                  await dataReader.cancel();
                  dataClient.destroy();
                  return;
                }
                await session.runWorkerConnection(
                  socket: dataClient,
                  reader: dataReader,
                );
              } catch (_) {
                await dataReader.cancel();
                dataClient.destroy();
              }
            }());
          },
          onError: (_) {},
          cancelOnError: false,
        );
      } catch (_) {}
    }

    return session;
  }

  Future<void> _executeV2Receive({
    required Socket client,
    required BufferedSocketReader reader,
    required ParallelReceiveSession activeV2,
    required String sessionId,
    required Map<String, dynamic> metadata,
    required List<dynamic> rawFiles,
    required int acceptedStreams,
    required String saveDirectory,
    required Set<String> createdDirs,
    required List<Future<void>> closeFutures,
    required double totalSizeMB,
    required String? originalName,
    required ({
      String ip,
      int port,
      bool useTls,
      String? expectedFingerprint,
      String? reverseToken,
    })?
    reverseConnectTarget,
    required bool Function()? isPrivateDirectLinkProvider,
    required void Function() onRemoteCancel,
    required bool Function() isExplicitRemoteCancel,
    required int Function() receivedBytesProvider,
    required Function(TransferModel) onUpdate,
  }) async {
    int lastKeepaliveTick = activeV2.progressTick;
    final Timer keepaliveTimer = Timer.periodic(const Duration(seconds: 5), (
      _,
    ) {
      if (_isCancelled || _isActiveTransferCancelled || activeV2.aborted) {
        return;
      }
      final currentTick = activeV2.progressTick;
      if (currentTick == lastKeepaliveTick) return;
      lastKeepaliveTick = currentTick;
      try {
        client.write('{"s":"k"}\n');
      } catch (_) {}
    });

    try {
      if (reverseConnectTarget != null) {
        final int? fastDataPort = (metadata['dataPort'] as num?)?.toInt();
        final String? metaDataToken = (metadata['dataToken'] as String?)
            ?.trim();
        final bool isPrivateReverseTarget =
            !reverseConnectTarget.useTls ||
            SmartLinkEvaluator.isPrivateDirectLinkIp(reverseConnectTarget.ip) ||
            (isPrivateDirectLinkProvider?.call() ?? false);
        final bool useFastRawData =
            isPrivateReverseTarget && fastDataPort != null && fastDataPort > 0;
        if (!useFastRawData &&
            reverseConnectTarget.useTls &&
            (reverseConnectTarget.expectedFingerprint == null ||
                reverseConnectTarget.expectedFingerprint!.isEmpty)) {
          throw const HandshakeException(
            'Reverse data workers require a pinned sender certificate',
          );
        }
        for (var w = 0; w < acceptedStreams; w++) {
          final workerIdx = w;
          unawaited(() async {
            Socket? workerSocket;
            try {
              workerSocket = await connectFastDataWithTlsFallback(
                host: reverseConnectTarget.ip,
                primaryPort: reverseConnectTarget.port,
                useTls: reverseConnectTarget.useTls,
                timeout: const Duration(seconds: 15),
                expectedPeerFingerprint:
                    reverseConnectTarget.expectedFingerprint,
                fastDataPort: useFastRawData ? fastDataPort : null,
                isAborted: () =>
                    activeV2.aborted ||
                    _isCancelled ||
                    _isActiveTransferCancelled,
              );
              workerSocket.write(
                '${jsonEncode({
                  'v': 2,
                  'role': 'data',
                  'sessionId': sessionId,
                  'workerIndex': workerIdx,
                  if (reverseConnectTarget.reverseToken != null && reverseConnectTarget.reverseToken!.isNotEmpty) 'reverseToken': reverseConnectTarget.reverseToken,
                  if (metaDataToken != null && metaDataToken.isNotEmpty) 'dataToken': metaDataToken,
                })}\n',
              );
              await workerSocket.flush();
              final sock = workerSocket;
              workerSocket = null;
              await activeV2.runWorkerConnection(
                socket: sock,
                reader: BufferedSocketReader(
                  sock,
                  highWaterMarkBytes:
                      activeV2.watermarks.readerHighWaterMarkBytes,
                  lowWaterMarkBytes:
                      activeV2.watermarks.readerLowWaterMarkBytes,
                ),
              );
            } catch (e) {
              try {
                workerSocket?.destroy();
              } catch (_) {}
              if (!activeV2.aborted && !activeV2.completedCleanly) {
                if (_isCancelled || _isActiveTransferCancelled) {
                  await activeV2.abort(retainForResume: false);
                } else {
                  activeV2.notifyWriteError(e);
                }
              }
            }
          }());
        }
      }

      unawaited(
        reader.drainLines(
          onLine: (line) {
            try {
              final decoded = jsonDecode(line);
              if (decoded is Map && decoded['status'] == 'REJECTED') {
                onRemoteCancel();
                unawaited(activeV2.abort(retainForResume: false));
              }
            } catch (_) {}
          },
          onError: (err) {
            if (!activeV2.completedCleanly) {
              if (!_isCancelled &&
                  !_isActiveTransferCancelled &&
                  !isExplicitRemoteCancel() &&
                  err is SocketException) {
                activeV2.notifyWriteError(err);
              }
              final bool retain =
                  !_isCancelled &&
                  !_isActiveTransferCancelled &&
                  !isExplicitRemoteCancel() &&
                  (err is SocketException || err is TimeoutException);
              unawaited(activeV2.abort(retainForResume: retain));
            }
          },
          onDone: () {
            if (!activeV2.completedCleanly) {
              final bool retain =
                  !_isCancelled &&
                  !_isActiveTransferCancelled &&
                  !isExplicitRemoteCancel();
              unawaited(activeV2.abort(retainForResume: retain));
            }
          },
        ),
      );

      await activeV2.awaitWorkers(
        idleConnectTimeout: Duration(
          seconds: reverseConnectTarget != null ? 15 : 10,
        ),
      );

      void checkAbortedOrFailed() {
        if (!_isCancelled &&
            !_isActiveTransferCancelled &&
            activeV2.firstWorkerError is SocketException) {
          throw activeV2.firstWorkerError!;
        }
        if (!_isCancelled &&
            !_isActiveTransferCancelled &&
            !isExplicitRemoteCancel() &&
            activeV2.abortedForResume) {
          throw const SocketException('Connection interrupted during transfer');
        }
        if (_isCancelled || _isActiveTransferCancelled || activeV2.aborted) {
          throw _activeTransferCancelReason ??
              _cancelReason ??
              'Transfer Cancelled';
        }
      }

      checkAbortedOrFailed();

      currentPhase = TransferPhase.finalizing;
      onUpdate(
        TransferModel(
          status: 'Finishing up...',
          transferred: receivedBytesProvider() / 1024 / 1024,
          totalSize: totalSizeMB,
          progress: 1.0,
          fileName: originalName ?? '',
          phase: TransferPhase.finalizing,
        ),
      );

      try {
        await activeV2.finalizeAndVerify();
      } catch (e) {
        if (!_isCancelled &&
            !_isActiveTransferCancelled &&
            activeV2.firstWorkerError is SocketException) {
          throw activeV2.firstWorkerError!;
        }
        if (_isCancelled || _isActiveTransferCancelled || activeV2.aborted) {
          throw _activeTransferCancelReason ??
              _cancelReason ??
              'Transfer Cancelled';
        }
        rethrow;
      }

      checkAbortedOrFailed();

      // Finalize 0-byte files only after workers complete cleanly.
      for (final entry in rawFiles) {
        if (_isCancelled || _isActiveTransferCancelled) {
          throw _activeTransferCancelReason ??
              _cancelReason ??
              'Transfer Cancelled';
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
          _activePartialPaths.add(partialPath);
          closeFutures.add(
            SingleStreamReceiver.finalizeBufferedFile(
              partialPath: partialPath,
              targetPath: zeroPath,
              bytes: Uint8List(0),
              isCancelled: () => _isCancelled || _isActiveTransferCancelled,
              activePartialPaths: _activePartialPaths,
            ),
          );
          if (closeFutures.length >= 64) {
            await Future.wait(closeFutures);
            closeFutures.clear();
            activeV2.recordProgressTick();
          }
        }
      }
      if (closeFutures.isNotEmpty) {
        await Future.wait(closeFutures);
        closeFutures.clear();
      }
    } finally {
      keepaliveTimer.cancel();
    }
  }

  void _emitSessionError({
    required Object error,
    required bool explicitRemoteCancel,
    required int received,
    required int totalExpectedBytes,
    required String? originalName,
    required Function(TransferModel) onUpdate,
  }) {
    if (_isCancelled ||
        _isActiveTransferCancelled ||
        explicitRemoteCancel ||
        error is TimeoutException) {
      currentPhase = TransferPhase.cancelled;
    } else if (error is SocketException) {
      currentPhase = isSocketPeerReset(error)
          ? TransferPhase.cancelled
          : TransferPhase.failed;
    } else if (error.toString().toLowerCase().contains('transfer cancelled')) {
      currentPhase = TransferPhase.cancelled;
    } else {
      currentPhase = TransferPhase.failed;
    }

    final String statusText;
    if (_isCancelled) {
      statusText = _cancelReason ?? 'Transfer Cancelled.';
    } else if (_isActiveTransferCancelled) {
      statusText = _activeTransferCancelReason ?? 'Transfer Cancelled.';
    } else if (explicitRemoteCancel || error is TimeoutException) {
      statusText =
          'Transfer cancelled by ${_currentSenderDeviceName ?? 'the other device'}.';
    } else if (error is SocketException) {
      statusText = mapReceiverSocketError(
        error,
        peerLabel: _currentSenderDeviceName ?? 'the other device',
      );
    } else {
      String errorMsg = error.toString();
      if (errorMsg.endsWith('.')) {
        errorMsg = errorMsg.substring(0, errorMsg.length - 1);
      }
      statusText = '$errorMsg.';
    }

    onUpdate(
      TransferModel(
        status: statusText,
        transferred: received / 1024 / 1024,
        totalSize: totalExpectedBytes / 1024 / 1024,
        progress: totalExpectedBytes > 0 ? received / totalExpectedBytes : 0.0,
        fileName: originalName ?? '',
        phase: currentPhase,
      ),
    );
  }

  void _handleOuterReceiverError(Object e, Function(TransferModel) onUpdate) {
    if (_isCancelled || e is TimeoutException) {
      currentPhase = TransferPhase.cancelled;
    } else if (e is SocketException) {
      currentPhase = isSocketPeerReset(e)
          ? TransferPhase.cancelled
          : TransferPhase.failed;
    } else {
      currentPhase = TransferPhase.failed;
    }

    if (_isCancelled) {
      onUpdate(
        TransferModel(
          status: _cancelReason ?? 'Transfer Cancelled',
          phase: TransferPhase.cancelled,
        ),
      );
    } else if (e is SocketException) {
      onUpdate(
        TransferModel(
          status: mapReceiverSocketError(
            e,
            peerLabel: _currentSenderDeviceName ?? 'the other device',
          ),
          phase: currentPhase,
        ),
      );
    } else if (e is TimeoutException) {
      onUpdate(
        TransferModel(
          status:
              'Transfer cancelled by ${_currentSenderDeviceName ?? 'the other device'}.',
          phase: TransferPhase.cancelled,
        ),
      );
    } else {
      onUpdate(TransferModel(status: 'Error: $e', phase: currentPhase));
    }
  }

  Future<void> _closeServers() async {
    try {
      await _plainServer?.close();
    } catch (_) {}
    try {
      await _secureServer?.close();
    } catch (_) {}
    _plainServer = null;
    _secureServer = null;
  }

  Future<void> _sendFinalAckAndClose(
    Socket client,
    BufferedSocketReader reader,
  ) async {
    if (_closingFinalAckSocket != null &&
        !identical(_closingFinalAckSocket, client)) {
      await abortPendingFinalAck();
    }
    final int seq = ++_finalAckSeq;
    _closingFinalAckSocket = client;
    _closingFinalAckReader = reader;
    _hasPendingFinalAck = true;

    void clearIfOwned() {
      if (seq == _finalAckSeq) {
        _hasPendingFinalAck = false;
        _pendingFinalAckFuture = Future<void>.value();
      }
      if (identical(_closingFinalAckSocket, client)) {
        _closingFinalAckSocket = null;
      }
      if (identical(_closingFinalAckReader, reader)) {
        _closingFinalAckReader = null;
      }
    }

    try {
      client.write('${jsonEncode({'s': 'd'})}\n');
      await client.flush().timeout(
        const Duration(milliseconds: 500),
        onTimeout: () {},
      );
      await client.close().timeout(
        const Duration(milliseconds: 250),
        onTimeout: () {},
      );
      if (!reader.isClosed && !_isCancelled && seq == _finalAckSeq) {
        final inlineDone = Completer<void>();
        final inlineTimer = Timer(const Duration(milliseconds: 150), () {
          if (!inlineDone.isCompleted) inlineDone.complete();
        });
        unawaited(
          reader.closedFuture.then((_) {
            if (!inlineDone.isCompleted) inlineDone.complete();
          }),
        );
        await inlineDone.future;
        inlineTimer.cancel();
      }
      if (reader.isClosed || _isCancelled || seq != _finalAckSeq) {
        clearIfOwned();
        try {
          await reader.cancel();
        } catch (_) {}
        try {
          client.destroy();
        } catch (_) {}
        return;
      }
    } catch (_) {
      clearIfOwned();
      try {
        await reader.cancel();
      } catch (_) {}
      try {
        client.destroy();
      } catch (_) {}
      return;
    }

    Future<void> finishFinalAck() async {
      Timer? lingerTimer;
      try {
        if (!reader.isClosed && !_isCancelled && seq == _finalAckSeq) {
          final done = Completer<void>();
          lingerTimer = Timer(const Duration(milliseconds: 2500), () {
            if (!done.isCompleted) done.complete();
          });
          unawaited(
            reader.closedFuture.then((_) {
              if (!done.isCompleted) done.complete();
            }),
          );
          await done.future;
        }
      } catch (_) {
      } finally {
        lingerTimer?.cancel();
        clearIfOwned();
        try {
          await reader.cancel();
        } catch (_) {}
        try {
          client.destroy();
        } catch (_) {}
      }
    }

    final Future<void> ackLinger = finishFinalAck();
    _pendingFinalAckFuture = ackLinger;
    unawaited(ackLinger);
  }

  Future<void> _sendRejectionAndClose(
    Socket client, {
    String? reason,
    bool backgroundLinger = false,
  }) async {
    _closingRejectionSocket = client;
    bool flushed = false;
    bool timedOut = false;
    try {
      client.write(
        '${jsonEncode({'status': 'REJECTED', 'reason': ?reason})}\n',
      );
      await client.flush().timeout(
        const Duration(milliseconds: 250),
        onTimeout: () {
          timedOut = true;
        },
      );
      flushed = !timedOut;
      await client.close().timeout(
        const Duration(milliseconds: 200),
        onTimeout: () {},
      );
    } catch (_) {}

    Future<void> finishClose() async {
      if (flushed) {
        await Future.any<void>(<Future<void>>[
          client.done.then<void>((_) {}, onError: (_) {}),
          Future<void>.delayed(const Duration(milliseconds: 120)),
        ]);
      }
      try {
        client.destroy();
      } catch (_) {}
      if (identical(_closingRejectionSocket, client)) {
        _closingRejectionSocket = null;
      }
    }

    if (backgroundLinger) {
      final Future<void> linger = finishClose();
      _pendingRejectionFuture = linger;
      unawaited(linger);
      return;
    }
    await finishClose();
  }

  void _abortActiveControlAndWorkers({String rejectionReason = 'CANCELLED'}) {
    _activeAuthDismissCallback?.call();

    final activeClient = _activeClient;
    _activeClient = null;
    if (activeClient != null) {
      final Future<void> rejection = _sendRejectionAndClose(
        activeClient,
        reason: rejectionReason,
      );
      _pendingRejectionFuture = rejection;
      unawaited(rejection);
    }

    unawaited(_activeV2Session?.abort(retainForResume: false));

    unawaited(_activeClientReader?.cancel());
    _activeClientReader = null;
    _activeSink?.close();
    _activeSink = null;
  }

  /// Cancels only the active transfer connection without stopping the server.
  void cancelActiveTransfer({String? reason}) {
    _isActiveTransferCancelled = true;
    _activeTransferCancelReason = reason;
    _abortActiveControlAndWorkers();
  }

  /// Stops the receiver server and cancels any active transfer.
  void stop({String? reason}) {
    _isCancelled = true;
    _cancelReason = reason;
    _isActiveTransferCancelled = true;
    _activeTransferCancelReason = reason;
    unawaited(abortPendingFinalAck());
    _abortActiveControlAndWorkers();
    _plainServer?.close();
    _secureServer?.close();
    _plainServer = null;
    _secureServer = null;
  }

  static String? safeRelativePath(String raw) =>
      ReceivePathPlanner.safeRelativePath(raw);
}
