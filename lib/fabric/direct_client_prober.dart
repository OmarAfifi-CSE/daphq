import 'dart:io';

import '../security/device_identity_service.dart';
import 'direct_native_bridge.dart';

typedef HostedClientPortProberFn =
    Future<bool> Function(
      String ip,
      int port, {
      String? expectedFingerprint,
      String? expectedFingerprintPrefix,
    });

/// Probes clients connected to a local Direct Wi-Fi SoftAP / Hotspot and
/// validates peer TLS certificate fingerprints when selecting among multiple
/// hotspot clients.
class DirectClientProber {
  DirectClientProber._();

  /// Returns the `/24` prefix (`a.b.c.`) of a valid IPv4 address, or `null`.
  static String? extractIpv4SubnetPrefix(String? ip) {
    if (ip == null) return null;
    final trimmed = ip.trim();
    final parts = trimmed.split('.');
    if (parts.length != 4) return null;
    for (final part in parts) {
      final octet = int.tryParse(part);
      if (octet == null || octet < 0 || octet > 255) return null;
    }
    return '${parts[0]}.${parts[1]}.${parts[2]}.';
  }

  static Future<bool> probePort(
    String ip,
    int port, {
    String? expectedFingerprint,
    String? expectedFingerprintPrefix,
    HostedClientPortProberFn? override,
  }) async {
    if (override != null) {
      return override(
        ip,
        port,
        expectedFingerprint: expectedFingerprint,
        expectedFingerprintPrefix: expectedFingerprintPrefix,
      );
    }
    final normFp = expectedFingerprint?.trim().toLowerCase();
    final normPrefix = expectedFingerprintPrefix?.trim().toLowerCase();
    final bool verifyTlsIdentity =
        (normFp != null && normFp.isNotEmpty) ||
        (normPrefix != null && normPrefix.isNotEmpty);
    Socket? sock;
    try {
      if (verifyTlsIdentity) {
        final secure = await SecureSocket.connect(
          ip,
          port,
          onBadCertificate: (_) => true,
          timeout: const Duration(milliseconds: 650),
        );
        sock = secure;
        final cert = secure.peerCertificate;
        if (cert == null) return false;
        final actualFp = DeviceIdentityService.fingerprintFromCertificate(
          cert,
        ).toLowerCase();
        if (normFp != null && normFp.isNotEmpty) {
          return actualFp == normFp;
        }
        return actualFp.startsWith(normPrefix!);
      }
      sock = await Socket.connect(
        ip,
        port,
        timeout: const Duration(milliseconds: 500),
      );
      return true;
    } catch (_) {
      return false;
    } finally {
      sock?.destroy();
    }
  }

  /// Polls [directBridge.getDirectHostClients] every 250 ms until the target
  /// client IP joins and (when ambiguous or pre-existing) passes TLS/port probe.
  static Future<String?> waitForHostedClientIp({
    required DirectNativeBridge directBridge,
    required bool Function() isAborted,
    Set<String> preExistingClients = const <String>{},
    int? probePortNumber,
    String? expectedFingerprint,
    String? expectedFingerprintPrefix,
    HostedClientPortProberFn? proberOverride,
    Duration timeout = const Duration(seconds: 26),
    required Duration existingClientGrace,
  }) async {
    final startedAt = DateTime.now();
    final deadline = startedAt.add(timeout);
    while (!isAborted()) {
      final clients = await directBridge.getDirectHostClients();
      if (clients.isNotEmpty) {
        final newClients = clients
            .where((ip) => !preExistingClients.contains(ip))
            .toList(growable: false);
        if (newClients.length == 1) {
          return newClients.first;
        }
        if (newClients.length > 1) {
          if (probePortNumber != null && probePortNumber > 0) {
            final results = await Future.wait(
              newClients.map(
                (ip) async => (
                  ip: ip,
                  ok: await probePort(
                    ip,
                    probePortNumber,
                    expectedFingerprint: expectedFingerprint,
                    expectedFingerprintPrefix: expectedFingerprintPrefix,
                    override: proberOverride,
                  ),
                ),
              ),
            );
            for (final r in results) {
              if (r.ok) return r.ip;
            }
          } else {
            return newClients.first;
          }
        } else if (DateTime.now().difference(startedAt) >=
                existingClientGrace &&
            probePortNumber != null &&
            probePortNumber > 0) {
          final results = await Future.wait(
            clients.map(
              (ip) async => (
                ip: ip,
                ok: await probePort(
                  ip,
                  probePortNumber,
                  expectedFingerprint: expectedFingerprint,
                  expectedFingerprintPrefix: expectedFingerprintPrefix,
                  override: proberOverride,
                ),
              ),
            ),
          );
          for (final r in results) {
            if (r.ok) return r.ip;
          }
        }
      }
      if (DateTime.now().isAfter(deadline)) break;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return null;
  }
}
