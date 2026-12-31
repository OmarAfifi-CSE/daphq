import 'dart:async';
import 'dart:io';

/// Marks [socket.done] as observed so tearing down a socket with buffered
/// writes (via `destroy()` or mid-flight peer reset) never leaks an unhandled
/// `SocketException` into the Dart Root Zone. Explicit `flush()` and `close()`
/// calls still observe and propagate socket write errors normally.
void suppressUnhandledSocketDone(Socket socket) {
  unawaited(socket.done.then<void>((_) {}, onError: (_) {}));
}

/// Reads [socket.remoteAddress.address] safely without throwing synchronously
/// when a newly accepted socket was already reset by the peer before the
/// accept callback ran (`getpeername` -> `ENOTCONN` / `WSAENOTCONN`).
String? trySocketRemoteIp(Socket socket) {
  try {
    return socket.remoteAddress.address;
  } catch (_) {
    return null;
  }
}

/// Returns `true` when [e] represents a peer-initiated TCP reset or broken pipe.
bool isSocketPeerReset(SocketException e) {
  final osError = e.osError?.errorCode;
  return osError == 104 ||
      osError == 10054 ||
      osError == 32 ||
      e.message.toLowerCase().contains('connection reset by peer');
}

/// Maps a sender-side [SocketException] to a clear user-facing error message.
String mapSenderSocketError(SocketException e, {required String peerLabel}) {
  final msg = e.message.toLowerCase();
  final osError = e.osError?.errorCode;

  if (osError == 111 ||
      osError == 10061 ||
      msg.contains('connection refused')) {
    return "$peerLabel isn't ready to receive yet. Make sure Daphq is open and discoverable on $peerLabel.";
  } else if (osError == 113 ||
      osError == 112 ||
      osError == 10060 ||
      osError == 10065) {
    return "Couldn't reach $peerLabel. Make sure both devices are connected to the same Wi-Fi or Hotspot.";
  } else if (osError == 101 ||
      osError == 10051 ||
      osError == 10053 ||
      osError == 10050 ||
      msg.contains('network is unreachable') ||
      msg.contains('software caused connection abort')) {
    return 'Wi-Fi connection was interrupted. Please reconnect and try again.';
  } else if (isSocketPeerReset(e)) {
    return 'Transfer cancelled by $peerLabel.';
  } else {
    return 'Connection lost with $peerLabel. Please check your Wi-Fi or Hotspot and try again.';
  }
}

/// Maps a receiver-side [SocketException] to a clear user-facing error message.
String mapReceiverSocketError(SocketException e, {required String peerLabel}) {
  if (isSocketPeerReset(e)) {
    return 'Transfer cancelled by $peerLabel.';
  }
  return 'Connection lost. Please check your Wi-Fi or Hotspot connection.';
}
