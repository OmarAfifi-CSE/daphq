import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/app_constants.dart';
import '../core/storage/atomic_file_writer.dart';
import 'buffered_socket_reader.dart';
import 'receive_path_planner.dart';

/// Single-stream inline receiver and atomic disk-write helpers (used for fast
/// tiny transfers `< 2 MB`, zero-byte files, and legacy single-stream peers).
class SingleStreamReceiver {
  SingleStreamReceiver._();

  static Future<void> safeDeleteFileAsync(String path) =>
      AtomicFileWriter.safeDeleteFile(path);

  static Future<void> finalizeBufferedFile({
    required String partialPath,
    required String targetPath,
    required Uint8List bytes,
    required bool Function() isCancelled,
    required Set<String> activePartialPaths,
  }) async {
    final pf = File(partialPath);
    try {
      if (isCancelled()) {
        await safeDeleteFileAsync(partialPath);
        return;
      }
      await pf.writeAsBytes(bytes, flush: false);
      if (isCancelled()) {
        await safeDeleteFileAsync(partialPath);
        return;
      }
      await pf.rename(targetPath);
    } catch (_) {
      await safeDeleteFileAsync(partialPath);
      rethrow;
    } finally {
      activePartialPaths.remove(partialPath);
    }
  }

  static Future<void> finalizeStreamedFile({
    required IOSink sink,
    required String partialPath,
    required String targetPath,
    required bool Function() isCancelled,
    required Set<String> activePartialPaths,
    required void Function(String partialPath) onPartialCleared,
  }) async {
    final pf = File(partialPath);
    try {
      await sink.close();
      if (isCancelled()) {
        await safeDeleteFileAsync(partialPath);
        return;
      }
      await pf.rename(targetPath);
    } catch (_) {
      await safeDeleteFileAsync(partialPath);
      rethrow;
    } finally {
      onPartialCleared(partialPath);
      activePartialPaths.remove(partialPath);
    }
  }

  static Future<int> drainZeroByteFiles({
    required List<dynamic> files,
    required int currentFileIndex,
    required String saveDirectory,
    required Set<String> createdDirs,
    required List<Future<void>> closeFutures,
    required bool Function() isCancelled,
    required String Function() cancelMessage,
    required Set<String> activePartialPaths,
  }) async {
    while (currentFileIndex < files.length &&
        (files[currentFileIndex]['size'] as int) == 0) {
      if (isCancelled()) {
        throw cancelMessage();
      }
      final zeroMeta = files[currentFileIndex];
      final zeroPath = ReceivePathPlanner.resolveContainmentCheckedPath(
        saveDirectory,
        zeroMeta['path'] as String,
      );
      final parentPath = p.dirname(zeroPath);
      if (!createdDirs.contains(parentPath)) {
        await Directory(parentPath).create(recursive: true);
        createdDirs.add(parentPath);
      }
      final partialPath = '$zeroPath.daphq-partial';
      activePartialPaths.add(partialPath);
      closeFutures.add(
        finalizeBufferedFile(
          partialPath: partialPath,
          targetPath: zeroPath,
          bytes: Uint8List(0),
          isCancelled: isCancelled,
          activePartialPaths: activePartialPaths,
        ),
      );
      if (closeFutures.length >= 64) {
        await Future.wait(closeFutures);
        closeFutures.clear();
      }
      currentFileIndex++;
    }
    return currentFileIndex;
  }

