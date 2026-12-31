import 'dart:convert';
import 'dart:io';

import '../security/device_identity_service.dart';
import 'buffered_socket_reader.dart';
import 'transfer_socket_transport.dart';
import 'protocol_constants.dart';

/// Sends an ECDSA-signed TLS control request over LAN to negotiate a Direct
/// 5GHz session (`startHostAndWait`, `joinHost`, `teardown`, `joinFailed`).
Future<Map<String, dynamic>> sendDirectControl({
  required String host,
  required int port,
  required DeviceIdentity localIdentity,
  required String localDeviceName,
  required int localPort,
  required String action,
  String? expectedPeerFingerprint,
  Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
  String? ssid,
  String? psk,
  String? hostIp,
  bool reverseConnect = false,
  int? frequencyMhz,
  String? reverseToken,
  String? targetRequestId,
  bool? senderCanHost5g,
  Duration connectTimeout = const Duration(seconds: 4),
  Duration responseTimeout = const Duration(seconds: 15),
}) async {
  String? verifiedServerFp = expectedPeerFingerprint?.trim().toLowerCase();
  final Socket sock = await connectTransferSocket(
    host: host,
    port: port,
    useTls: true,
    timeout: connectTimeout,
    expectedPeerFingerprint: expectedPeerFingerprint,
    onVerifyPeerFingerprint: (actualFp) async {
      verifiedServerFp = actualFp.trim().toLowerCase();
      if (onVerifyPeerFingerprint != null) {
        return onVerifyPeerFingerprint(actualFp);
      }
      return true;
    },
  );

  final reader = BufferedSocketReader(sock);
  try {
    final String serverFp =
        verifiedServerFp ??
        ((sock is SecureSocket && sock.peerCertificate != null)
            ? DeviceIdentityService.fingerprintFromCertificate(
                sock.peerCertificate!,
              )
            : '');
    if (serverFp.isEmpty) {
      throw const HandshakeException('Missing server certificate fingerprint');
    }

    final requestId = generateTransferSessionId();
    final msg = DeviceIdentityService.buildAuthProofMessage(
      sessionId: requestId,
      senderPeerId: localIdentity.peerId,
      senderFingerprint: localIdentity.certFingerprint,
      serverFingerprint: serverFp,
    );
    final proof = DeviceIdentityService.signAuthProof(
      privateKeyPem: localIdentity.privateKeyPem,
      message: msg,
    );

    final payload = <String, dynamic>{
      'v': 2,
      'role': 'direct_control',
      'requestId': requestId,
      'action': action,
      'peerId': localIdentity.peerId,
      'peerName': localDeviceName,
      'senderFp': localIdentity.certFingerprint,
      'senderCertPem': localIdentity.certificatePem,
      'senderProof': proof,
      'port': localPort,
      'reverseConnect': reverseConnect,
      'ssid': ?ssid,
      'psk': ?psk,
      'hostIp': ?hostIp,
      'frequencyMhz': ?frequencyMhz,
      'reverseToken': ?reverseToken,
      'targetRequestId': ?targetRequestId,
      'senderCanHost5g': ?senderCanHost5g,
    };

    sock.write('${jsonEncode(payload)}\n');
    await sock.flush();

    final resp = await reader.readJsonHeader(
      maxHeaderBytes: 64 * 1024,
      timeout: responseTimeout,
    );
    return resp?.header ??
        <String, dynamic>{'ok': false, 'error': 'emptyResponse'};
  } finally {
    await reader.cancel();
    sock.destroy();
  }
}
