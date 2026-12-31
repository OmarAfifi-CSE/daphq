import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'buffered_socket_reader.dart';
import 'frame_codec.dart';
import 'parallel_file_target.dart';
import 'socket_error_mapper.dart';
import 'transfer_buffer_pool.dart';
import 'transfer_resume_store.dart';

/// Coordinates parallel multi-stream data-worker TCP sockets, bounded
/// write-budget backpressure, out-of-order coalescing, and clean abort/resume.
class ParallelReceiveSession {
  static const int maxActiveFilePumps = 16;

  final String sessionId;
  final String? expectedPeerIp;
  final String? expectedDataToken;
  final int expectedStreams;
  final List<ParallelFileTarget> fileTargets;
  final int totalExpectedBytes;
  final ReceiverWatermarks watermarks;
  final ReceiverPayloadBufferPool bufferPool;
  final Duration chunkTimeout;
  final bool Function() isCancelled;
  final void Function(int bytesDelta, String activeFileName) onProgress;

  final Completer<void> _allWorkersDone = Completer<void>();
  final List<Socket> _workerSockets = <Socket>[];
  final List<Completer<void>> _budgetWaiters = <Completer<void>>[];
  final Set<ParallelFileTarget> _touchedTargets = <ParallelFileTarget>{};
  ServerSocket? fastDataServer;
  StreamSubscription<Socket>? fastDataSub;
  Future<void>? _abortFuture;
  bool _abortRetainedForResume = false;
  int _pendingWriteBytes = 0;
  int _activeFilePumps = 0;
  int _progressTick = 0;
  int _completedWorkers = 0;
  int _connectedWorkers = 0;
  int receivedBytes = 0;
  bool aborted = false;
  bool completedCleanly = false;
  Object? _firstWorkerError;

  bool get shouldFallbackOutOfOrder =>
      _pendingWriteBytes >= watermarks.outOfOrderFallbackBytes;

  ParallelReceiveSession({
    required this.sessionId,
    this.expectedPeerIp,
    this.expectedDataToken,
    required this.expectedStreams,
    required this.fileTargets,
    required this.totalExpectedBytes,
    required this.watermarks,
    required this.bufferPool,
    required this.chunkTimeout,
    required this.isCancelled,
    required this.onProgress,
    int initialReceivedBytes = 0,
  }) : receivedBytes = initialReceivedBytes {
    _allWorkersDone.future.catchError((_) {});
    for (final target in fileTargets) {
      if (target.initialVerifiedOffset > 0 && !target.alreadyFinalizedOnDisk) {
        _touchedTargets.add(target);
      }
    }
  }

  void recordDiskActivity() {
    _progressTick++;
  }

  bool get _hasWriteBudget =>
      _pendingWriteBytes < watermarks.maxPendingWriteBytes &&
      _activeFilePumps < maxActiveFilePumps;

  void _wakeBudgetWaitersIfReady() {
    if (_hasWriteBudget && _budgetWaiters.isNotEmpty) {
      for (final waiter in _budgetWaiters.toList()) {
        if (!waiter.isCompleted) waiter.complete();
      }
      _budgetWaiters.clear();
    }
  }

  Future<void> _reserveWriteBudget(int deltaBytes) async {
    while (!aborted && _firstWorkerError == null && !_hasWriteBudget) {
      final waiter = Completer<void>();
      _budgetWaiters.add(waiter);
      await waiter.future;
    }
    if (aborted || _firstWorkerError != null) return;
    _pendingWriteBytes += deltaBytes;
  }

  int get progressTick => _progressTick;

  void recordProgressTick() {
    _progressTick++;
  }

  void releaseWriteBudget(int deltaBytes) {
    _pendingWriteBytes = (_pendingWriteBytes - deltaBytes).clamp(0, 1 << 30);
    _progressTick++;
    _wakeBudgetWaitersIfReady();
  }

  void onPumpStarted() {
    _activeFilePumps++;
  }

  void onPumpFinished() {
    _activeFilePumps = (_activeFilePumps - 1).clamp(0, 1 << 30);
    _progressTick++;
    _wakeBudgetWaitersIfReady();
  }

  Object? get firstWorkerError => _firstWorkerError;

  void notifyWriteError(Object error) {
    _firstWorkerError ??= error;
    for (final waiter in _budgetWaiters.toList()) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _budgetWaiters.clear();
    if (!_allWorkersDone.isCompleted) {
      _allWorkersDone.completeError(error);
    }
  }

  Future<void> closeFastDataServer() async {
    final sub = fastDataSub;
    fastDataSub = null;
    final srv = fastDataServer;
    fastDataServer = null;
    try {
      await sub?.cancel();
    } catch (_) {}
    try {
      await srv?.close();
    } catch (_) {}
  }

