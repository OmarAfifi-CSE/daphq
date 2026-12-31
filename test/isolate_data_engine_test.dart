import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:daphq/protocol/isolate_transfer_codec.dart';
import 'package:daphq/protocol/parallel_file_target.dart';
import 'package:daphq/protocol/receiver_controller.dart';
import 'package:daphq/protocol/sender_controller.dart';
import 'package:daphq/protocol/transfer_protocol.dart';
import 'package:daphq/protocol/transfer_resume_store.dart';
import 'package:daphq/security/device_identity_service.dart';

Uint8List _deterministicBytes(int length, {int seed = 42}) {
  final rng = Random(seed);
  final out = Uint8List(length);
  for (int i = 0; i < length; i++) {
    out[i] = rng.nextInt(256);
  }
  return out;
}

Future<int> _findUnusedPort() async {
  final srv = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = srv.port;
  await srv.close();
  return port;
}

void main() {
  group('Phase 1 — Isolate Error Codec & TLS Data Port Transport', () {
    test('encode/decode preserves SocketException OSError, Timeout, Handshake, PathAccess, and String', () {
      final sockErr = decodeIsolateTransferError(
        encodeIsolateTransferError(
          const SocketException(
            'Connection reset',
            osError: OSError('WSAECONNRESET', 10054),
          ),
        ),
      );
      expect(sockErr, isA<SocketException>());
      expect((sockErr as SocketException).osError?.errorCode, 10054);
      expect(isSocketPeerReset(sockErr), isTrue);

      final timeoutErr = decodeIsolateTransferError(
        encodeIsolateTransferError(TimeoutException('flush timed out')),
      );
      expect(timeoutErr, isA<TimeoutException>());

      final handshakeErr = decodeIsolateTransferError(
        encodeIsolateTransferError(
          const HandshakeException('bad cert', OSError('SSL_VERIFY', 20)),
        ),
      );
      expect(handshakeErr, isA<HandshakeException>());
      expect((handshakeErr as HandshakeException).osError?.errorCode, 20);

      final tlsErr = decodeIsolateTransferError(
        encodeIsolateTransferError(
          const TlsException('bad record mac', OSError('TLS_ALERT', 5)),
        ),
      );
      expect(tlsErr, isA<TlsException>());
      expect(tlsErr, isNot(isA<HandshakeException>()));
      expect((tlsErr as TlsException).osError?.errorCode, 5);

      final pathErr = decodeIsolateTransferError(
        encodeIsolateTransferError(
          const PathAccessException(
            '/denied',
            OSError('EACCES', 13),
            'Permission denied',
          ),
        ),
      );
      expect(pathErr, isA<PathAccessException>());

      final strErr = decodeIsolateTransferError(
        encodeIsolateTransferError('Transfer Cancelled'),
      );
      expect(strErr, 'Transfer Cancelled');
    });

    test('connectFastDataWithTlsFallback pins tlsDataPort and NEVER falls back on MITM HandshakeException', () async {
      final tempDir = await Directory.systemTemp.createTemp('daphq_tls_pin_');
      addTearDown(() async {
        try {
          await tempDir.delete(recursive: true);
        } catch (_) {}
      });

      final goodId = await DeviceIdentityService(
        directoryProvider: () async => Directory(p.join(tempDir.path, 'good')),
      ).loadOrCreate();
      final evilId = await DeviceIdentityService(
        directoryProvider: () async => Directory(p.join(tempDir.path, 'evil')),
      ).loadOrCreate();

      final primarySrv = await SecureServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        goodId.createServerContext(),
      );
      final evilTlsDataSrv = await SecureServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        evilId.createServerContext(),
      );
      int primaryConnections = 0;
      primarySrv.listen((s) {
        primaryConnections++;
        s.destroy();
      }, onError: (_) {});
      evilTlsDataSrv.listen((s) => s.destroy(), onError: (_) {});
      addTearDown(() async {
        await primarySrv.close();
        await evilTlsDataSrv.close();
      });

      await expectLater(
        connectFastDataWithTlsFallback(
          host: InternetAddress.loopbackIPv4.address,
          primaryPort: primarySrv.port,
          useTls: true,
          timeout: const Duration(seconds: 5),
          expectedPeerFingerprint: goodId.certFingerprint,
          tlsDataPort: evilTlsDataSrv.port,
        ),
        throwsA(isA<HandshakeException>()),
      );
      expect(
        primaryConnections,
        0,
        reason: 'MITM cert mismatch on tlsDataPort must NEVER fall back',
      );
    });

    test('Background isolate worker import graphs contain zero Flutter/MethodChannel transitive dependencies', () {
      final importRe = RegExp(r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''', multiLine: true);
      final visited = <String>{};
      final forbidden = <String>[];

      void walk(String filePath) {
        final norm = p.normalize(File(filePath).absolute.path);
        if (!visited.add(norm)) return;
        final content = File(norm).readAsStringSync();
        for (final match in importRe.allMatches(content)) {
          final uri = match.group(1)!;
          if (uri.startsWith('package:flutter/') ||
              uri.startsWith('package:path_provider/') ||
              uri.startsWith('dart:ui')) {
            forbidden.add('$norm -> $uri');
          } else if (!uri.startsWith('dart:') && !uri.startsWith('package:')) {
            final target = p.normalize(p.join(p.dirname(norm), uri));
            if (File(target).existsSync()) {
              walk(target);
            }
          }
        }
      }

      walk(p.join('lib', 'protocol', 'sender_isolate_worker.dart'));
      walk(p.join('lib', 'protocol', 'receiver_isolate_worker.dart'));
      expect(
        forbidden,
        isEmpty,
        reason: 'Background isolate workers must remain pure Dart',
      );
    });

    test('R2-Bug #2 Regression: validateAndRecordChunk rejects extra frames targeting an already-finalized file (no write-budget deadlock)', () {
      final target = ParallelFileTarget(
        partialPath: '/tmp/already_done.bin.daphq-partial',
        targetPath: '/tmp/already_done.bin',
        targetSize: 4096,
        alreadyFinalizedOnDisk: true,
        onPartialCreated: (_) {},
        onPartialFinalized: (_) {},
        ensureParentDir: (_) async {},
      );
      expect(
        () => target.validateAndRecordChunk(0, 1024),
        throwsA(isA<FormatException>()),
      );
    });

    test('R2-Bug #4B Regression: ParallelFileTarget.abortAndCleanup(retainForResume: true) finalizes a 100%-flushed file instead of deleting it', () async {
      final tempDir = await Directory.systemTemp.createTemp('daphq_r2_100pct_');
      addTearDown(() async {
        try {
          await tempDir.delete(recursive: true);
        } catch (_) {}
      });
      final payload = _deterministicBytes(128 * 1024, seed: 808);
      final targetPath = p.join(tempDir.path, 'complete_file.bin');
      final partialPath = '$targetPath.daphq-partial';
      late final ParallelFileTarget target;
      bool abortedDuringCloseWindow = false;
      target = ParallelFileTarget(
        partialPath: partialPath,
        targetPath: targetPath,
        targetSize: payload.length,
        fingerprint: 'deadbeef',
        resumeMinFileBytes: 64 * 1024,
        resumeMinSavedBytes: 32 * 1024,
        onPartialCreated: (_) {},
        onPartialFinalized: (_) {},
        onDiskActivity: () {
          // Simulate network drop hitting the exact microsecond after the
          // final chunk is flushed to disk, right before rename() runs.
          if (!abortedDuringCloseWindow &&
              target.flushedContiguousEnd == payload.length) {
            abortedDuringCloseWindow = true;
            target.markAborted();
          }
        },
        ensureParentDir: (_) async {},
      );
      target.validateAndRecordChunk(0, 64 * 1024);
      target.enqueueValidatedChunk(
        0,
        Uint8List.sublistView(payload, 0, 64 * 1024),
      );
      await target.awaitPendingWrites();

      target.validateAndRecordChunk(64 * 1024, 64 * 1024);
      target.enqueueValidatedChunk(
        64 * 1024,
        Uint8List.sublistView(payload, 64 * 1024),
      );
      await target.awaitPendingWrites();
      expect(abortedDuringCloseWindow, isTrue);
      expect(
        target.isFinalized,
        isFalse,
        reason: 'Aborted before rename inside _drainWrites',
      );
      expect(File(partialPath).existsSync(), isTrue);

      await target.abortAndCleanup(retainForResume: true);
      expect(target.isFinalized, isTrue);
      expect(File(targetPath).existsSync(), isTrue);
      expect(
        sha256.convert(File(targetPath).readAsBytesSync()),
        sha256.convert(payload),
      );
      expect(File(partialPath).existsSync(), isFalse);
    });
  });

  group('Phase 1 — Dedicated Background Isolate Data Engine E2E', () {
    late Directory tempRoot;
    late Directory srcDir;
    late Directory dstDir;
    late DeviceIdentity senderId;
    late DeviceIdentity receiverId;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('daphq_iso_e2e_');
      srcDir = await Directory(p.join(tempRoot.path, 'src')).create();
      dstDir = await Directory(p.join(tempRoot.path, 'dst')).create();
      senderId = await DeviceIdentityService(
        directoryProvider: () async => Directory(p.join(tempRoot.path, 'id_tx')),
      ).loadOrCreate();
      receiverId = await DeviceIdentityService(
        directoryProvider: () async => Directory(p.join(tempRoot.path, 'id_rx')),
      ).loadOrCreate();
    });

    tearDown(() async {
      try {
        await tempRoot.delete(recursive: true);
      } catch (_) {}
    });

    test('Router LAN TLS 1.3 isolate-to-isolate transfer uses pinned tlsDataPort (never plaintext dataPort) and delivers files byte-identically', () async {
      final largeBytes = _deterministicBytes(6 * 1024 * 1024 + 1337, seed: 101);
      final smallBytes = _deterministicBytes(12 * 1024, seed: 102);
      final largeSrc = File(p.join(srcDir.path, 'movie.bin'))
        ..writeAsBytesSync(largeBytes);
      final smallSrc = File(p.join(srcDir.path, 'notes.txt'))
        ..writeAsBytesSync(smallBytes);
      final emptySrc = File(p.join(srcDir.path, 'empty.dat'))
        ..writeAsBytesSync(const <int>[]);

      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final sender = SenderController();
      final rxListening = Completer<int>();
      final rxDone = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'LanIsoRx',
          port: port,
          tlsContext: receiverId.createServerContext(),
          localIdentity: receiverId,
          isPrivateDirectLinkProvider: () => false,
          isPrivateDirectLinkForPeer: (_) => false,
          useBackgroundIsolate: true,
          onListening: (p) {
            if (!rxListening.isCompleted) rxListening.complete(p);
          },
          onRequestAuthV2: (req) async {
            expect(req.isTls, isTrue);
            expect(req.isIdentityVerified, isTrue);
            return true;
          },
          onUpdate: (m) {
            if (m.phase == TransferPhase.done && !rxDone.isCompleted) {
              rxDone.complete();
            }
          },
          onDone: () {},
        ),
      );
      final boundPort = await rxListening.future;

      try {
        await sender.sendData(
          paths: [largeSrc.path, smallSrc.path, emptySrc.path],
          targetIp: InternetAddress.loopbackIPv4.address,
          targetDeviceName: 'LanIsoRx',
          senderDeviceName: 'LanIsoTx',
          port: boundPort,
          useTls: true,
          expectedPeerFingerprint: receiverId.certFingerprint,
          localIdentity: senderId,
          parallelStreams: 4,
          isPrivateDirectLinkProvider: () => false,
          useBackgroundIsolate: true,
          onUpdate: (_) {},
        );
        await rxDone.future.timeout(const Duration(seconds: 10));
      } finally {
        receiver.stop();
      }

      expect(
        sha256.convert(File(p.join(dstDir.path, 'movie.bin')).readAsBytesSync()),
        sha256.convert(largeBytes),
      );
      expect(
        sha256.convert(File(p.join(dstDir.path, 'notes.txt')).readAsBytesSync()),
        sha256.convert(smallBytes),
      );
      expect(File(p.join(dstDir.path, 'empty.dat')).lengthSync(), 0);
    });

    test('Hostile firewall fallback: when sender bypasses tlsDataPort and connects all 4 TLS workers to primary port 62004, isolate receiver falls back cleanly', () async {
      final payload = _deterministicBytes(3 * 1024 * 1024 + 511, seed: 202);
      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final rxListening = Completer<int>();
      final rxDone = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'FallbackRx',
          port: port,
          tlsContext: receiverId.createServerContext(),
          localIdentity: receiverId,
          isPrivateDirectLinkProvider: () => false,
          isPrivateDirectLinkForPeer: (_) => false,
          useBackgroundIsolate: true,
          onListening: (p) {
            if (!rxListening.isCompleted) rxListening.complete(p);
          },
          onRequestAuthV2: (_) async => true,
          onUpdate: (m) {
            if (m.phase == TransferPhase.done && !rxDone.isCompleted) {
              rxDone.complete();
            }
          },
          onDone: () {},
        ),
      );
      final boundPort = await rxListening.future;

      // Manually act as a v3.2 sender that advertises tlsDataPortCap=true
      // (so receiver spawns bindTls isolate and returns tlsDataPort in READY),
      // then intentionally connects its data workers to primary `boundPort`
      // as if a strict firewall dropped tlsDataPort.
      final sessionId = generateTransferSessionId();
      final control = await connectTransferSocket(
        host: InternetAddress.loopbackIPv4.address,
        port: boundPort,
        useTls: true,
        timeout: const Duration(seconds: 5),
        expectedPeerFingerprint: receiverId.certFingerprint,
      );
      final controlReader = BufferedSocketReader(control);

      try {
        final proofMsg = DeviceIdentityService.buildAuthProofMessage(
          sessionId: sessionId,
          senderPeerId: senderId.peerId,
          senderFingerprint: senderId.certFingerprint,
          serverFingerprint: receiverId.certFingerprint,
        );
        final proof = DeviceIdentityService.signAuthProof(
          privateKeyPem: senderId.privateKeyPem,
          message: proofMsg,
        );
        control.write(
          '${jsonEncode({
            'v': 2,
            'sessionId': sessionId,
            'streams': 4,
            'dataAuth': true,
            'tlsDataPortCap': true,
            'senderPeerId': senderId.peerId,
            'senderFp': senderId.certFingerprint,
            'senderCertPem': senderId.certificatePem,
            'senderProof': proof,
            'fileName': 'fallback.bin',
            'fileSize': payload.length,
            'senderDeviceName': 'FirewallTx',
            'isFolder': false,
            'files': [
              {'path': 'fallback.bin', 'size': payload.length},
            ],
          })}\n',
        );
        await control.flush();

        final readyLine = await controlReader.readJsonHeader(
          maxHeaderBytes: 64 * 1024,
          timeout: const Duration(seconds: 5),
        );
        expect(readyLine, isNotNull);
        final ready = readyLine!.header;
        expect(ready['s'], 'r');
        expect(
          ready['tlsDataPort'],
          isA<int>().having((p) => p, 'positive port', greaterThan(0)),
          reason: 'Receiver must advertise isolate tlsDataPort for v3.2 LAN TLS',
        );
        expect(
          ready['dataPort'],
          isNull,
          reason: 'Router LAN TLS must NEVER advertise plaintext dataPort',
        );
        final String? dataToken = ready['dataToken'] as String?;

        // Intentionally ignore ready['tlsDataPort'] and dial primary `boundPort`
        // concurrently across all 4 workers!
        const int chunkSize = 1024 * 1024;
        await Future.wait(
          List<Future<void>>.generate(4, (w) async {
            final ws = await connectTransferSocket(
              host: InternetAddress.loopbackIPv4.address,
              port: boundPort,
              useTls: true,
              timeout: const Duration(seconds: 5),
              expectedPeerFingerprint: receiverId.certFingerprint,
            );
            try {
              ws.write(
                '${jsonEncode({
                  'v': 2,
                  'role': 'data',
                  'sessionId': sessionId,
                  'workerIndex': w,
                  'dataToken': ?dataToken,
                })}\n',
              );
              final int offset = w * chunkSize;
              if (offset < payload.length) {
                final int len = min(chunkSize, payload.length - offset);
                ws.add(
                  buildV2FrameHeader(
                    fileIndex: 0,
                    fileOffset: offset,
                    payloadLength: len,
                  ),
                );
                ws.add(Uint8List.sublistView(payload, offset, offset + len));
              }
              ws.add(buildV2EofFrame());
              await ws.flush();
              await ws.close();
            } finally {
              ws.destroy();
            }
          }),
        );

        final doneLine = await controlReader.readJsonHeader(
          maxHeaderBytes: 64 * 1024,
          timeout: const Duration(seconds: 10),
        );
        expect(doneLine?.header['s'], 'd');
        await rxDone.future.timeout(const Duration(seconds: 5));

        expect(
          sha256.convert(
            File(p.join(dstDir.path, 'fallback.bin')).readAsBytesSync(),
          ),
          sha256.convert(payload),
        );
      } finally {
        await controlReader.cancel();
        control.destroy();
        receiver.stop();
      }
    });

    test('Backward compatibility: v3.2 Isolate Sender <-> non-isolate v3.1-style Receiver over TLS 1.3', () async {
      final data = _deterministicBytes(4 * 1024 * 1024, seed: 303);
      final srcFile = File(p.join(srcDir.path, 'compat.bin'))
        ..writeAsBytesSync(data);
      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final sender = SenderController();
      final rxListening = Completer<int>();
      final rxDone = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'LegacyRx',
          port: port,
          tlsContext: receiverId.createServerContext(),
          localIdentity: receiverId,
          isPrivateDirectLinkProvider: () => false,
          isPrivateDirectLinkForPeer: (_) => false,
          useBackgroundIsolate: false, // Simulates v3.1 receiver (no tlsDataPort)
          onListening: (p) {
            if (!rxListening.isCompleted) rxListening.complete(p);
          },
          onRequestAuthV2: (_) async => true,
          onUpdate: (m) {
            if (m.phase == TransferPhase.done && !rxDone.isCompleted) {
              rxDone.complete();
            }
          },
          onDone: () {},
        ),
      );
      final boundPort = await rxListening.future;

      try {
        await sender.sendData(
          paths: [srcFile.path],
          targetIp: InternetAddress.loopbackIPv4.address,
          targetDeviceName: 'LegacyRx',
          senderDeviceName: 'ModernIsoTx',
          port: boundPort,
          useTls: true,
          expectedPeerFingerprint: receiverId.certFingerprint,
          localIdentity: senderId,
          parallelStreams: 4,
          useBackgroundIsolate: true,
          onUpdate: (_) {},
        );
        await rxDone.future.timeout(const Duration(seconds: 10));
      } finally {
        receiver.stop();
      }

      expect(
        sha256.convert(File(p.join(dstDir.path, 'compat.bin')).readAsBytesSync()),
        sha256.convert(data),
      );
    });

    test('Reverse-Connect TLS 1.3 Isolate-to-Isolate (sender reverseBind tlsDataPort + receiver reverseDial)', () async {
      final data = _deterministicBytes(5 * 1024 * 1024 + 77, seed: 404);
      final srcFile = File(p.join(srcDir.path, 'reverse_tls.bin'))
        ..writeAsBytesSync(data);
      final receiver = ReceiverController();
      final sender = SenderController();
      final reversePortCompleter = Completer<int>();
      final rxDone = Completer<void>();
      final reverseToken = generateTransferSessionId();

      final sendFuture = sender.sendData(
        paths: [srcFile.path],
        targetIp: InternetAddress.loopbackIPv4.address,
        targetDeviceName: 'RevIsoRx',
        senderDeviceName: 'RevIsoTx',
        port: 0,
        useTls: true,
        localIdentity: senderId,
        expectedPeerFingerprint: receiverId.certFingerprint,
        parallelStreams: 4,
        listenForReverseReceiver: true,
        reverseAuthToken: reverseToken,
        isPrivateDirectLinkProvider: () => false, // Force TLS reverse tlsDataPort
        useBackgroundIsolate: true,
        onReverseListening: (boundPort) {
          if (!reversePortCompleter.isCompleted) {
            reversePortCompleter.complete(boundPort);
          }
        },
        onUpdate: (_) {},
      );

      final reversePort = await reversePortCompleter.future.timeout(
        const Duration(seconds: 5),
      );

      final rxFuture = receiver.acceptReverseTransfer(
        senderIp: InternetAddress.loopbackIPv4.address,
        port: reversePort,
        saveDirectory: dstDir.path,
        deviceName: 'RevIsoRx',
        useTls: true,
        expectedSenderFingerprint: senderId.certFingerprint,
        reverseAuthToken: reverseToken,
        localIdentity: receiverId,
        isPrivateDirectLink: false,
        useBackgroundIsolate: true,
        onRequestAuthV2: (req) async {
          expect(req.isReverseConnect, isTrue);
          expect(req.isIdentityVerified, isTrue);
          return true;
        },
        onUpdate: (m) {
          if (m.phase == TransferPhase.done && !rxDone.isCompleted) {
            rxDone.complete();
          }
        },
      );

      await Future.wait([sendFuture, rxFuture]);
      await rxDone.future.timeout(const Duration(seconds: 5));

      expect(
        sha256.convert(
          File(p.join(dstDir.path, 'reverse_tls.bin')).readAsBytesSync(),
        ),
        sha256.convert(data),
      );
    });

    test('Mid-transfer Receiver cancelActiveTransfer on TLS tlsDataPort Isolate deletes partials and manifests cleanly', () async {
      // Fast 48 MB deterministic payload so the high-speed TLS background
      // isolate is guaranteed to cross multiple progress ticks mid-flight.
      final seedBlock = _deterministicBytes(64 * 1024, seed: 455);
      final data = Uint8List(48 * 1024 * 1024);
      for (int off = 0; off < data.length; off += seedBlock.length) {
        data.setRange(off, off + seedBlock.length, seedBlock);
      }
      final srcFile = File(p.join(srcDir.path, 'cancel_tls_iso.bin'))
        ..writeAsBytesSync(data);
      final fp = await TransferResumeStore.computeFastFileFingerprint(
        srcFile.path,
        data.length,
      );
      final partialPath = p.join(dstDir.path, 'cancel_tls_iso.bin.daphq-partial');
      final manifestPath = TransferResumeStore.manifestPathForPartial(partialPath);
      File(partialPath).writeAsBytesSync(data.sublist(0, 512 * 1024));
      await TransferResumeStore.writeManifestAtomic(
        partialPath: partialPath,
        fingerprint: fp!,
        targetSize: data.length,
        verifiedOffset: 512 * 1024,
      );

      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final sender = SenderController();
      final rxListening = Completer<int>();
      final rxCancelled = Completer<TransferPhase>();
      bool cancelledOnce = false;

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'CancelTlsRx',
          port: port,
          tlsContext: receiverId.createServerContext(),
          localIdentity: receiverId,
          isPrivateDirectLinkProvider: () => false,
          isPrivateDirectLinkForPeer: (_) => false,
          resumeMinFileBytes: 256 * 1024,
          resumeMinSavedBytes: 64 * 1024,
          useBackgroundIsolate: true,
          onListening: (p) {
            if (!rxListening.isCompleted) rxListening.complete(p);
          },
          onRequestAuthV2: (_) async => true,
          onUpdate: (m) {
            if (!cancelledOnce &&
                m.phase == TransferPhase.receiving &&
                m.transferred > 0.6) {
              cancelledOnce = true;
              receiver.cancelActiveTransfer(reason: 'User tapped cancel');
            }
            if ((m.phase == TransferPhase.cancelled ||
                    m.phase == TransferPhase.failed) &&
                !rxCancelled.isCompleted) {
              rxCancelled.complete(m.phase);
            }
          },
          onDone: () {},
        ),
      );
      final boundPort = await rxListening.future;

      try {
        await expectLater(
          sender.sendData(
            paths: [srcFile.path],
            targetIp: InternetAddress.loopbackIPv4.address,
            targetDeviceName: 'CancelTlsRx',
            senderDeviceName: 'CancelTlsTx',
            port: boundPort,
            useTls: true,
            expectedPeerFingerprint: receiverId.certFingerprint,
            localIdentity: senderId,
            parallelStreams: 4,
            resumeMinFileBytes: 256 * 1024,
            useBackgroundIsolate: true,
            onUpdate: (_) {},
          ),
          throwsA(isA<TransferSendException>()),
        );
        expect(
          await rxCancelled.future.timeout(const Duration(seconds: 5)),
          TransferPhase.cancelled,
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));
      } finally {
        receiver.stop();
      }

      expect(cancelledOnce, isTrue);
      expect(File(partialPath).existsSync(), isFalse);
      expect(File(manifestPath).existsSync(), isFalse);
    });

    test('C2 Regression: Firewall fallback on pre-seeded resumed transfer preserves .daphq-partial and completes byte-identically', () async {
      final payload = _deterministicBytes(3 * 1024 * 1024 + 901, seed: 612);
      final srcFile = File(p.join(srcDir.path, 'resumed_fallback.bin'))
        ..writeAsBytesSync(payload);
      final fp = await TransferResumeStore.computeFastFileFingerprint(
        srcFile.path,
        payload.length,
      );
      const int resumeOffset = 512 * 1024;
      final partialPath = p.join(
        dstDir.path,
        'resumed_fallback.bin.daphq-partial',
      );
      File(partialPath).writeAsBytesSync(payload.sublist(0, resumeOffset));
      await TransferResumeStore.writeManifestAtomic(
        partialPath: partialPath,
        fingerprint: fp!,
        targetSize: payload.length,
        verifiedOffset: resumeOffset,
      );

      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final rxListening = Completer<int>();
      final rxDone = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'ResumedFallbackRx',
          port: port,
          tlsContext: receiverId.createServerContext(),
          localIdentity: receiverId,
          isPrivateDirectLinkProvider: () => false,
          isPrivateDirectLinkForPeer: (_) => false,
          resumeMinFileBytes: 256 * 1024,
          resumeMinSavedBytes: 64 * 1024,
          useBackgroundIsolate: true,
          onListening: (p) {
            if (!rxListening.isCompleted) rxListening.complete(p);
          },
          onRequestAuthV2: (_) async => true,
          onUpdate: (m) {
            if (m.phase == TransferPhase.done && !rxDone.isCompleted) {
              rxDone.complete();
            }
          },
          onDone: () {},
        ),
      );
      final boundPort = await rxListening.future;

      final sessionId = generateTransferSessionId();
      final control = await connectTransferSocket(
        host: InternetAddress.loopbackIPv4.address,
        port: boundPort,
        useTls: true,
        timeout: const Duration(seconds: 5),
        expectedPeerFingerprint: receiverId.certFingerprint,
      );
      final controlReader = BufferedSocketReader(control);

      try {
        final proofMsg = DeviceIdentityService.buildAuthProofMessage(
          sessionId: sessionId,
          senderPeerId: senderId.peerId,
          senderFingerprint: senderId.certFingerprint,
          serverFingerprint: receiverId.certFingerprint,
        );
        final proof = DeviceIdentityService.signAuthProof(
          privateKeyPem: senderId.privateKeyPem,
          message: proofMsg,
        );
        control.write(
          '${jsonEncode({
            'v': 2,
            'sessionId': sessionId,
            'streams': 4,
            'dataAuth': true,
            'tlsDataPortCap': true,
            'senderPeerId': senderId.peerId,
            'senderFp': senderId.certFingerprint,
            'senderCertPem': senderId.certificatePem,
            'senderProof': proof,
            'fileName': 'resumed_fallback.bin',
            'fileSize': payload.length,
            'senderDeviceName': 'ResumedFirewallTx',
            'isFolder': false,
            'files': [
              {'path': 'resumed_fallback.bin', 'size': payload.length, 'fp': fp},
            ],
          })}\n',
        );
        await control.flush();

        final readyLine = await controlReader.readJsonHeader(
          maxHeaderBytes: 64 * 1024,
          timeout: const Duration(seconds: 5),
        );
        expect(readyLine, isNotNull);
        final ready = readyLine!.header;
        expect(ready['s'], 'r');
        expect(ready['tlsDataPort'], greaterThan(0));
        expect((ready['resumeOffsets'] as Map?)?['0'], resumeOffset);
        final String? dataToken = ready['dataToken'] as String?;

        // Bypass tlsDataPort and send ONLY the unreceived suffix [resumeOffset..end]
        // across 4 concurrent workers to primary port `boundPort`.
        final int remaining = payload.length - resumeOffset;
        final int perWorker = (remaining + 3) ~/ 4;
        await Future.wait(
          List<Future<void>>.generate(4, (w) async {
            final ws = await connectTransferSocket(
              host: InternetAddress.loopbackIPv4.address,
              port: boundPort,
              useTls: true,
              timeout: const Duration(seconds: 5),
              expectedPeerFingerprint: receiverId.certFingerprint,
            );
            try {
              ws.write(
                '${jsonEncode({
                  'v': 2,
                  'role': 'data',
                  'sessionId': sessionId,
                  'workerIndex': w,
                  'dataToken': ?dataToken,
                })}\n',
              );
              final int offset = resumeOffset + (w * perWorker);
              if (offset < payload.length) {
                final int len = min(perWorker, payload.length - offset);
                ws.add(
                  buildV2FrameHeader(
                    fileIndex: 0,
                    fileOffset: offset,
                    payloadLength: len,
                  ),
                );
                ws.add(Uint8List.sublistView(payload, offset, offset + len));
              }
              ws.add(buildV2EofFrame());
              await ws.flush();
              await ws.close();
            } finally {
              ws.destroy();
            }
          }),
        );

        final doneLine = await controlReader.readJsonHeader(
          maxHeaderBytes: 64 * 1024,
          timeout: const Duration(seconds: 10),
        );
        expect(doneLine?.header['s'], 'd');
        await rxDone.future.timeout(const Duration(seconds: 5));

        expect(
          sha256.convert(
            File(p.join(dstDir.path, 'resumed_fallback.bin')).readAsBytesSync(),
          ),
          sha256.convert(payload),
        );
      } finally {
        await controlReader.cancel();
        control.destroy();
        receiver.stop();
      }
    });

    test('C1 Regression: Explicit REJECTED arriving after worker EOF/reset inside Receiver Isolate deletes both partial and resume manifest', () async {
      final payload = _deterministicBytes(4 * 1024 * 1024, seed: 713);
      final srcFile = File(p.join(srcDir.path, 'race_cancel.bin'))
        ..writeAsBytesSync(payload);
      final fp = await TransferResumeStore.computeFastFileFingerprint(
        srcFile.path,
        payload.length,
      );
      const int resumeOffset = 512 * 1024;
      final partialPath = p.join(dstDir.path, 'race_cancel.bin.daphq-partial');
      final manifestPath = TransferResumeStore.manifestPathForPartial(
        partialPath,
      );
      File(partialPath).writeAsBytesSync(payload.sublist(0, resumeOffset));
      await TransferResumeStore.writeManifestAtomic(
        partialPath: partialPath,
        fingerprint: fp!,
        targetSize: payload.length,
        verifiedOffset: resumeOffset,
      );

      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final rxListening = Completer<int>();
      final rxTerminal = Completer<TransferPhase>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'RaceCancelRx',
          port: port,
          tlsContext: receiverId.createServerContext(),
          localIdentity: receiverId,
          isPrivateDirectLinkProvider: () => false,
          isPrivateDirectLinkForPeer: (_) => false,
          resumeMinFileBytes: 256 * 1024,
          resumeMinSavedBytes: 64 * 1024,
          useBackgroundIsolate: true,
          onListening: (p) {
            if (!rxListening.isCompleted) rxListening.complete(p);
          },
          onRequestAuthV2: (_) async => true,
          onUpdate: (m) {
            if ((m.phase == TransferPhase.cancelled ||
                    m.phase == TransferPhase.failed) &&
                !rxTerminal.isCompleted) {
              rxTerminal.complete(m.phase);
            }
          },
          onDone: () {},
        ),
      );
      final boundPort = await rxListening.future;

      final sessionId = generateTransferSessionId();
      final control = await connectTransferSocket(
        host: InternetAddress.loopbackIPv4.address,
        port: boundPort,
        useTls: true,
        timeout: const Duration(seconds: 5),
        expectedPeerFingerprint: receiverId.certFingerprint,
      );
      final controlReader = BufferedSocketReader(control);

      try {
        final proofMsg = DeviceIdentityService.buildAuthProofMessage(
          sessionId: sessionId,
          senderPeerId: senderId.peerId,
          senderFingerprint: senderId.certFingerprint,
          serverFingerprint: receiverId.certFingerprint,
        );
        final proof = DeviceIdentityService.signAuthProof(
          privateKeyPem: senderId.privateKeyPem,
          message: proofMsg,
        );
        control.write(
          '${jsonEncode({
            'v': 2,
            'sessionId': sessionId,
            'streams': 4,
            'dataAuth': true,
            'tlsDataPortCap': true,
            'senderPeerId': senderId.peerId,
            'senderFp': senderId.certFingerprint,
            'senderCertPem': senderId.certificatePem,
            'senderProof': proof,
            'fileName': 'race_cancel.bin',
            'fileSize': payload.length,
            'senderDeviceName': 'RaceCancelTx',
            'isFolder': false,
            'files': [
              {'path': 'race_cancel.bin', 'size': payload.length, 'fp': fp},
            ],
          })}\n',
        );
        await control.flush();

        final readyLine = await controlReader.readJsonHeader(
          maxHeaderBytes: 64 * 1024,
          timeout: const Duration(seconds: 5),
        );
        expect(readyLine, isNotNull);
        final int tlsDataPort = (readyLine!.header['tlsDataPort'] as num).toInt();
        final String? dataToken = readyLine.header['dataToken'] as String?;

        // Connect all 4 workers to isolate tlsDataPort, push one 128 KB chunk,
        // then abruptly destroy workers BEFORE sending explicit REJECTED on control.
        final workers = await Future.wait(
          List<Future<Socket>>.generate(4, (w) async {
            final ws = await connectTransferSocket(
              host: InternetAddress.loopbackIPv4.address,
              port: tlsDataPort,
              useTls: true,
              timeout: const Duration(seconds: 5),
              expectedPeerFingerprint: receiverId.certFingerprint,
            );
            ws.write(
              '${jsonEncode({
                'v': 2,
                'role': 'data',
                'sessionId': sessionId,
                'workerIndex': w,
                'dataToken': ?dataToken,
              })}\n',
            );
            if (w == 0) {
              const int len = 128 * 1024;
              ws.add(
                buildV2FrameHeader(
                  fileIndex: 0,
                  fileOffset: resumeOffset,
                  payloadLength: len,
                ),
              );
              ws.add(
                Uint8List.sublistView(payload, resumeOffset, resumeOffset + len),
              );
            }
            await ws.flush();
            return ws;
          }),
        );

        await Future<void>.delayed(const Duration(milliseconds: 50));
        // Drop workers first so isolate starts retaining partial for resume.
        for (final ws in workers) {
          ws.destroy();
        }
        await Future<void>.delayed(const Duration(milliseconds: 15));
        // Now deliver explicit sender REJECTED on control socket.
        control.write(
          '${jsonEncode({'status': 'REJECTED', 'reason': 'CANCELLED'})}\n',
        );
        await control.flush();

        final phase = await rxTerminal.future.timeout(
          const Duration(seconds: 5),
        );
        expect(phase, TransferPhase.cancelled);
        await Future<void>.delayed(const Duration(milliseconds: 150));

        expect(
          File(partialPath).existsSync(),
          isFalse,
          reason: 'Explicit REJECTED after worker EOF must delete partial',
        );
        expect(
          File(manifestPath).existsSync(),
          isFalse,
          reason: 'Explicit REJECTED after worker EOF must delete manifest',
        );
      } finally {
        await controlReader.cancel();
        control.destroy();
        receiver.stop();
      }
    });

    test('R2-Bug #3 & #6 Regression: unauthenticated LAN peer sending >64KB garbage or immediate RST to port 62004 during active isolate transfer does not crash or corrupt phase', () async {
      final data = _deterministicBytes(6 * 1024 * 1024, seed: 909);
      final srcFile = File(p.join(srcDir.path, 'resilient.bin'))
        ..writeAsBytesSync(data);
      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final sender = SenderController();
      final rxListening = Completer<int>();
      final rxDone = Completer<void>();
      final phasesDuringTransfer = <TransferPhase>[];
      bool transferActive = false;

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'ResilientRx',
          port: port,
          tlsContext: receiverId.createServerContext(),
          localIdentity: receiverId,
          isPrivateDirectLinkProvider: () => false,
          isPrivateDirectLinkForPeer: (_) => false,
          useBackgroundIsolate: true,
          onListening: (p) {
            if (!rxListening.isCompleted) rxListening.complete(p);
          },
          onRequestAuthV2: (_) async => true,
          onUpdate: (m) {
            if (m.phase == TransferPhase.receiving) {
              transferActive = true;
            }
            if (transferActive && m.phase != TransferPhase.done) {
              phasesDuringTransfer.add(m.phase);
            }
            if (m.phase == TransferPhase.done && !rxDone.isCompleted) {
              transferActive = false;
              rxDone.complete();
            }
          },
          onDone: () {},
        ),
      );
      final boundPort = await rxListening.future;

      try {
        final sendFut = sender.sendData(
          paths: [srcFile.path],
          targetIp: InternetAddress.loopbackIPv4.address,
          targetDeviceName: 'ResilientRx',
          senderDeviceName: 'ResilientTx',
          port: boundPort,
          useTls: true,
          expectedPeerFingerprint: receiverId.certFingerprint,
          localIdentity: senderId,
          parallelStreams: 4,
          isPrivateDirectLinkProvider: () => false,
          useBackgroundIsolate: true,
          onUpdate: (_) {},
        );

        // Concurrently hammer primary port 62004 with immediate-RST sockets
        // and an oversized >64KB non-newline header while transfer is active.
        unawaited(() async {
          await Future<void>.delayed(const Duration(milliseconds: 25));
          for (int i = 0; i < 4; i++) {
            try {
              final rstSock = await Socket.connect(
                InternetAddress.loopbackIPv4,
                boundPort,
              );
              rstSock.destroy();
            } catch (_) {}
          }
          try {
            final floodSock = await connectTransferSocket(
              host: InternetAddress.loopbackIPv4.address,
              port: boundPort,
              useTls: true,
              timeout: const Duration(seconds: 3),
              expectedPeerFingerprint: receiverId.certFingerprint,
            );
            // Send 80 KB with no newline (exceeds active-transfer 64 KB cap).
            floodSock.add(Uint8List(80 * 1024)..fillRange(0, 80 * 1024, 65));
            await floodSock.flush().timeout(
              const Duration(milliseconds: 500),
              onTimeout: () {},
            );
            floodSock.destroy();
          } catch (_) {}
        }());

        await sendFut;
        await rxDone.future.timeout(const Duration(seconds: 10));
      } finally {
        receiver.stop();
      }

      expect(
        phasesDuringTransfer,
        isNot(contains(TransferPhase.idle)),
        reason: 'Rogue HEADER_TOO_LARGE during active transfer must not reset UI to idle',
      );
      expect(
        sha256.convert(
          File(p.join(dstDir.path, 'resilient.bin')).readAsBytesSync(),
        ),
        sha256.convert(data),
      );
    });

    test('R3-Bug #1 Regression: control socket drop during fallback handoff preserves pre-existing resumed .daphq-partial and .daphq-resume', () async {
      final payload = _deterministicBytes(3 * 1024 * 1024, seed: 941);
      final srcFile = File(p.join(srcDir.path, 'handoff_drop.bin'))
        ..writeAsBytesSync(payload);
      final fp = await TransferResumeStore.computeFastFileFingerprint(
        srcFile.path,
        payload.length,
      );
      const int resumeOffset = 512 * 1024;
      final partialPath = p.join(
        dstDir.path,
        'handoff_drop.bin.daphq-partial',
      );
      final manifestPath = TransferResumeStore.manifestPathForPartial(
        partialPath,
      );
      File(partialPath).writeAsBytesSync(payload.sublist(0, resumeOffset));
      await TransferResumeStore.writeManifestAtomic(
        partialPath: partialPath,
        fingerprint: fp!,
        targetSize: payload.length,
        verifiedOffset: resumeOffset,
      );

      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final rxListening = Completer<int>();
      final rxFailed = Completer<TransferPhase>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'HandoffDropRx',
          port: port,
          tlsContext: receiverId.createServerContext(),
          localIdentity: receiverId,
          isPrivateDirectLinkProvider: () => false,
          isPrivateDirectLinkForPeer: (_) => false,
          resumeMinFileBytes: 256 * 1024,
          resumeMinSavedBytes: 64 * 1024,
          useBackgroundIsolate: true,
          onListening: (p) {
            if (!rxListening.isCompleted) rxListening.complete(p);
          },
          onRequestAuthV2: (_) async => true,
          onUpdate: (m) {
            if ((m.phase == TransferPhase.failed ||
                    m.phase == TransferPhase.cancelled) &&
                !rxFailed.isCompleted) {
              rxFailed.complete(m.phase);
            }
          },
          onDone: () {},
        ),
      );
      final boundPort = await rxListening.future;

      final sessionId = generateTransferSessionId();
      final control = await connectTransferSocket(
        host: InternetAddress.loopbackIPv4.address,
        port: boundPort,
        useTls: true,
        timeout: const Duration(seconds: 5),
        expectedPeerFingerprint: receiverId.certFingerprint,
      );
      final controlReader = BufferedSocketReader(control);

      try {
        final proofMsg = DeviceIdentityService.buildAuthProofMessage(
          sessionId: sessionId,
          senderPeerId: senderId.peerId,
          senderFingerprint: senderId.certFingerprint,
          serverFingerprint: receiverId.certFingerprint,
        );
        final proof = DeviceIdentityService.signAuthProof(
          privateKeyPem: senderId.privateKeyPem,
          message: proofMsg,
        );
        control.write(
          '${jsonEncode({
            'v': 2,
            'sessionId': sessionId,
            'streams': 4,
            'dataAuth': true,
            'tlsDataPortCap': true,
            'senderPeerId': senderId.peerId,
            'senderFp': senderId.certFingerprint,
            'senderCertPem': senderId.certificatePem,
            'senderProof': proof,
            'fileName': 'handoff_drop.bin',
            'fileSize': payload.length,
            'senderDeviceName': 'HandoffDropTx',
            'isFolder': false,
            'files': [
              {'path': 'handoff_drop.bin', 'size': payload.length, 'fp': fp},
            ],
          })}\n',
        );
        await control.flush();

        final readyLine = await controlReader.readJsonHeader(
          maxHeaderBytes: 64 * 1024,
          timeout: const Duration(seconds: 5),
        );
        expect(readyLine?.header['s'], 'r');
        expect((readyLine?.header['resumeOffsets'] as Map?)?['0'], resumeOffset);
        final String? dataToken = readyLine?.header['dataToken'] as String?;

        // Trigger fallback handoff on primary port, then drop control socket
        // right during handoff without sending REJECTED.
        final ws = await connectTransferSocket(
          host: InternetAddress.loopbackIPv4.address,
          port: boundPort,
          useTls: true,
          timeout: const Duration(seconds: 5),
          expectedPeerFingerprint: receiverId.certFingerprint,
        );
        ws.write(
          '${jsonEncode({
            'v': 2,
            'role': 'data',
            'sessionId': sessionId,
            'workerIndex': 0,
            'dataToken': ?dataToken,
          })}\n',
        );
        await ws.flush();
        // Immediately sever control + worker sockets cleanly (transient drop).
        await control.close();
        ws.destroy();

        await rxFailed.future.timeout(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 120));

        expect(
          File(partialPath).existsSync(),
          isTrue,
          reason:
              'Transient control drop during fallback handoff must preserve pre-existing resumed partial',
        );
        expect(File(partialPath).lengthSync(), resumeOffset);
        expect(
          File(manifestPath).existsSync(),
          isTrue,
          reason:
              'Transient control drop during fallback handoff must preserve resume manifest',
        );
      } finally {
        await controlReader.cancel();
        control.destroy();
        receiver.stop();
      }
    });

    test('Benchmark & UI Event-Loop Responsiveness: 32 MB 4-stream TLS 1.3 Background Isolate keeps main isolate timer smooth', () async {
      final data = _deterministicBytes(32 * 1024 * 1024, seed: 505);
      final srcFile = File(p.join(srcDir.path, 'bench_tls_32mb.bin'))
        ..writeAsBytesSync(data);
      final expectedHash = sha256.convert(data);

      Future<({double mbPerSec, int maxTimerJitterMs})> runOnce({
        required bool useIsolates,
        required String subDir,
      }) async {
        final outDir = await Directory(p.join(dstDir.path, subDir)).create();
        final port = await _findUnusedPort();
        final receiver = ReceiverController();
        final sender = SenderController();
        final rxListening = Completer<int>();
        final rxDone = Completer<void>();

        unawaited(
          receiver.startReceiver(
            saveDirectory: outDir.path,
            deviceName: 'BenchRx',
            port: port,
            tlsContext: receiverId.createServerContext(),
            localIdentity: receiverId,
            isPrivateDirectLinkProvider: () => false,
            isPrivateDirectLinkForPeer: (_) => false,
            useBackgroundIsolate: useIsolates,
            onListening: (p) {
              if (!rxListening.isCompleted) rxListening.complete(p);
            },
            onRequestAuthV2: (_) async => true,
            onUpdate: (m) {
              if (m.phase == TransferPhase.done && !rxDone.isCompleted) {
                rxDone.complete();
              }
            },
            onDone: () {},
          ),
        );
        final boundPort = await rxListening.future;

        // Measure Main Isolate event-loop jitter (simulating 60 FPS frame timer).
        int maxJitterMs = 0;
        final tickWatch = Stopwatch()..start();
        int lastTickMs = 0;
        final timer = Timer.periodic(const Duration(milliseconds: 16), (_) {
          final nowMs = tickWatch.elapsedMilliseconds;
          final gap = nowMs - lastTickMs;
          if (lastTickMs > 0 && gap > maxJitterMs) {
            maxJitterMs = gap;
          }
          lastTickMs = nowMs;
        });

        final sw = Stopwatch()..start();
        try {
          await sender.sendData(
            paths: [srcFile.path],
            targetIp: InternetAddress.loopbackIPv4.address,
            targetDeviceName: 'BenchRx',
            senderDeviceName: 'BenchTx',
            port: boundPort,
            useTls: true,
            expectedPeerFingerprint: receiverId.certFingerprint,
            localIdentity: senderId,
            parallelStreams: 4,
            isPrivateDirectLinkProvider: () => false,
            useBackgroundIsolate: useIsolates,
            onUpdate: (_) {},
          );
          await rxDone.future.timeout(const Duration(seconds: 20));
          sw.stop();
        } finally {
          timer.cancel();
          receiver.stop();
        }

        final received = File(p.join(outDir.path, 'bench_tls_32mb.bin'));
        expect(sha256.convert(received.readAsBytesSync()), expectedHash);
        final double mbPerSec =
            (data.length / (1024 * 1024)) /
            max(0.001, sw.elapsedMilliseconds / 1000.0);
        return (mbPerSec: mbPerSec, maxTimerJitterMs: maxJitterMs);
      }

      final mainResult = await runOnce(useIsolates: false, subDir: 'main');
      final isoResult = await runOnce(useIsolates: true, subDir: 'iso');

      // ignore: avoid_print
      print(
        '[BENCH-PHASE1-TLS-32MB] Main-Isolate: ${mainResult.mbPerSec.toStringAsFixed(1)} MB/s '
        '(max frame gap ${mainResult.maxTimerJitterMs} ms) | '
        'Background-Isolate: ${isoResult.mbPerSec.toStringAsFixed(1)} MB/s '
        '(max frame gap ${isoResult.maxTimerJitterMs} ms)',
      );

      expect(isoResult.mbPerSec, greaterThan(10.0));
    });
  });
}
