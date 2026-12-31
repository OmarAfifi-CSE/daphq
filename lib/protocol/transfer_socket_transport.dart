import 'dart:async';
import 'dart:io';

import '../security/device_identity_service.dart';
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
      observedFingerprint = DeviceIdentityService.fingerprintFromDerBytes(
        cert.der,
      );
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
      ? DeviceIdentityService.fingerprintFromCertificate(peerCert)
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

/// Connects a v2 data worker using the plaintext Direct fast-data port when
/// available, falling back transparently to the primary (TLS/TCP) control port
/// if the fast-data port cannot be reached.
Future<Socket> connectFastDataWithTlsFallback({
  required String host,
  required int primaryPort,
  required bool useTls,
  required Duration timeout,
  String? expectedPeerFingerprint,
  int? fastDataPort,
  bool Function()? isAborted,
}) async {
  Future<Socket> connectPrimary() async {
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
    return sock;
  }

  if (fastDataPort == null || fastDataPort <= 0) {
    return connectPrimary();
  }
  if (isAborted?.call() ?? false) {
    throw 'Transfer Cancelled';
  }
  try {
    final fastSock = await connectTransferSocket(
      host: host,
      port: fastDataPort,
      useTls: false,
      timeout: timeout,
    );
    if (isAborted?.call() ?? false) {
      fastSock.destroy();
      throw 'Transfer Cancelled';
    }
    tuneTransferDataSocket(fastSock);
    return fastSock;
  } on SocketException {
    if (isAborted?.call() ?? false) throw 'Transfer Cancelled';
    return connectPrimary();
  } on TimeoutException {
    if (isAborted?.call() ?? false) throw 'Transfer Cancelled';
    return connectPrimary();
  }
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
