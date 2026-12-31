import 'dart:math';

/// Binary magic header (`'DQC2'`) identifying a Daphq v2 chunk frame.
const int daphqChunkMagic = 0x44514332;

/// Sentinel `fileIndex` indicating clean end-of-stream on a v2 data worker.
const int daphqEofFileIndex = 0xFFFFFFFF;

/// Fixed 20-byte binary frame header (`magic:4 | fileIndex:4 | offset:8 | len:4`).
const int daphqFrameHeaderSize = 20;

/// Default parallel work unit size (512 KB).
const int daphqChunkSizeBytes = 512 * 1024;

/// Maximum permitted v2 frame payload size (8 MB).
const int daphqMaxFramePayloadBytes = 8 * 1024 * 1024;

/// Maximum file/frame payload eligible for the small-frame slab tier (64 KB).
const int daphqSmallFramePayloadBytes = 64 * 1024;

/// Default Windows Winsock `SO_SNDBUF` target for bulk transfer data workers.
/// Windows defaults to a tiny 64 KB send buffer; raising `SO_SNDBUF` to 4 MB
/// avoids TCP window starvation on high-BDP 5GHz/Wi-Fi 6E/2.5GbE links while
/// leaving OS `SO_RCVBUF` auto-tuning (and all Android/Linux buffers) untouched.
const int daphqWindowsDataSendBufferBytes = 4 * 1024 * 1024;

/// Detailed incoming transfer authentication metadata passed to v2 auth handlers.
class TransferAuthRequest {
  final String senderIp;
  final String senderDeviceName;
  final int fileCount;
  final double totalSizeMB;
  final String? senderPeerId;
  final String? senderFingerprint;
  final bool isTls;
  final bool isReverseConnect;
  final bool isIdentityVerified;

  const TransferAuthRequest({
    required this.senderIp,
    required this.senderDeviceName,
    required this.fileCount,
    required this.totalSizeMB,
    this.senderPeerId,
    this.senderFingerprint,
    this.isTls = false,
    this.isReverseConnect = false,
    this.isIdentityVerified = false,
  });
}

/// Signed LAN control-plane message (`role: "direct_control"`) used to bootstrap
/// a Direct 5GHz Wi-Fi P2P / SoftAP link between router-connected peers without
/// requiring Bluetooth.
class DirectControlRequest {
  final String requestId;
  final String senderIp;
  final String senderPeerId;
  final String senderDeviceName;
  final String? senderFingerprint;
  final String action; // 'startHostAndWait' | 'joinHost' | 'teardown' | 'joinFailed'
  final String? ssid;
  final String? psk;
  final String? hostIp;
  final int port;
  final bool useReverseConnect;
  final int? frequencyMhz;
  final String? reverseToken;
  final String? targetRequestId;
  final bool? senderCanHost5g;
  final bool isIdentityVerified;

  const DirectControlRequest({
    required this.requestId,
    required this.senderIp,
    required this.senderPeerId,
    required this.senderDeviceName,
    this.senderFingerprint,
    required this.action,
    this.ssid,
    this.psk,
    this.hostIp,
    this.port = 62004,
    this.useReverseConnect = false,
    this.frequencyMhz,
    this.reverseToken,
    this.targetRequestId,
    this.senderCanHost5g,
    this.isIdentityVerified = false,
  });
}

/// Generates a cryptographically random 32-character hex session/request ID.
String generateTransferSessionId() {
  final rng = Random.secure();
  final buf = StringBuffer();
  for (var i = 0; i < 16; i++) {
    buf.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buf.toString();
}