  /// Receives all files sequentially on a single v1 (or 1-stream) socket,
  /// returning total bytes received.
  static Future<int> receive({
    required BufferedSocketReader reader,
    required Uint8List initialPayload,
    required List<dynamic> rawFiles,
    required int totalExpectedBytes,
    required String saveDirectory,
    required Set<String> createdDirs,
    required List<Future<void>> closeFutures,
    required Set<String> activePartialPaths,
    required bool Function() isCancelled,
    required String Function() cancelMessage,
    required String senderLabel,
    required void Function(IOSink? sink) setActiveSink,
    required void Function(String? partialPath) setActivePartialPath,
    required void Function(String partialPath) clearActivePartialPathIfSame,
    required void Function(int deltaBytes, String fileName) onBytesReceived,
    required void Function() onFinalizing,
  }) async {
    int received = 0;
    int currentFileIndex = await drainZeroByteFiles(
      files: rawFiles,
      currentFileIndex: 0,
      saveDirectory: saveDirectory,
      createdDirs: createdDirs,
      closeFutures: closeFutures,
      isCancelled: isCancelled,
      cancelMessage: cancelMessage,
      activePartialPaths: activePartialPaths,
    );

    int bytesReadForCurrentFile = 0;
    IOSink? currentSink;
    BytesBuilder? currentBuffer;
    String? currentSavePath;
    String? currentPartialPath;

    Future<void> processPayloadChunk(Uint8List chunk) async {
      int offset = 0;
      while (offset < chunk.length &&
          currentFileIndex < rawFiles.length &&
          !isCancelled()) {
        final fileMeta = rawFiles[currentFileIndex];
        final int targetSize = fileMeta['size'] as int;

        if (currentSink == null && currentBuffer == null) {
          bytesReadForCurrentFile = 0;
          final savePath = ReceivePathPlanner.resolveContainmentCheckedPath(
            saveDirectory,
            fileMeta['path'] as String,
          );
          final parentPath = p.dirname(savePath);
          if (!createdDirs.contains(parentPath)) {
            Directory(parentPath).createSync(recursive: true);
            createdDirs.add(parentPath);
          }

          currentSavePath = savePath;
          currentPartialPath = '$savePath.daphq-partial';

          if (targetSize <= 512 * 1024) {
            currentBuffer = BytesBuilder(copy: false);
          } else {
            setActivePartialPath(currentPartialPath);
            activePartialPaths.add(currentPartialPath!);
            currentSink = File(currentPartialPath!).openWrite();
            setActiveSink(currentSink);
          }
        }

        final int remainingInChunk = chunk.length - offset;
        final int bytesNeeded = targetSize - bytesReadForCurrentFile;
        final int bytesToProcess = remainingInChunk <= bytesNeeded
            ? remainingInChunk
            : bytesNeeded;

        if (bytesToProcess > 0) {
          final slice = Uint8List.sublistView(
            chunk,
            offset,
            offset + bytesToProcess,
          );
          if (currentBuffer != null) {
            currentBuffer!.add(slice);
          } else if (currentSink != null) {
            currentSink!.add(slice);
          }
          bytesReadForCurrentFile += bytesToProcess;
          received += bytesToProcess;
          offset += bytesToProcess;
          onBytesReceived(
            bytesToProcess,
            p.basename(fileMeta['path'] as String),
          );
        }

        if (bytesReadForCurrentFile == targetSize) {
          final String targetPath = currentSavePath!;
          final String partialPath = currentPartialPath!;
          currentSavePath = null;
          currentPartialPath = null;

          if (currentBuffer != null) {
            final bufferToSave = currentBuffer!;
            currentBuffer = null;
            activePartialPaths.add(partialPath);
            closeFutures.add(
              finalizeBufferedFile(
                partialPath: partialPath,
                targetPath: targetPath,
                bytes: bufferToSave.takeBytes(),
                isCancelled: isCancelled,
                activePartialPaths: activePartialPaths,
              ),
            );
          } else if (currentSink != null) {
            final sinkToClose = currentSink!;
            currentSink = null;
            setActiveSink(null);
            closeFutures.add(
              finalizeStreamedFile(
                sink: sinkToClose,
                partialPath: partialPath,
                targetPath: targetPath,
                isCancelled: isCancelled,
                activePartialPaths: activePartialPaths,
                onPartialCleared: clearActivePartialPathIfSame,
              ),
            );
          }

          if (closeFutures.length >= 64) {
            await Future.wait(closeFutures);
            closeFutures.clear();
          }

          bytesReadForCurrentFile = 0;
          currentFileIndex++;

          currentFileIndex = await drainZeroByteFiles(
            files: rawFiles,
            currentFileIndex: currentFileIndex,
            saveDirectory: saveDirectory,
            createdDirs: createdDirs,
            closeFutures: closeFutures,
            isCancelled: isCancelled,
            cancelMessage: cancelMessage,
            activePartialPaths: activePartialPaths,
          );
        }
      }
    }

    if (currentFileIndex < rawFiles.length) {
      if (initialPayload.isNotEmpty) {
        await processPayloadChunk(initialPayload);
      }

      while (currentFileIndex < rawFiles.length && !isCancelled()) {
        final hasNext = await reader.moveNext(
          timeout: const Duration(
            seconds: AppConstants.payloadChunkTimeoutSeconds,
          ),
        );
        if (!hasNext) break;
        await processPayloadChunk(reader.current);
      }
    }

    if (isCancelled()) {
      if (currentSink != null) {
        final sink = currentSink;
        currentSink = null;
        setActiveSink(null);
        try {
          await sink!.close();
        } catch (_) {}
      }
      throw cancelMessage();
    }

    if (received < totalExpectedBytes) {
      if (currentSink != null) {
        final sink = currentSink;
        currentSink = null;
        setActiveSink(null);
        try {
          await sink!.close();
        } catch (_) {}
      }
      currentBuffer = null;
      throw 'Transfer cancelled by $senderLabel';
    }

    if (currentFileIndex < rawFiles.length &&
        (currentBuffer != null || currentSink != null)) {
      final int targetSize = rawFiles[currentFileIndex]['size'] as int;
      if (bytesReadForCurrentFile == targetSize &&
          currentSavePath != null &&
          currentPartialPath != null) {
        final String targetPath = currentSavePath!;
        final String partialPath = currentPartialPath!;
        currentSavePath = null;
        currentPartialPath = null;

        if (currentBuffer != null) {
          final bufferToSave = currentBuffer!;
          currentBuffer = null;
          activePartialPaths.add(partialPath);
          closeFutures.add(
            finalizeBufferedFile(
              partialPath: partialPath,
              targetPath: targetPath,
              bytes: bufferToSave.takeBytes(),
              isCancelled: isCancelled,
              activePartialPaths: activePartialPaths,
            ),
          );
        } else if (currentSink != null) {
          final sinkToClose = currentSink!;
          currentSink = null;
          setActiveSink(null);
          closeFutures.add(
            finalizeStreamedFile(
              sink: sinkToClose,
              partialPath: partialPath,
              targetPath: targetPath,
              isCancelled: isCancelled,
              activePartialPaths: activePartialPaths,
              onPartialCleared: clearActivePartialPathIfSame,
            ),
          );
        }
        currentFileIndex++;
      }
    }

    currentFileIndex = await drainZeroByteFiles(
      files: rawFiles,
      currentFileIndex: currentFileIndex,
      saveDirectory: saveDirectory,
      createdDirs: createdDirs,
      closeFutures: closeFutures,
      isCancelled: isCancelled,
      cancelMessage: cancelMessage,
      activePartialPaths: activePartialPaths,
    );
    if (currentFileIndex < rawFiles.length) {
      throw 'Transfer cancelled by $senderLabel';
    }

    if (closeFutures.isNotEmpty) {
      onFinalizing();
      await Future.wait(closeFutures);
      closeFutures.clear();
    }
    return received;
  }
}
