import 'dart:io';

import '../../fabric/smart_link_evaluator.dart';

/// Filters virtual/VPN/loopback interfaces and identifies active LAN or
/// Direct Hotspot IPv4 addresses for UDP presence discovery.
class NetworkInterfaceFilter {
  NetworkInterfaceFilter._();

  static const List<String> _virtualKeywords = [
    'vbox',
    'vmware',
    'wsl',
    'veth',
    'vethernet',
    'virtual',
    'default switch',
    'pseudo',
    'teredo',
    'bluetooth',
    'tunnel',
    'loopback',
    'host-only',
    'npcap',
    'hyper-v',
    'microsoft',
    'wan miniport',
    'agile',
    'isatap',
    'ras',
    'vmnet',
    'docker',
    'tap',
    'tun',
    'tailscale',
    'zerotier',
    'wireguard',
    'wintun',
    'nordlynx',
    'proton',
    'mullvad',
    'openvpn',
    'hamachi',
    'radmin',
    'utun',
  ];

  static final RegExp _wireguardShortName = RegExp(
    r'(^|[^a-z0-9])wg\d*($|[^a-z0-9])',
  );

  static bool isVirtualInterfaceName(String rawName) {
    final name = rawName.toLowerCase();
    if (_virtualKeywords.any(name.contains)) return true;
    return _wireguardShortName.hasMatch(name);
  }

  static bool isHotspotOrDirectIp(String? ip) =>
      SmartLinkEvaluator.isPrivateDirectLinkIp(ip);

  static bool isHotspotOrDirectAddress(InternetAddress addr) =>
      isHotspotOrDirectIp(addr.address);

  static bool isUsableAddress(InternetAddress addr) {
    final ip = addr.address;
    return !addr.isLoopback &&
        !ip.startsWith('169.254') &&
        !ip.startsWith('127.') &&
        !ip.startsWith('0.');
  }

  static bool hasUsableInterface(Iterable<NetworkInterface> interfaces) {
    return interfaces.any((iface) {
      if (isVirtualInterfaceName(iface.name) &&
          !iface.addresses.any(isHotspotOrDirectAddress)) {
        return false;
      }
      return iface.addresses.any(isUsableAddress);
    });
  }

  static Future<bool> hasActiveLocalNetwork() async {
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      return hasUsableInterface(interfaces);
    } catch (_) {
      return true;
    }
  }
}