  Future<void> runWorkerConnection({
    required Socket socket,
    required BufferedSocketReader reader,
  }) async {
    suppressUnhandledSocketDone(socket);
    if (aborted ||
        completedCleanly ||
        isCancelled() ||
        _connectedWorkers >= expectedStreams) {
      await reader.cancel();
      socket.destroy();
      return;
    }
    _connectedWorkers++;
    _workerSockets.add(socket);
    reader.updateWatermarks(
      highWaterMarkBytes: watermarks.readerHighWaterMarkBytes,
      lowWaterMarkBytes: watermarks.readerLowWaterMarkBytes,
    );

    try {
      await consumeV2WorkerFrames(
        reader: reader,
        chunkTimeout: chunkTimeout,
        isCancelled: () => aborted || isCancelled(),
        bufferPool: bufferPool,
        onChunk: (int fileIndex, int offset, Uint8List payload) {
          if (aborted || isCancelled() || payload.isEmpty) {
            bufferPool.release(payload);
            return null;
          }
          if (fileIndex < 0 || fileIndex >= fileTargets.length) {
            bufferPool.release(payload);
            throw const FormatException('Invalid fileIndex in frame');
          }
          final target = fileTargets[fileIndex];
          _touchedTargets.add(target);
          try {
            target.validateAndRecordChunk(offset, payload.length);
          } catch (_) {
            bufferPool.release(payload);
            rethrow;
          }
          receivedBytes += payload.length;
          if (!aborted && _firstWorkerError == null && _hasWriteBudget) {
            _pendingWriteBytes += payload.length;
            target.enqueueValidatedChunk(offset, payload);
            onProgress(payload.length, p.basename(target.targetPath));
            return null;
          }
          return () async {
            await _reserveWriteBudget(payload.length);
            if (aborted || _firstWorkerError != null) {
              bufferPool.release(payload);
              if (_firstWorkerError != null) throw _firstWorkerError!;
              return;
            }
            target.enqueueValidatedChunk(offset, payload);
            onProgress(payload.length, p.basename(target.targetPath));
          }();
        },
      );
    } catch (e) {
      notifyWriteError(e);
    } finally {
      await reader.cancel();
      try {
        await socket.close();
      } catch (_) {
        socket.destroy();
      }
      _workerSockets.remove(socket);
      _completedWorkers++;
      if (!aborted &&
          !isCancelled() &&
          _firstWorkerError == null &&
          _completedWorkers >= expectedStreams &&
          !_allWorkersDone.isCompleted) {
        _allWorkersDone.complete();
      }
    }
  }

  Future<void> awaitWorkers({required Duration idleConnectTimeout}) async {
    Timer? connectWatchdog;
    if (_connectedWorkers < expectedStreams) {
      connectWatchdog = Timer(idleConnectTimeout, () {
        if (_connectedWorkers < expectedStreams && !_allWorkersDone.isCompleted) {
          _allWorkersDone.completeError(
            TimeoutException(
              'Missing data workers ($_connectedWorkers/$expectedStreams connected)',
            ),
          );
        }
      });
    }
    try {
      await _allWorkersDone.future;
    } finally {
      connectWatchdog?.cancel();
      await closeFastDataServer();
    }
  }

  Future<void> finalizeAndVerify() async {
    try {
      for (final target in fileTargets) {
        if (target.targetSize == 0) continue;
        await target.awaitPendingWrites();
        if (!target.isFinalized) {
          throw 'Transfer incomplete for ${p.basename(target.targetPath)}';
        }
      }
      if (receivedBytes < totalExpectedBytes) {
        throw 'Incomplete multi-stream payload ($receivedBytes / $totalExpectedBytes)';
      }
      completedCleanly = true;
    } finally {
      bufferPool.clear();
    }
  }

  bool get abortedForResume => _abortRetainedForResume;

  /// Non-destructive handoff teardown used when an unused background isolate
  /// session yields to a main-isolate fallback session on primary port 62004.
  /// Closes sockets and frees buffers WITHOUT deleting pre-existing resumed
  /// `.daphq-partial` / `.daphq-resume` files on disk.
  Future<void> disposeForHandoff() async {
    aborted = true;
    _abortRetainedForResume = false;
    if (!_allWorkersDone.isCompleted) {
      _allWorkersDone.complete();
    }
    for (final waiter in _budgetWaiters.toList()) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _budgetWaiters.clear();
    await closeFastDataServer();
    for (final s in _workerSockets.toList()) {
      try {
        s.destroy();
      } catch (_) {}
    }
    _workerSockets.clear();
    for (final target in _touchedTargets.toList(growable: false)) {
      try {
        await target.closeWithoutDiskCleanup();
      } catch (_) {}
    }
    bufferPool.clear();
  }

  Future<void> abort({bool retainForResume = false}) {
    final existing = _abortFuture;
    if (existing != null) {
      if (!retainForResume && _abortRetainedForResume) {
        _abortRetainedForResume = false;
        final cleanup = existing.then((_) async {
          for (final target in _touchedTargets.toList(growable: false)) {
            if (!target.isFinalized) {
              await TransferResumeStore.deletePartialAndManifest(
                target.partialPath,
              );
            }
          }
        });
        _abortFuture = cleanup;
        return cleanup;
      }
      return existing;
    }

    aborted = true;
    _abortRetainedForResume = retainForResume;
    if (!_allWorkersDone.isCompleted) {
      _allWorkersDone.completeError(
        retainForResume
            ? const SocketException('Connection interrupted during transfer')
            : 'Transfer Cancelled',
      );
    }
    for (final waiter in _budgetWaiters.toList()) {
      if (!waiter.isCompleted) waiter.complete();
    }
    _budgetWaiters.clear();
    for (final ws in _workerSockets.toList()) {
      try {
        ws.destroy();
      } catch (_) {}
    }
    _workerSockets.clear();
    for (final target in _touchedTargets) {
      target.markAborted();
    }

    final future = () async {
      await closeFastDataServer();
      final touched = _touchedTargets.toList(growable: false);
      for (final target in touched) {
        await target.abortAndCleanup(retainForResume: retainForResume);
      }
      bufferPool.clear();
    }();
    _abortFuture = future;
    return future;
  }
}
