import 'dart:async';
import 'dart:io';

import '../security/cert_fingerprint.dart';
import 'socket_error_mapper.dart';
import 'transfer_buffer_pool.dart';

/// Connects a TCP or TLS-pinned socket cleanly.
Future<Socket> connectTransferSocket({
  required String host,
  required int port,
  required bool useTls,
  required Duration timeout,
  String? expectedPeerFingerprint,
  Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
}) async {
  if (!useTls) {
    final socket = await Socket.connect(host, port, timeout: timeout);
    socket.setOption(SocketOption.tcpNoDelay, true);
    suppressUnhandledSocketDone(socket);
    return socket;
  }

  final expectedNorm = expectedPeerFingerprint?.trim().toLowerCase();
  final bool hasExpected = expectedNorm != null && expectedNorm.isNotEmpty;
  if (!hasExpected && onVerifyPeerFingerprint == null) {
    throw const HandshakeException(
      'TLS transfer connection requires expectedPeerFingerprint or verifier',
    );
  }

  String? observedFingerprint;

  final secureSocket = await SecureSocket.connect(
    host,
    port,
    timeout: timeout,
    onBadCertificate: (X509Certificate cert) {
      observedFingerprint = fingerprintFromDerBytes(cert.der);
      if (hasExpected) {
        return observedFingerprint == expectedNorm;
      }
      // Validated immediately after handshake by onVerifyPeerFingerprint below.
      return onVerifyPeerFingerprint != null;
    },
  );

  secureSocket.setOption(SocketOption.tcpNoDelay, true);
  suppressUnhandledSocketDone(secureSocket);

  final peerCert = secureSocket.peerCertificate;
  final actualCertFp = peerCert != null
      ? fingerprintFromCertificate(peerCert)
      : (observedFingerprint ?? '');
  if (actualCertFp.isEmpty) {
    secureSocket.destroy();
    throw const HandshakeException('Missing peer TLS certificate');
  }

  if (hasExpected && actualCertFp != expectedNorm) {
    secureSocket.destroy();
    throw const HandshakeException('Peer certificate fingerprint mismatch');
  }

  if (onVerifyPeerFingerprint != null) {
    final allowed = await onVerifyPeerFingerprint(actualCertFp);
    if (!allowed) {
      secureSocket.destroy();
      throw const HandshakeException(
        'Peer TLS certificate rejected by trust policy',
      );
    }
  }

  return secureSocket;
}

/// Result of electing a data-worker port: `usedDedicatedPort` indicates
/// whether the worker connected to `fastDataPort`/`tlsDataPort` (true) or fell
/// back to `primaryPort` (false).
typedef ElectedDataSocket = ({Socket socket, bool usedDedicatedPort});

/// Connects a multi-stream data worker and reports which port won, enabling
/// all-or-nothing port election (Worker 0 probes once; Workers `1..N-1` pin to
/// the exact same winning port so dedicated-isolate vs primary-main sessions
/// can never split-brain).
Future<ElectedDataSocket> connectFastDataWithElection({
  required String host,
  required int primaryPort,
  required bool useTls,
  required Duration timeout,
  String? expectedPeerFingerprint,
  int? fastDataPort,
  int? tlsDataPort,
  bool Function()? isAborted,
  bool allowFallbackToPrimary = true,
}) async {
  Future<ElectedDataSocket> connectPrimary() async {
    if (isAborted?.call() ?? false) {
      throw 'Transfer Cancelled';
    }
    final sock = await connectTransferSocket(
      host: host,
      port: primaryPort,
      useTls: useTls,
      timeout: timeout,
      expectedPeerFingerprint: expectedPeerFingerprint,
    );
    if (isAborted?.call() ?? false) {
      sock.destroy();
      throw 'Transfer Cancelled';
    }
    tuneTransferDataSocket(sock);
    return (socket: sock, usedDedicatedPort: false);
  }

  final Duration dedicatedPortTimeout = allowFallbackToPrimary
      ? (timeout < const Duration(seconds: 3)
            ? timeout
            : const Duration(seconds: 3))
      : timeout;

  if (fastDataPort != null && fastDataPort > 0) {
    if (isAborted?.call() ?? false) {
      throw 'Transfer Cancelled';
    }
    try {
      final fastSock = await connectTransferSocket(
        host: host,
        port: fastDataPort,
        useTls: false,
        timeout: dedicatedPortTimeout,
      );
      if (isAborted?.call() ?? false) {
        fastSock.destroy();
        throw 'Transfer Cancelled';
      }
      tuneTransferDataSocket(fastSock);
      return (socket: fastSock, usedDedicatedPort: true);
    } on SocketException {
      if (isAborted?.call() ?? false) throw 'Transfer Cancelled';
      if (!allowFallbackToPrimary) rethrow;
      return connectPrimary();
    } on TimeoutException {
      if (isAborted?.call() ?? false) throw 'Transfer Cancelled';
      if (!allowFallbackToPrimary) rethrow;
      return connectPrimary();
    }
  }

  if (useTls && tlsDataPort != null && tlsDataPort > 0) {
    if (isAborted?.call() ?? false) {
      throw 'Transfer Cancelled';
    }
    try {
      final tlsDataSock = await connectTransferSocket(
        host: host,
        port: tlsDataPort,
        useTls: true,
        timeout: dedicatedPortTimeout,
        expectedPeerFingerprint: expectedPeerFingerprint,
      );
      if (isAborted?.call() ?? false) {
        tlsDataSock.destroy();
        throw 'Transfer Cancelled';
      }
      tuneTransferDataSocket(tlsDataSock);
      return (socket: tlsDataSock, usedDedicatedPort: true);
    } on SocketException {
      if (isAborted?.call() ?? false) throw 'Transfer Cancelled';
      if (!allowFallbackToPrimary) rethrow;
      return connectPrimary();
    } on TimeoutException {
      if (isAborted?.call() ?? false) throw 'Transfer Cancelled';
      if (!allowFallbackToPrimary) rethrow;
      return connectPrimary();
    }
  }

  return connectPrimary();
}

