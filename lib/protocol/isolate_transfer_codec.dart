import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Message & command type tags shared between Main Isolate controllers and
/// background transfer worker isolates.
class IsolateTransferMsg {
  IsolateTransferMsg._();

  // Isolate -> Main events
  static const String ready = 'ready';
  static const String progress = 'progress';
  static const String tick = 'tick';
  static const String workerConnected = 'workerConnected';
  static const String partialAdded = 'partialAdded';
  static const String partialRemoved = 'partialRemoved';
  static const String partialRetained = 'partialRetained';
  static const String finalizing = 'finalizing';
  static const String done = 'done';
  static const String error = 'error';
  static const String aborted = 'aborted';
  static const String fallbackToMain = 'fallbackToMain';

  // Main -> Isolate commands
  static const String cmdStart = 'start';
  static const String cmdKeepalive = 'keepalive';
  static const String cmdAbort = 'abort';
  static const String cmdFallbackToMain = 'fallbackToMain';
}

/// Builds a fresh [SecurityContext] inside a background isolate directly from
/// PEM certificate/key strings without disk I/O.
SecurityContext createServerSecurityContextFromPem({
  required String certificatePem,
  required String privateKeyPem,
}) {
  final context = SecurityContext();
  context.useCertificateChainBytes(utf8.encode(certificatePem));
  context.usePrivateKeyBytes(utf8.encode(privateKeyPem));
  return context;
}

/// Encodes an error thrown inside a background isolate into a plain sendable
/// map that preserves exact `SocketException`/`OSError`, `TimeoutException`,
/// `HandshakeException`, `PathAccessException`, and `String` semantics across
/// isolate boundaries.
Map<String, dynamic> encodeIsolateTransferError(Object error) {
  if (error is SocketException) {
    return <String, dynamic>{
      'errorKind': 'socket',
      'message': error.message,
      'osErrorMessage': error.osError?.message,
      'osErrorCode': error.osError?.errorCode,
    };
  }
  if (error is TimeoutException) {
    return <String, dynamic>{
      'errorKind': 'timeout',
      'message': error.message ?? 'Timed out',
    };
  }
  if (error is HandshakeException) {
    return <String, dynamic>{
      'errorKind': 'handshake',
      'message': error.message,
      'osErrorMessage': error.osError?.message,
      'osErrorCode': error.osError?.errorCode,
    };
  }
  if (error is TlsException) {
    return <String, dynamic>{
      'errorKind': 'tls',
      'message': error.message,
      'osErrorMessage': error.osError?.message,
      'osErrorCode': error.osError?.errorCode,
    };
  }
  if (error is PathAccessException) {
    return <String, dynamic>{
      'errorKind': 'pathAccess',
      'path': error.path,
      'message': error.message,
      'osErrorMessage': error.osError?.message,
      'osErrorCode': error.osError?.errorCode,
    };
  }
  return <String, dynamic>{
    'errorKind': 'generic',
    'message': error.toString(),
  };
}

/// Reconstructs an error encoded by [encodeIsolateTransferError] on the main
/// isolate so existing error-mapping, retry, and fallback logic behaves
/// identically to in-process execution.
Object decodeIsolateTransferError(Map<String, dynamic> map) {
  final String kind = (map['errorKind'] as String?) ?? 'generic';
  final String message = (map['message'] as String?) ?? 'Transfer failed';
  switch (kind) {
    case 'socket':
      final int? osCode = (map['osErrorCode'] as num?)?.toInt();
      final String? osMsg = map['osErrorMessage'] as String?;
      final OSError? osError = (osCode != null || osMsg != null)
          ? OSError(osMsg ?? '', osCode ?? OSError.noErrorCode)
          : null;
      return SocketException(message, osError: osError);
    case 'timeout':
      return TimeoutException(message);
    case 'handshake':
      final int? osCode = (map['osErrorCode'] as num?)?.toInt();
      final String? osMsg = map['osErrorMessage'] as String?;
      final OSError? osError = (osCode != null || osMsg != null)
          ? OSError(osMsg ?? '', osCode ?? OSError.noErrorCode)
          : null;
      return HandshakeException(message, osError);
    case 'tls':
      final int? osCode = (map['osErrorCode'] as num?)?.toInt();
      final String? osMsg = map['osErrorMessage'] as String?;
      final OSError? osError = (osCode != null || osMsg != null)
          ? OSError(osMsg ?? '', osCode ?? OSError.noErrorCode)
          : null;
      return TlsException(message, osError);
    case 'pathAccess':
      final String path = (map['path'] as String?) ?? '';
      final int? osCode = (map['osErrorCode'] as num?)?.toInt();
      final String? osMsg = map['osErrorMessage'] as String?;
      return PathAccessException(
        path,
        OSError(osMsg ?? '', osCode ?? OSError.noErrorCode),
        message,
      );
    default:
      return message;
  }
}
