import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/app_constants.dart';
import 'socket_error_mapper.dart';

/// Pumps raw file bytes sequentially over a single inline control socket
/// (used for fast tiny transfers `< 2 MB` and legacy single-stream peers)
/// with flush throttling and disk-mutation guards.
Future<void> pumpSingleStream({
  required Socket controlSocket,
  required List<Map<String, dynamic>> fileList,
  required bool Function() isAborted,
  required Object Function() activeAbortError,
  required Future<void> Function(
    Socket socket, {
    required bool Function() isAborted,
  }) flushWithTimeout,
  required void Function(int deltaBytes, String activeFileName) reportBytesSent,
}) async {
  int bytesBuffered = 0;
  int filesBuffered = 0;
  for (final f in fileList) {
    if (isAborted()) throw activeAbortError();
    final File fileToRead = File(f['absPath'] as String);
    final int fileSize = f['size'] as int;
    final String baseName = p.basename(f['path'] as String);
    if (fileSize == 0) {
      reportBytesSent(0, baseName);
      continue;
    }
    int bytesSentForFile = 0;

    if (fileSize <= 64 * 1024) {
      try {
        final bytes = await fileToRead.readAsBytes();
        if (isAborted()) throw activeAbortError();
        if (bytes.length != fileSize) {
          throw "File '${p.basename(f['absPath'] as String)}' changed on disk during transfer.";
        }
        controlSocket.add(bytes);
        bytesSentForFile = bytes.length;
        bytesBuffered += bytes.length;
        filesBuffered++;

        if (bytesBuffered >= AppConstants.socketFlushThresholdBytes ||
            filesBuffered >= AppConstants.socketFlushMaxFrames) {
          await flushWithTimeout(controlSocket, isAborted: isAborted);
          bytesBuffered = 0;
          filesBuffered = 0;
        }
        reportBytesSent(bytes.length, baseName);
      } catch (e) {
        if (isAborted()) throw activeAbortError();
        if (e is SocketException) {
          if (isSocketPeerReset(e)) {
            throw 'Receiver disconnected during transfer.';
          }
          rethrow;
        }
        if (e.toString().contains('reset by peer')) {
          throw 'Receiver disconnected during transfer.';
        }
        rethrow;
      }
    } else {
      final reader = fileToRead.openRead();
      await for (final chunk in reader) {
        if (isAborted()) throw activeAbortError();
        bytesSentForFile += chunk.length;
        if (bytesSentForFile > fileSize) {
          throw "File '${p.basename(f['absPath'] as String)}' grew on disk during transfer.";
        }
        try {
          controlSocket.add(chunk);
          bytesBuffered += chunk.length;
          if (bytesBuffered >= AppConstants.socketFlushThresholdBytes) {
            await flushWithTimeout(controlSocket, isAborted: isAborted);
            bytesBuffered = 0;
            filesBuffered = 0;
          }
        } catch (e) {
          if (isAborted()) throw activeAbortError();
          if (e is SocketException) {
            if (isSocketPeerReset(e)) {
              throw 'Receiver disconnected during transfer.';
            }
            rethrow;
          }
          if (e.toString().contains('reset by peer')) {
            throw 'Receiver disconnected during transfer.';
          }
          rethrow;
        }

        if (isAborted()) throw activeAbortError();
        reportBytesSent(chunk.length, baseName);
      }
      if (bytesSentForFile != fileSize) {
        throw "File '${p.basename(f['absPath'] as String)}' changed on disk during transfer.";
      }
    }
  }
  await flushWithTimeout(controlSocket, isAborted: isAborted);
}
