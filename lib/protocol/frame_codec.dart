import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'buffered_socket_reader.dart';
import 'transfer_buffer_pool.dart';
import 'protocol_constants.dart';

/// Writes a 20-byte v2 frame header directly into [target] starting at
/// [offsetBytes], avoiding a separate header allocation and socket write.
void writeV2FrameHeaderTo(
  Uint8List target, {
  int offsetBytes = 0,
  required int fileIndex,
  required int fileOffset,
  required int payloadLength,
}) {
  final view = ByteData.sublistView(
    target,
    offsetBytes,
    offsetBytes + daphqFrameHeaderSize,
  );
  view.setUint32(0, daphqChunkMagic, Endian.big);
  view.setUint32(4, fileIndex, Endian.big);
  view.setUint64(8, fileOffset, Endian.big);
  view.setUint32(16, payloadLength, Endian.big);
}

Uint8List buildV2FrameHeader({
  required int fileIndex,
  required int fileOffset,
  required int payloadLength,
}) {
  final bytes = Uint8List(daphqFrameHeaderSize);
  writeV2FrameHeaderTo(
    bytes,
    fileIndex: fileIndex,
    fileOffset: fileOffset,
    payloadLength: payloadLength,
  );
  return bytes;
}

Uint8List buildV2EofFrame() {
  return buildV2FrameHeader(
    fileIndex: daphqEofFileIndex,
    fileOffset: 0,
    payloadLength: 0,
  );
}

/// Zero-copy-overhead framing parser for v2 worker sockets.
Future<void> consumeV2WorkerFrames({
  required BufferedSocketReader reader,
  required Duration chunkTimeout,
  required bool Function() isCancelled,
  required FutureOr<void> Function(
    int fileIndex,
    int offset,
    Uint8List payload,
  ) onChunk,
  ReceiverPayloadBufferPool? bufferPool,
}) async {
  final headerBuf = Uint8List(daphqFrameHeaderSize);
  var headerFilled = 0;

  int currentFileIndex = 0;
  int currentOffset = 0;
  Uint8List? payloadBuf;
  int payloadFilled = 0;
  bool sawEof = false;

  Future<void> processChunkBytes(Uint8List chunk) async {
    var pos = 0;
    while (pos < chunk.length && !sawEof) {
      if (isCancelled()) return;

      if (payloadBuf == null) {
        final need = daphqFrameHeaderSize - headerFilled;
        final take = (chunk.length - pos) < need ? (chunk.length - pos) : need;
        headerBuf.setRange(headerFilled, headerFilled + take, chunk, pos);
        headerFilled += take;
        pos += take;

        if (headerFilled == daphqFrameHeaderSize) {
          final view = ByteData.sublistView(headerBuf);
          final magic = view.getUint32(0, Endian.big);
          if (magic != daphqChunkMagic) {
            throw const FormatException('Corrupt Daphq v2 chunk magic');
          }
          currentFileIndex = view.getUint32(4, Endian.big);
          currentOffset = view.getUint64(8, Endian.big);
          final payloadLen = view.getUint32(16, Endian.big);
          if (payloadLen > daphqMaxFramePayloadBytes) {
            throw const FormatException('Frame payload exceeds limit');
          }
          headerFilled = 0;

          if (currentFileIndex == daphqEofFileIndex && payloadLen == 0) {
            sawEof = true;
            return;
          }
          if (payloadLen == 0) {
            continue;
          }
          // Fast path: full frame payload is already contiguous in `chunk`.
          if (chunk.length - pos >= payloadLen) {
            final completedPayload = Uint8List.sublistView(
              chunk,
              pos,
              pos + payloadLen,
            );
            pos += payloadLen;
            final res = onChunk(
              currentFileIndex,
              currentOffset,
              completedPayload,
            );
            if (res is Future<void>) {
              await res;
            }
            continue;
          }
          payloadBuf = bufferPool != null
              ? bufferPool.acquire(payloadLen)
              : Uint8List(payloadLen);
          payloadFilled = 0;
        }
      } else {
        final need = payloadBuf!.length - payloadFilled;
        final take = (chunk.length - pos) < need ? (chunk.length - pos) : need;
        payloadBuf!.setRange(payloadFilled, payloadFilled + take, chunk, pos);
        payloadFilled += take;
        pos += take;

        if (payloadFilled == payloadBuf!.length) {
          final completedPayload = payloadBuf!;
          payloadBuf = null;
          payloadFilled = 0;
          final res = onChunk(
            currentFileIndex,
            currentOffset,
            completedPayload,
          );
          if (res is Future<void>) {
            await res;
          }
        }
      }
    }
  }

  try {
    final initial = reader.takeLeftover();
    if (initial.isNotEmpty) {
      await processChunkBytes(initial);
    }

    while (!sawEof && !isCancelled()) {
      final syncChunk = reader.tryMoveNextSync();
      if (syncChunk != null) {
        await processChunkBytes(syncChunk);
        continue;
      }
      final hasNext = await reader.moveNext(timeout: chunkTimeout);
      if (!hasNext) break;
      await processChunkBytes(reader.current);
    }

    if (!sawEof && !isCancelled()) {
      throw SocketException(
        (headerFilled > 0 || payloadBuf != null)
            ? 'Worker stream terminated mid-frame'
            : 'Worker stream terminated before EOF frame',
      );
    }
  } finally {
    if (payloadBuf != null && bufferPool != null) {
      bufferPool.release(payloadBuf!);
      payloadBuf = null;
    }
  }
}