/// Connects a multi-stream data worker using:
/// 1. Plaintext Direct [fastDataPort] (ONLY when caller already verified a
///    private WPA2/WPA3 Direct P2P or Hotspot link),
/// 2. Pinned TLS 1.3 [tlsDataPort] (Router LAN / High-Speed LAN isolate data
///    server, strictly verified against [expectedPeerFingerprint]),
/// 3. Transparent fallback to [primaryPort] on network/timeout errors.
///
/// Security invariant: [HandshakeException] / [TlsException] (certificate
/// mismatch / MITM) NEVER falls back and always rethrows immediately.
Future<Socket> connectFastDataWithTlsFallback({
  required String host,
  required int primaryPort,
  required bool useTls,
  required Duration timeout,
  String? expectedPeerFingerprint,
  int? fastDataPort,
  int? tlsDataPort,
  bool Function()? isAborted,
}) async {
  final elected = await connectFastDataWithElection(
    host: host,
    primaryPort: primaryPort,
    useTls: useTls,
    timeout: timeout,
    expectedPeerFingerprint: expectedPeerFingerprint,
    fastDataPort: fastDataPort,
    tlsDataPort: tlsDataPort,
    isAborted: isAborted,
  );
  return elected.socket;
}

Future<({ServerSocket? plain, SecureServerSocket? secure})>
_bindSingleTransferPort({
  required int port,
  SecurityContext? tlsContext,
  required Future<ServerSocket> Function(
    dynamic address,
    int port, {
    bool shared,
  }) plainBind,
  required Future<SecureServerSocket> Function(
    dynamic address,
    int port,
    SecurityContext context, {
    bool shared,
  }) secureBind,
}) async {
  try {
    if (tlsContext != null) {
      final srv = await secureBind(
        InternetAddress.anyIPv4,
        port,
        tlsContext,
        shared: true,
      );
      return (plain: null, secure: srv);
    }
    final srv = await plainBind(InternetAddress.anyIPv4, port, shared: true);
    return (plain: srv, secure: null);
  } catch (_) {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          if (!addr.isLoopback) {
            try {
              if (tlsContext != null) {
                final srv = await secureBind(
                  addr,
                  port,
                  tlsContext,
                  shared: true,
                );
                return (plain: null, secure: srv);
              }
              final srv = await plainBind(addr, port, shared: true);
              return (plain: srv, secure: null);
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
    rethrow;
  }
}

/// Binds a TCP or TLS server socket across `anyIPv4` with per-interface and
/// fallback-port retries.
Future<({ServerSocket? plain, SecureServerSocket? secure})> bindTransferServer({
  required int port,
  required Duration retryDelay,
  required int maxAttempts,
  required bool Function() isCancelled,
  required void Function(int attempt, int totalAttempts) onAttempt,
  SecurityContext? tlsContext,
  List<int> fallbackPorts = const <int>[],
  Future<ServerSocket> Function(dynamic address, int port, {bool shared})?
      plainBinder,
  Future<SecureServerSocket> Function(
    dynamic address,
    int port,
    SecurityContext context, {
    bool shared,
  })? secureBinder,
}) async {
  final Future<ServerSocket> Function(dynamic, int, {bool shared}) plainBind =
      plainBinder ??
      ((dynamic address, int port, {bool shared = true}) =>
          ServerSocket.bind(address, port, shared: shared));
  final Future<SecureServerSocket> Function(
    dynamic,
    int,
    SecurityContext, {
    bool shared,
  }) secureBind =
      secureBinder ??
      ((
        dynamic address,
        int port,
        SecurityContext context, {
        bool shared = true,
      }) => SecureServerSocket.bind(address, port, context, shared: shared));

  final List<int> candidatePorts = port == 0
      ? const <int>[0]
      : <int>[
          port,
          for (final alt in fallbackPorts)
            if (alt > 0 && alt != port) alt,
        ];

  int attempts = 0;
  Object? lastError;

  while (attempts < maxAttempts && !isCancelled()) {
    onAttempt(attempts + 1, maxAttempts);
    for (final candidatePort in candidatePorts) {
      if (isCancelled()) break;
      try {
        return await _bindSingleTransferPort(
          port: candidatePort,
          tlsContext: tlsContext,
          plainBind: plainBind,
          secureBind: secureBind,
        );
      } catch (e) {
        lastError = e;
      }
    }

    attempts++;
    if (attempts < maxAttempts && !isCancelled()) {
      await Future.delayed(retryDelay);
    }
  }

  if (lastError != null && !isCancelled()) {
    throw lastError;
  }
  return (plain: null, secure: null);
}
