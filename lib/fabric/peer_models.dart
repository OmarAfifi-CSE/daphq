import 'package:flutter/foundation.dart';

import '../models/discovery_model.dart';

enum PeerPlatform {
  unknown,
  android,
  windows,
}

enum PeerTransportKind {
  lanOnly,
  bleDirectOnly,
  dualLanAndBle,
}

enum LanInterfaceKind {
  unknown,
  wifi,
  ethernet,
}

/// Real OS-reported active Router/Ethernet LAN link telemetry advertised over
/// UDP discovery so [SmartLinkEvaluator] can avoid downgrading Ethernet +
/// Wi-Fi 6E/7 setups to a slower Direct SoftAP while keeping strict fail-safe
/// Direct 5GHz priority whenever telemetry is missing or slower.
@immutable
class LanLinkMetrics {
  final LanInterfaceKind interfaceKind;
  final int linkSpeedMbps;
  final int frequencyMhz;
  final int wifiGeneration; // 0 = unknown, 4 = n, 5 = ac, 6 = ax, 7 = be

  const LanLinkMetrics({
    this.interfaceKind = LanInterfaceKind.unknown,
    this.linkSpeedMbps = 0,
    this.frequencyMhz = 0,
    this.wifiGeneration = 0,
  });

  bool get isKnown =>
      interfaceKind != LanInterfaceKind.unknown && linkSpeedMbps > 0;
  bool get isEthernet =>
      interfaceKind == LanInterfaceKind.ethernet && linkSpeedMbps > 0;
  bool get isWifi =>
      interfaceKind == LanInterfaceKind.wifi && linkSpeedMbps > 0;
  bool get is5Or6GhzWifi => isWifi && frequencyMhz >= 4900;
  bool get is6GhzWifi => isWifi && frequencyMhz >= 5925;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'if': switch (interfaceKind) {
      LanInterfaceKind.ethernet => 'eth',
      LanInterfaceKind.wifi => 'wifi',
      LanInterfaceKind.unknown => 'unknown',
    },
    'mbps': linkSpeedMbps,
    if (frequencyMhz > 0) 'freq': frequencyMhz,
    if (wifiGeneration > 0) 'gen': wifiGeneration,
  };

  static LanLinkMetrics? fromJson(dynamic raw) {
    if (raw is! Map) return null;
    final rawIf = raw['if']?.toString().toLowerCase();
    final kind = switch (rawIf) {
      'eth' || 'ethernet' => LanInterfaceKind.ethernet,
      'wifi' => LanInterfaceKind.wifi,
      _ => LanInterfaceKind.unknown,
    };
    final mbps = (raw['mbps'] as num?)?.toInt() ?? 0;
    final freq = (raw['freq'] as num?)?.toInt() ?? 0;
    final gen = (raw['gen'] as num?)?.toInt() ?? 0;
    if (kind == LanInterfaceKind.unknown || mbps <= 0 || mbps > 100000) {
      return null;
    }
    return LanLinkMetrics(
      interfaceKind: kind,
      linkSpeedMbps: mbps,
      frequencyMhz: freq > 0 ? freq : 0,
      wifiGeneration: gen > 0 ? gen : 0,
    );
  }

  static LanLinkMetrics? fromNativeMap(Map<String, dynamic> raw) {
    final rawKind = raw['lanInterfaceKind']?.toString().toLowerCase();
    final kind = switch (rawKind) {
      'ethernet' || 'eth' => LanInterfaceKind.ethernet,
      'wifi' => LanInterfaceKind.wifi,
      _ => LanInterfaceKind.unknown,
    };
    final mbps = (raw['lanLinkSpeedMbps'] as num?)?.toInt() ?? 0;
    final freq = (raw['lanFrequencyMhz'] as num?)?.toInt() ?? 0;
    final gen = (raw['lanWifiGeneration'] as num?)?.toInt() ?? 0;
    if (kind == LanInterfaceKind.unknown || mbps <= 0 || mbps > 100000) {
      return null;
    }
    return LanLinkMetrics(
      interfaceKind: kind,
      linkSpeedMbps: mbps,
      frequencyMhz: freq > 0 ? freq : 0,
      wifiGeneration: gen > 0 ? gen : 0,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LanLinkMetrics &&
          runtimeType == other.runtimeType &&
          interfaceKind == other.interfaceKind &&
          linkSpeedMbps == other.linkSpeedMbps &&
          frequencyMhz == other.frequencyMhz &&
          wifiGeneration == other.wifiGeneration;

  @override
  int get hashCode =>
      Object.hash(interfaceKind, linkSpeedMbps, frequencyMhz, wifiGeneration);
}

@immutable
class PeerCapabilities {
  static const int flagTlsSupported = 0x01;
  static const int flagDirect5gHost = 0x02;
  static const int flagDirectClient = 0x04;
  static const int flagMultiStream = 0x08;
  static const int flagBusy = 0x10;

  final bool tlsSupported;
  final bool direct5gHostCapable;
  final bool directClientCapable;
  final bool multiStreamSupported;
  final bool busy;
  final PeerPlatform platform;

  const PeerCapabilities({
    this.tlsSupported = false,
    this.direct5gHostCapable = false,
    this.directClientCapable = false,
    this.multiStreamSupported = false,
    this.busy = false,
    this.platform = PeerPlatform.unknown,
  });

  int toFlagsByte() {
    var value = 0;
    if (tlsSupported) value |= flagTlsSupported;
    if (direct5gHostCapable) value |= flagDirect5gHost;
    if (directClientCapable) value |= flagDirectClient;
    if (multiStreamSupported) value |= flagMultiStream;
    if (busy) value |= flagBusy;
    final platformBits = switch (platform) {
      PeerPlatform.unknown => 0,
      PeerPlatform.android => 1,
      PeerPlatform.windows => 2,
    };
    value |= (platformBits & 0x03) << 5;
    return value & 0xFF;
  }

  factory PeerCapabilities.fromFlagsByte(int raw) {
    final platformBits = (raw >> 5) & 0x03;
    final platform = switch (platformBits) {
      1 => PeerPlatform.android,
      2 => PeerPlatform.windows,
      _ => PeerPlatform.unknown,
    };
    return PeerCapabilities(
      tlsSupported: (raw & flagTlsSupported) != 0,
      direct5gHostCapable: (raw & flagDirect5gHost) != 0,
      directClientCapable: (raw & flagDirectClient) != 0,
      multiStreamSupported: (raw & flagMultiStream) != 0,
      busy: (raw & flagBusy) != 0,
      platform: platform,
    );
  }

  PeerCapabilities copyWith({
    bool? tlsSupported,
    bool? direct5gHostCapable,
    bool? directClientCapable,
    bool? multiStreamSupported,
    bool? busy,
    PeerPlatform? platform,
  }) {
    return PeerCapabilities(
      tlsSupported: tlsSupported ?? this.tlsSupported,
      direct5gHostCapable: direct5gHostCapable ?? this.direct5gHostCapable,
      directClientCapable: directClientCapable ?? this.directClientCapable,
      multiStreamSupported: multiStreamSupported ?? this.multiStreamSupported,
      busy: busy ?? this.busy,
      platform: platform ?? this.platform,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is PeerCapabilities &&
          runtimeType == other.runtimeType &&
          tlsSupported == other.tlsSupported &&
          direct5gHostCapable == other.direct5gHostCapable &&
          directClientCapable == other.directClientCapable &&
          multiStreamSupported == other.multiStreamSupported &&
          busy == other.busy &&
          platform == other.platform;

  @override
  int get hashCode => Object.hash(
        tlsSupported,
        direct5gHostCapable,
        directClientCapable,
        multiStreamSupported,
        busy,
        platform,
      );
}

@immutable
class UnifiedPeer {
  final String peerId;
  final String name;
  final PeerPlatform platform;
  final String? lanIp;
  final int port;
  final String? certFingerprint;
  final String? fingerprintPrefix;
  final String? bleAddress;
  final int? rssi;
  final PeerCapabilities caps;
  final LanLinkMetrics? lanLink;
  final bool isTrusted;
  final DateTime? lastSeenLan;
  final DateTime? lastSeenBle;

  const UnifiedPeer({
    required this.peerId,
    required this.name,
    required this.platform,
    this.lanIp,
    this.port = 62004,
    this.certFingerprint,
    this.fingerprintPrefix,
    this.bleAddress,
    this.rssi,
    this.caps = const PeerCapabilities(),
    this.lanLink,
    this.isTrusted = false,
    this.lastSeenLan,
    this.lastSeenBle,
  });

  bool get hasLan => lanIp != null && lanIp!.isNotEmpty;
  bool get hasBle => bleAddress != null && bleAddress!.isNotEmpty;
  bool get isLegacyV1 => peerId.startsWith('legacy:');
  bool get supportsDirect =>
      caps.direct5gHostCapable || caps.directClientCapable;

  PeerTransportKind get transportKind {
    if (hasLan && hasBle) return PeerTransportKind.dualLanAndBle;
    if (hasBle) return PeerTransportKind.bleDirectOnly;
    return PeerTransportKind.lanOnly;
  }

  DiscoveryModel toDiscoveryModel() {
    return DiscoveryModel(
      name: name,
      ip: lanIp ?? 'ble:${bleAddress ?? peerId}',
      lastSeen: lastSeenLan ?? lastSeenBle ?? DateTime.now(),
      peerId: isLegacyV1 ? null : peerId,
      certFingerprint: certFingerprint,
      port: port,
      caps: caps,
      lanLink: lanLink,
    );
  }

  UnifiedPeer copyWith({
    String? peerId,
    String? name,
    PeerPlatform? platform,
    String? Function()? lanIp,
    int? port,
    String? Function()? certFingerprint,
    String? Function()? fingerprintPrefix,
    String? Function()? bleAddress,
    int? Function()? rssi,
    PeerCapabilities? caps,
    LanLinkMetrics? Function()? lanLink,
    bool? isTrusted,
    DateTime? Function()? lastSeenLan,
    DateTime? Function()? lastSeenBle,
  }) {
    return UnifiedPeer(
      peerId: peerId ?? this.peerId,
      name: name ?? this.name,
      platform: platform ?? this.platform,
      lanIp: lanIp != null ? lanIp() : this.lanIp,
      port: port ?? this.port,
      certFingerprint:
          certFingerprint != null ? certFingerprint() : this.certFingerprint,
      fingerprintPrefix: fingerprintPrefix != null
          ? fingerprintPrefix()
          : this.fingerprintPrefix,
      bleAddress: bleAddress != null ? bleAddress() : this.bleAddress,
      rssi: rssi != null ? rssi() : this.rssi,
      caps: caps ?? this.caps,
      lanLink: lanLink != null ? lanLink() : this.lanLink,
      isTrusted: isTrusted ?? this.isTrusted,
      lastSeenLan: lastSeenLan != null ? lastSeenLan() : this.lastSeenLan,
      lastSeenBle: lastSeenBle != null ? lastSeenBle() : this.lastSeenBle,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is UnifiedPeer &&
          runtimeType == other.runtimeType &&
          peerId == other.peerId &&
          name == other.name &&
          platform == other.platform &&
          lanIp == other.lanIp &&
          port == other.port &&
          certFingerprint == other.certFingerprint &&
          fingerprintPrefix == other.fingerprintPrefix &&
          bleAddress == other.bleAddress &&
          rssi == other.rssi &&
          caps == other.caps &&
          lanLink == other.lanLink &&
          isTrusted == other.isTrusted;

  @override
  int get hashCode => Object.hash(
        peerId,
        name,
        platform,
        lanIp,
        port,
        certFingerprint,
        fingerprintPrefix,
        bleAddress,
        rssi,
        caps,
        lanLink,
        isTrusted,
      );
}
