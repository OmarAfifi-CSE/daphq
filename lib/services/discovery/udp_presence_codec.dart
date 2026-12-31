import 'dart:convert';
import 'dart:io';

import '../../fabric/peer_models.dart';
import '../../models/discovery_model.dart';

/// Decoded UDP discovery datagram payload.
sealed class UdpPresencePacket {
  const UdpPresencePacket();
}

final class UdpPresenceOnline extends UdpPresencePacket {
  final DiscoveryModel device;
  const UdpPresenceOnline(this.device);
}

final class UdpPresenceOffline extends UdpPresencePacket {
  final String ip;
  const UdpPresenceOffline(this.ip);
}

/// Encodes and decodes `DAPHQ_DISCOVERY` UDP presence beacons.
class UdpPresenceCodec {
  UdpPresenceCodec._();

  static const String packetType = 'DAPHQ_DISCOVERY';

  static List<int> encodePresence({
    required String deviceName,
    required bool isOnline,
    required int listenPort,
    String? peerId,
    String? certFingerprint,
    PeerCapabilities? capabilities,
    LanLinkMetrics? lanLink,
  }) {
    return utf8.encode(
      jsonEncode({
        'type': packetType,
        'name': deviceName,
        'status': isOnline ? 'ONLINE' : 'OFFLINE',
        'port': listenPort,
        'peerId': ?peerId,
        'fp': ?certFingerprint,
        if (capabilities != null) 'caps': capabilities.toFlagsByte(),
        if (lanLink != null && lanLink.isKnown) 'lanLink': lanLink.toJson(),
      }),
    );
  }

  /// Parses an incoming UDP datagram, returning `null` if malformed, unrelated,
  /// or emitted by [localPeerId] itself.
  static UdpPresencePacket? tryDecode(
    Datagram dg, {
    String? localPeerId,
  }) {
    try {
      final decoded = jsonDecode(utf8.decode(dg.data));
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['type'] != packetType) return null;

      final incomingPeerId = decoded['peerId'] as String?;
      if (incomingPeerId != null &&
          localPeerId != null &&
          incomingPeerId == localPeerId) {
        return null;
      }

      final ip = dg.address.address;
      if (decoded['status'] == 'OFFLINE') {
        return UdpPresenceOffline(ip);
      }

      return UdpPresenceOnline(DiscoveryModel.fromJson(decoded, ip));
    } catch (_) {
      return null;
    }
  }
}
