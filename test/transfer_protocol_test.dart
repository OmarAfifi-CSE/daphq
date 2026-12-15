import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:daphq/controllers/receiver_controller.dart';
import 'package:daphq/controllers/sender_controller.dart';
import 'package:daphq/controllers/v2_protocol_framing.dart';
import 'package:daphq/core/app_constants.dart';
import 'package:daphq/models/transfer_model.dart';
import 'package:daphq/security/device_identity_service.dart';

void main() {
  group('SenderController.deduplicateRelativePaths', () {
    test('deduplicates exact and case-insensitive collisions in a batch', () {
      final batch = <Map<String, dynamic>>[
        {'path': 'docs/Report.pdf', 'size': 10},
        {'path': 'docs/report.pdf', 'size': 20},
        {'path': 'docs/REPORT.PDF', 'size': 30},
        {'path': 'README.md', 'size': 5},
        {'path': 'readme.md', 'size': 6},
      ];

      SenderController.deduplicateRelativePaths(batch);

      final resolved = batch.map((e) => e['path'] as String).toList();
      expect(resolved, [
        'docs/Report.pdf',
        'docs/report (1).pdf',
        'docs/REPORT (2).PDF',
        'README.md',
        'readme (1).md',
      ]);
      // Every entry must be unique case-insensitively.
      expect(resolved.map((s) => s.toLowerCase()).toSet().length, 5);
    });
  });

  group('End-to-end TCP transfer protocol regressions', () {
    late Directory tempRoot;
    late Directory receiveDir;
    late Directory sendDir;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('daphq_proto_test_');
      receiveDir = await Directory(p.join(tempRoot.path, 'recv')).create();
      sendDir = await Directory(p.join(tempRoot.path, 'send')).create();
    });

    tearDown(() async {
      try {
        await tempRoot.delete(recursive: true);
      } catch (_) {}
    });

    Future<({ReceiverController controller, Completer<void> stopped, int port})>
    startTestReceiver({
      required Function(TransferModel) onUpdate,
      Future<bool> Function(String, String, int, double)? onRequestAuth,
      int freeBytes = 1024 * 1024 * 1024,
    }) async {
      final controller = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();

      unawaited(
        controller.startReceiver(
          saveDirectory: receiveDir.path,
          deviceName: 'TestReceiver',
          port: 0,
          onListening: (boundPort) {
            if (!listening.isCompleted) listening.complete(boundPort);
          },
          freeBytesProvider: () async => freeBytes,
          onUpdate: onUpdate,
          onRequestAuth: onRequestAuth ?? (_, _, _, _) async => true,
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      return (controller: controller, stopped: stopped, port: port);
    }

    test(
      'preserves large streamed file when followed by a small buffered file and trailing 0-byte file',
      () async {
        final largeBytes = Uint8List.fromList(
          List<int>.generate(600 * 1024, (i) => (i * 31) & 0xFF),
        );
        final smallBytes = utf8.encode('small trailing payload\n');

        final batchDir = await Directory(p.join(sendDir.path, 'bundle')).create();
        await File(p.join(batchDir.path, '01_large.bin')).writeAsBytes(largeBytes);
        await File(p.join(batchDir.path, '02_small.txt')).writeAsBytes(smallBytes);
        await File(p.join(batchDir.path, '03_empty.txt')).writeAsBytes(const <int>[]);

        final phases = <TransferPhase>[];
        final receiverModels = <TransferModel>[];
        final doneCompleter = Completer<void>();

        final rx = await startTestReceiver(
          onUpdate: (model) {
            phases.add(model.phase);
            receiverModels.add(model);
            if (model.phase == TransferPhase.done && !doneCompleter.isCompleted) {
              doneCompleter.complete();
            }
          },
        );

        try {
          final sender = SenderController();
          final senderPhases = <TransferPhase>[];
          await sender.sendData(
            paths: [batchDir.path],
            targetIp: '127.0.0.1',
            port: rx.port,
            targetDeviceName: 'TestReceiver',
            senderDeviceName: 'TestSender',
            onUpdate: (m) => senderPhases.add(m.phase),
          );

          await doneCompleter.future.timeout(const Duration(seconds: 5));

          final recvLarge = File(p.join(receiveDir.path, 'bundle', '01_large.bin'));
          final recvSmall = File(p.join(receiveDir.path, 'bundle', '02_small.txt'));
          final recvEmpty = File(p.join(receiveDir.path, 'bundle', '03_empty.txt'));

          expect(recvLarge.existsSync(), isTrue);
          expect(recvSmall.existsSync(), isTrue);
          expect(recvEmpty.existsSync(), isTrue);

          expect(await recvLarge.readAsBytes(), equals(largeBytes));
          expect(await recvSmall.readAsBytes(), equals(smallBytes));
          expect(await recvEmpty.readAsBytes(), isEmpty);

          expect(
            Directory(p.join(receiveDir.path, 'bundle'))
                .listSync()
                .where((e) => e.path.endsWith('.daphq-partial')),
            isEmpty,
          );
          expect(phases, containsAll([TransferPhase.finalizing, TransferPhase.done]));
          expect(senderPhases, containsAll([TransferPhase.sending, TransferPhase.finalizing, TransferPhase.done]));
        } finally {
          rx.controller.stop();
          await rx.stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test(
      'small-first transfer enforces T-001 safety and produces finite speed',
      () async {
        final tinyFile = File(p.join(sendDir.path, 'tiny.txt'));
        await tinyFile.writeAsString('hello world');

        final models = <TransferModel>[];
        final doneCompleter = Completer<void>();
        final rx = await startTestReceiver(
          onUpdate: (m) {
            models.add(m);
            if (m.phase == TransferPhase.done && !doneCompleter.isCompleted) {
              doneCompleter.complete();
            }
          },
        );

        try {
          final sender = SenderController();
          final senderModels = <TransferModel>[];
          await sender.sendData(
            paths: [tinyFile.path],
            targetIp: '127.0.0.1',
            port: rx.port,
            targetDeviceName: 'TestReceiver',
            senderDeviceName: 'TestSender',
            onUpdate: senderModels.add,
          );
          await doneCompleter.future.timeout(const Duration(seconds: 5));

          final saved = File(p.join(receiveDir.path, 'tiny.txt'));
          expect(saved.existsSync(), isTrue);
          expect(await saved.readAsString(), 'hello world');

          final rxDone = models.lastWhere((m) => m.phase == TransferPhase.done);
          final txDone = senderModels.lastWhere((m) => m.phase == TransferPhase.done);
          expect(rxDone.avgSpeed, isNot(contains('Infinity')));
          expect(rxDone.avgSpeed, isNot(contains('NaN')));
          expect(txDone.avgSpeed, isNot(contains('Infinity')));
          expect(txDone.avgSpeed, isNot(contains('NaN')));
        } finally {
          rx.controller.stop();
          await rx.stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test(
      'does not overwrite existing files on receiver when sending multiple loose files',
      () async {
        final existing = File(p.join(receiveDir.path, 'notes.txt'));
        await existing.writeAsString('DO NOT OVERWRITE');

        final dirA = await Directory(p.join(sendDir.path, 'a')).create();
        final dirB = await Directory(p.join(sendDir.path, 'b')).create();
        final fileA = File(p.join(dirA.path, 'notes.txt'));
        final fileB = File(p.join(dirB.path, 'notes.txt'));
        await fileA.writeAsString('from A');
        await fileB.writeAsString('from B');

        final doneCompleter = Completer<void>();
        final rx = await startTestReceiver(
          onUpdate: (m) {
            if (m.phase == TransferPhase.done && !doneCompleter.isCompleted) {
              doneCompleter.complete();
            }
          },
        );

        try {
          await SenderController().sendData(
            paths: [fileA.path, fileB.path],
            targetIp: '127.0.0.1',
            port: rx.port,
            targetDeviceName: 'TestReceiver',
            senderDeviceName: 'TestSender',
            onUpdate: (_) {},
          );
          await doneCompleter.future.timeout(const Duration(seconds: 5));

          expect(await existing.readAsString(), equals('DO NOT OVERWRITE'));
          final receivedContents = receiveDir
              .listSync()
              .whereType<File>()
              .map((f) => f.readAsStringSync())
              .toSet();
          expect(
            receivedContents,
            containsAll(['DO NOT OVERWRITE', 'from A', 'from B']),
          );
        } finally {
          rx.controller.stop();
          await rx.stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test(
      'rejects malicious traversal header even on a small buffered payload',
      () async {
        final failedCompleter = Completer<TransferModel>();
        final rx = await startTestReceiver(
          onUpdate: (m) {
            if (m.phase == TransferPhase.failed &&
                !failedCompleter.isCompleted) {
              failedCompleter.complete(m);
            }
          },
        );

        try {
          final client = await Socket.connect('127.0.0.1', rx.port);
          final payload = utf8.encode('pwned');
          final evilHeader = jsonEncode({
            'fileName': 'evil',
            'fileSize': payload.length,
            'senderDeviceName': 'Attacker',
            'isFolder': true,
            'files': [
              {'path': '../escaped.txt', 'size': payload.length},
            ],
          });
          client.write('$evilHeader\n');
          await client.flush();

          // Receiver rejects malicious header during handshake before ready.
          final lineCompleter = Completer<String>();
          final buf = <int>[];
          client.listen(
            (chunk) {
              buf.addAll(chunk);
              final nl = buf.indexOf(10);
              if (nl != -1 && !lineCompleter.isCompleted) {
                lineCompleter.complete(utf8.decode(buf.sublist(0, nl)));
              }
            },
            onDone: () {
              if (!lineCompleter.isCompleted) lineCompleter.complete('CLOSED');
            },
            onError: (_) {
              if (!lineCompleter.isCompleted) lineCompleter.complete('ERROR');
            },
          );
          final responseLine = await lineCompleter.future.timeout(
            const Duration(seconds: 5),
          );
          expect(responseLine, contains('REJECTED'));
          await client.close();

          final terminal = await failedCompleter.future.timeout(
            const Duration(seconds: 5),
          );
          expect(terminal.phase, TransferPhase.failed);
          expect(
            File(p.join(tempRoot.path, 'escaped.txt')).existsSync(),
            isFalse,
          );
        } finally {
          rx.controller.stop();
          await rx.stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test(
      'cleans up incomplete .daphq-partial file when sender drops mid-transfer',
      () async {
        final cancelledCompleter = Completer<void>();
        final receivingStarted = Completer<void>();
        final rx = await startTestReceiver(
          onUpdate: (m) {
            if (m.phase == TransferPhase.receiving &&
                !receivingStarted.isCompleted) {
              receivingStarted.complete();
            }
            if ((m.phase == TransferPhase.cancelled ||
                    m.phase == TransferPhase.failed) &&
                !cancelledCompleter.isCompleted) {
              cancelledCompleter.complete();
            }
          },
        );

        try {
          final client = await Socket.connect('127.0.0.1', rx.port);
          const declaredSize = 2 * 1024 * 1024; // 2MB > 512KB -> sink path
          final header = jsonEncode({
            'fileName': 'aborted.bin',
            'fileSize': declaredSize,
            'senderDeviceName': 'Peer',
            'isFolder': false,
            'files': [
              {'path': 'aborted.bin', 'size': declaredSize},
            ],
          });
          client.write('$header\n');
          await client.flush();

          final readyCompleter = Completer<void>();
          client.listen((_) {
            if (!readyCompleter.isCompleted) readyCompleter.complete();
          });
          await readyCompleter.future.timeout(const Duration(seconds: 5));

          // Send only 700 KB, then close socket prematurely.
          client.add(Uint8List(700 * 1024));
          await client.flush();
          await client.close();

          await cancelledCompleter.future.timeout(const Duration(seconds: 5));
          await Future.delayed(const Duration(milliseconds: 50));

          expect(
            File(p.join(receiveDir.path, 'aborted.bin')).existsSync(),
            isFalse,
          );
          expect(
            receiveDir
                .listSync()
                .where((e) => e.path.endsWith('.daphq-partial')),
            isEmpty,
          );
        } finally {
          rx.controller.stop();
          await rx.stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test(
      'rejects transfer with OUT_OF_SPACE when storage is insufficient',
      () async {
        final file = File(p.join(sendDir.path, 'big.bin'));
        await file.writeAsBytes(Uint8List(1024));

        final rx = await startTestReceiver(
          freeBytes: 100, // less than 1024
          onUpdate: (_) {},
        );

        try {
          await expectLater(
            SenderController().sendData(
              paths: [file.path],
              targetIp: '127.0.0.1',
              port: rx.port,
              targetDeviceName: 'TestReceiver',
              senderDeviceName: 'TestSender',
              onUpdate: (_) {},
            ),
            throwsA(
              isA<TransferSendException>().having(
                (e) => e.message,
                'message',
                contains('Insufficient storage space'),
              ),
            ),
          );
        } finally {
          rx.controller.stop();
          await rx.stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test(
      'completes all-zero-byte multi-file transfer immediately without hanging',
      () async {
        final doneCompleter = Completer<TransferModel>();
        final rx = await startTestReceiver(
          onUpdate: (m) {
            if (m.phase == TransferPhase.done && !doneCompleter.isCompleted) {
              doneCompleter.complete(m);
            }
          },
        );

        try {
          final client = await Socket.connect('127.0.0.1', rx.port);
          final header = jsonEncode({
            'fileName': 'empty_bundle',
            'fileSize': 0,
            'senderDeviceName': 'ZeroPeer',
            'isFolder': true,
            'files': [
              {'path': 'empty_bundle/a.txt', 'size': 0},
              {'path': 'empty_bundle/b.txt', 'size': 0},
            ],
          });

          final lines = <String>[];
          final buffer = <int>[];
          final doneSignal = Completer<void>();
          client.listen((chunk) {
            buffer.addAll(chunk);
            while (true) {
              final nl = buffer.indexOf(10);
              if (nl == -1) break;
              final line = utf8.decode(buffer.sublist(0, nl)).trim();
              buffer.removeRange(0, nl + 1);
              if (line.isNotEmpty) {
                lines.add(line);
                if (line.contains('"d"')) {
                  if (!doneSignal.isCompleted) doneSignal.complete();
                }
              }
            }
          });

          // Send header ONLY (0 payload bytes) while keeping socket open.
          client.write('$header\n');
          await client.flush();

          await doneSignal.future.timeout(const Duration(seconds: 3));
          final doneModel = await doneCompleter.future.timeout(
            const Duration(seconds: 3),
          );
          await client.close();

          expect(doneModel.phase, TransferPhase.done);
          expect(
            lines.any((l) => l.contains('"s":"r"') || l.contains('"s": "r"')),
            isTrue,
          );
          expect(
            File(p.join(receiveDir.path, 'empty_bundle', 'a.txt')).lengthSync(),
            0,
          );
          expect(
            File(p.join(receiveDir.path, 'empty_bundle', 'b.txt')).lengthSync(),
            0,
          );
        } finally {
          rx.controller.stop();
          await rx.stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test('default port constant matches expected protocol port', () {
      expect(AppConstants.transferPort, 62004);
    });
  });

  group('Zero-Router TLS + Multi-Stream v2 Protocol', () {
    late Directory tempRoot;
    late Directory receiveDir;
    late Directory sendDir;
    late Directory identityDirA;
    late Directory identityDirB;
    late DeviceIdentity rxIdentity;
    late DeviceIdentity txIdentity;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('daphq_v2_proto_');
      receiveDir = await Directory(p.join(tempRoot.path, 'recv')).create();
      sendDir = await Directory(p.join(tempRoot.path, 'send')).create();
      identityDirA = await Directory(p.join(tempRoot.path, 'id_a')).create();
      identityDirB = await Directory(p.join(tempRoot.path, 'id_b')).create();
      rxIdentity = await DeviceIdentityService(
        directoryProvider: () async => identityDirA,
      ).loadOrCreate();
      txIdentity = await DeviceIdentityService(
        directoryProvider: () async => identityDirB,
      ).loadOrCreate();
    });

    tearDown(() async {
      try {
        await tempRoot.delete(recursive: true);
      } catch (_) {}
    });

    test('TLS pinned transfer succeeds on matching fingerprint and rejects spoofed fingerprint', () async {
      final sampleFile = File(p.join(sendDir.path, 'secret.txt'));
      await sampleFile.writeAsString('tls-authenticated-payload');

      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();
      final done = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: receiveDir.path,
          deviceName: 'TlsRx',
          port: 0,
          tlsContext: rxIdentity.createServerContext(),
          localIdentity: rxIdentity,
          onListening: (boundPort) {
            if (!listening.isCompleted) listening.complete(boundPort);
          },
          freeBytesProvider: () async => 1024 * 1024 * 1024,
          onUpdate: (m) {
            if (m.phase == TransferPhase.done && !done.isCompleted) {
              done.complete();
            }
          },
          onRequestAuth: (_, _, _, _) async => true,
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));

      try {
        // 1. Spoofed / wrong expected fingerprint MUST be rejected before plaintext leaks
        final badSender = SenderController();
        await expectLater(
          badSender.sendData(
            paths: [sampleFile.path],
            targetIp: '127.0.0.1',
            port: port,
            targetDeviceName: 'TlsRx',
            senderDeviceName: 'TlsTx',
            useTls: true,
            expectedPeerFingerprint: '00' * 32,
            localIdentity: txIdentity,
            onUpdate: (_) {},
          ),
          throwsA(isA<TransferSendException>()),
        );
        expect(File(p.join(receiveDir.path, 'secret.txt')).existsSync(), isFalse);

        // 2. Exact matching pinned fingerprint succeeds end-to-end
        final goodSender = SenderController();
        await goodSender.sendData(
          paths: [sampleFile.path],
          targetIp: '127.0.0.1',
          port: port,
          targetDeviceName: 'TlsRx',
          senderDeviceName: 'TlsTx',
          useTls: true,
          expectedPeerFingerprint: rxIdentity.certFingerprint,
          localIdentity: txIdentity,
          onUpdate: (_) {},
        );
        await done.future.timeout(const Duration(seconds: 5));

        final receivedFile = File(p.join(receiveDir.path, 'secret.txt'));
        expect(receivedFile.existsSync(), isTrue);
        expect(await receivedFile.readAsString(), 'tls-authenticated-payload');
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }
    });

    test('4-stream parallel TLS transfer delivers >2MB file, small files, and 0-byte file byte-identically', () async {
      final largeData = Uint8List.fromList(
        List<int>.generate(2 * 1024 * 1024 + 137, (i) => (i * 73 + 19) & 0xFF),
      );
      final smallData1 = utf8.encode('alpha-small-file');
      final smallData2 = utf8.encode('omega-trailing-file');

      final batchDir = await Directory(p.join(sendDir.path, 'turbo_pack')).create();
      await File(p.join(batchDir.path, '01_video.bin')).writeAsBytes(largeData);
      await File(p.join(batchDir.path, '02_note.txt')).writeAsBytes(smallData1);
      await File(p.join(batchDir.path, '03_empty.dat')).writeAsBytes(const <int>[]);
      await File(p.join(batchDir.path, '04_last.txt')).writeAsBytes(smallData2);

      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();
      final done = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: receiveDir.path,
          deviceName: 'TurboRx',
          port: 0,
          tlsContext: rxIdentity.createServerContext(),
          localIdentity: rxIdentity,
          onListening: (boundPort) {
            if (!listening.isCompleted) listening.complete(boundPort);
          },
          freeBytesProvider: () async => 1024 * 1024 * 1024,
          onUpdate: (m) {
            if (m.phase == TransferPhase.done && !done.isCompleted) {
              done.complete();
            }
          },
          onRequestAuth: (_, _, _, _) async => true,
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      try {
        final sender = SenderController();
        final senderPhases = <TransferPhase>[];
        await sender.sendData(
          paths: [batchDir.path],
          targetIp: '127.0.0.1',
          port: port,
          targetDeviceName: 'TurboRx',
          senderDeviceName: 'TurboTx',
          useTls: true,
          expectedPeerFingerprint: rxIdentity.certFingerprint,
          localIdentity: txIdentity,
          parallelStreams: 4,
          onUpdate: (m) => senderPhases.add(m.phase),
        );

        await done.future.timeout(const Duration(seconds: 8));

        final outDir = Directory(p.join(receiveDir.path, 'turbo_pack'));
        expect(await File(p.join(outDir.path, '01_video.bin')).readAsBytes(), equals(largeData));
        expect(await File(p.join(outDir.path, '02_note.txt')).readAsBytes(), equals(smallData1));
        expect(await File(p.join(outDir.path, '03_empty.dat')).readAsBytes(), isEmpty);
        expect(await File(p.join(outDir.path, '04_last.txt')).readAsBytes(), equals(smallData2));
        expect(
          outDir.listSync().where((e) => e.path.endsWith('.daphq-partial')),
          isEmpty,
        );
        expect(senderPhases, containsAll([TransferPhase.sending, TransferPhase.finalizing, TransferPhase.done]));
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }
    });

    test('Sender propagates directFrequencyProvider freqMhz to Receiver via v2 metadata header', () async {
      final sampleFile = File(p.join(sendDir.path, 'freq_sync.bin'));
      await sampleFile.writeAsBytes(utf8.encode('freq-sync-check'));

      final reportedFreqs = <int>[];
      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();
      final done = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: receiveDir.path,
          deviceName: 'FreqRx',
          port: 0,
          tlsContext: rxIdentity.createServerContext(),
          localIdentity: rxIdentity,
          onListening: (boundPort) {
            if (!listening.isCompleted) listening.complete(boundPort);
          },
          isPrivateDirectLinkProvider: () => true,
          onPeerReportedFrequency: reportedFreqs.add,
          freeBytesProvider: () async => 1024 * 1024 * 1024,
          onUpdate: (m) {
            if (m.phase == TransferPhase.done && !done.isCompleted) {
              done.complete();
            }
          },
          onRequestAuth: (_, _, _, _) async => true,
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      try {
        final sender = SenderController();
        await sender.sendData(
          paths: [sampleFile.path],
          targetIp: '127.0.0.1',
          port: port,
          targetDeviceName: 'FreqRx',
          senderDeviceName: 'FreqTx',
          useTls: true,
          expectedPeerFingerprint: rxIdentity.certFingerprint,
          localIdentity: txIdentity,
          directFrequencyProvider: () => 5200,
          onUpdate: (_) {},
        );
        await done.future.timeout(const Duration(seconds: 5));
        expect(reportedFreqs, contains(5200));
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }
    });

    test('reverse-connect TLS 4-stream mode transfers cleanly with outbound receiver sockets', () async {
      final largeData = Uint8List.fromList(
        List<int>.generate(900 * 1024, (i) => (i * 17) & 0xFF),
      );
      final file = File(p.join(sendDir.path, 'reverse.bin'));
      await file.writeAsBytes(largeData);

      final sender = SenderController();
      final reverseListening = Completer<int>();
      final rxDone = Completer<void>();

      final sendFuture = sender.sendData(
        paths: [file.path],
        targetIp: '127.0.0.1',
        port: 0,
        targetDeviceName: 'WinRx',
        senderDeviceName: 'AndroidTx',
        useTls: true,
        localIdentity: txIdentity,
        expectedPeerFingerprint: rxIdentity.certFingerprint,
        parallelStreams: 4,
        listenForReverseReceiver: true,
        onReverseListening: (boundPort) {
          if (!reverseListening.isCompleted) reverseListening.complete(boundPort);
        },
        onUpdate: (_) {},
      );

      final listenPort = await reverseListening.future.timeout(const Duration(seconds: 5));

      final receiver = ReceiverController();
      await receiver.acceptReverseTransfer(
        senderIp: '127.0.0.1',
        port: listenPort,
        saveDirectory: receiveDir.path,
        deviceName: 'WinRx',
        useTls: true,
        expectedSenderFingerprint: txIdentity.certFingerprint,
        localIdentity: rxIdentity,
        freeBytesProvider: () async => 1024 * 1024 * 1024,
        onUpdate: (m) {
          if (m.phase == TransferPhase.done && !rxDone.isCompleted) {
            rxDone.complete();
          }
        },
        onRequestAuth: (_, _, _, _) async => true,
      );

      await sendFuture.timeout(const Duration(seconds: 8));
      await rxDone.future.timeout(const Duration(seconds: 5));

      final recvFile = File(p.join(receiveDir.path, 'reverse.bin'));
      expect(recvFile.existsSync(), isTrue);
      expect(await recvFile.readAsBytes(), equals(largeData));
    });

    test('acceptReverseTransfer propagates directFrequencyProvider freqMhz to onPeerReportedFrequency', () async {
      final file = File(p.join(sendDir.path, 'reverse_freq.bin'));
      await file.writeAsBytes(utf8.encode('reverse-freq-sync'));

      final sender = SenderController();
      final reverseListening = Completer<int>();
      final rxDone = Completer<void>();
      final reportedFreqs = <int>[];

      final sendFuture = sender.sendData(
        paths: [file.path],
        targetIp: '127.0.0.1',
        port: 0,
        targetDeviceName: 'WinRx',
        senderDeviceName: 'AndroidTx',
        useTls: true,
        localIdentity: txIdentity,
        expectedPeerFingerprint: rxIdentity.certFingerprint,
        parallelStreams: 4,
        listenForReverseReceiver: true,
        directFrequencyProvider: () => 5200,
        onReverseListening: (boundPort) {
          if (!reverseListening.isCompleted) reverseListening.complete(boundPort);
        },
        onUpdate: (_) {},
      );

      final listenPort = await reverseListening.future.timeout(const Duration(seconds: 5));

      final receiver = ReceiverController();
      await receiver.acceptReverseTransfer(
        senderIp: '127.0.0.1',
        port: listenPort,
        saveDirectory: receiveDir.path,
        deviceName: 'WinRx',
        useTls: true,
        expectedSenderFingerprint: txIdentity.certFingerprint,
        localIdentity: rxIdentity,
        isPrivateDirectLink: true,
        onPeerReportedFrequency: reportedFreqs.add,
        freeBytesProvider: () async => 1024 * 1024 * 1024,
        onUpdate: (m) {
          if (m.phase == TransferPhase.done && !rxDone.isCompleted) {
            rxDone.complete();
          }
        },
        onRequestAuth: (_, _, _, _) async => true,
      );

      await sendFuture.timeout(const Duration(seconds: 8));
      await rxDone.future.timeout(const Duration(seconds: 5));

      expect(reportedFreqs, contains(5200));
    });

    test('verifies ECDSA sender proof over TLS and flags spoofed peer metadata as unverified', () async {
      final sampleFile = File(p.join(sendDir.path, 'auth_check.txt'));
      await sampleFile.writeAsString('signed-transfer-ok');

      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();
      final verifiedFlags = <bool>[];
      final done = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: receiveDir.path,
          deviceName: 'VerifyRx',
          port: 0,
          tlsContext: rxIdentity.createServerContext(),
          localIdentity: rxIdentity,
          onListening: (boundPort) {
            if (!listening.isCompleted) listening.complete(boundPort);
          },
          freeBytesProvider: () async => 1024 * 1024 * 1024,
          onUpdate: (m) {
            if (m.phase == TransferPhase.done && !done.isCompleted) {
              done.complete();
            }
          },
          onRequestAuth: (_, _, _, _) async => false,
          onRequestAuthV2: (req) async {
            verifiedFlags.add(req.isIdentityVerified);
            return req.isIdentityVerified;
          },
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      try {
        // 1. Spoofed control frame claiming txIdentity without valid senderProof
        final spoofSock = await connectTransferSocket(
          host: '127.0.0.1',
          port: port,
          useTls: true,
          timeout: const Duration(seconds: 5),
          expectedPeerFingerprint: rxIdentity.certFingerprint,
        );
        spoofSock.write(
          '${jsonEncode({
            'v': 2,
            'sessionId': 'spoof-sid-1',
            'streams': 1,
            'senderPeerId': txIdentity.peerId,
            'senderFp': txIdentity.certFingerprint,
            'fileName': 'spoof.txt',
            'fileSize': 5,
            'senderDeviceName': 'Spoofer',
            'isFolder': false,
            'files': [
              {'path': 'spoof.txt', 'size': 5},
            ],
          })}\n',
        );
        await spoofSock.flush();
        final reply = await BufferedSocketReader(spoofSock).readJsonHeader(
          timeout: const Duration(seconds: 5),
          maxHeaderBytes: 64 * 1024,
        );
        expect(reply?.header['status'], 'REJECTED');
        spoofSock.destroy();

        // 2. Real SenderController signs proof bound to rxIdentity cert & session
        await SenderController().sendData(
          paths: [sampleFile.path],
          targetIp: '127.0.0.1',
          port: port,
          targetDeviceName: 'VerifyRx',
          senderDeviceName: 'VerifyTx',
          useTls: true,
          expectedPeerFingerprint: rxIdentity.certFingerprint,
          localIdentity: txIdentity,
          onUpdate: (_) {},
        );
        await done.future.timeout(const Duration(seconds: 5));

        expect(verifiedFlags, equals([false, true]));
        expect(File(p.join(receiveDir.path, 'spoof.txt')).existsSync(), isFalse);
        expect(File(p.join(receiveDir.path, 'auth_check.txt')).existsSync(), isTrue);
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }
    });

    test('connectTransferSocket refuses unpinned TLS without expected fingerprint or verifier', () async {
      await expectLater(
        connectTransferSocket(
          host: '127.0.0.1',
          port: 1,
          useTls: true,
          timeout: const Duration(seconds: 2),
        ),
        throwsA(isA<HandshakeException>()),
      );
    });

    test('multi-stream receiver rejects duplicate overlapping chunks instead of completing partial file', () async {
      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();
      final failedOrCancelled = Completer<TransferModel>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: receiveDir.path,
          deviceName: 'RangeRx',
          port: 0,
          tlsContext: rxIdentity.createServerContext(),
          localIdentity: rxIdentity,
          onListening: (boundPort) {
            if (!listening.isCompleted) listening.complete(boundPort);
          },
          freeBytesProvider: () async => 1024 * 1024 * 1024,
          onUpdate: (m) {
            if ((m.phase == TransferPhase.failed ||
                    m.phase == TransferPhase.cancelled) &&
                !failedOrCancelled.isCompleted) {
              failedOrCancelled.complete(m);
            }
          },
          onRequestAuth: (_, _, _, _) async => true,
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      try {
        const sid = 'dup-range-sid';
        final ctrl = await connectTransferSocket(
          host: '127.0.0.1',
          port: port,
          useTls: true,
          timeout: const Duration(seconds: 5),
          expectedPeerFingerprint: rxIdentity.certFingerprint,
        );
        ctrl.write(
          '${jsonEncode({
            'v': 2,
            'sessionId': sid,
            'streams': 2,
            'fileName': 'dup.bin',
            'fileSize': 1024,
            'senderDeviceName': 'RangeTx',
            'isFolder': false,
            'files': [
              {'path': 'dup.bin', 'size': 1024},
            ],
          })}\n',
        );
        await ctrl.flush();

        final ready = await BufferedSocketReader(ctrl).readJsonHeader(
          timeout: const Duration(seconds: 5),
          maxHeaderBytes: 64 * 1024,
        );
        expect(ready?.header['s'], 'r');

        // Send overlapping [0, 512) twice across two workers (sums to 1024, misses [512, 1024))
        final chunk = Uint8List.fromList(List<int>.filled(512, 0x42));
        Future<void> sendDupWorker(int idx) async {
          final w = await connectTransferSocket(
            host: '127.0.0.1',
            port: port,
            useTls: true,
            timeout: const Duration(seconds: 5),
            expectedPeerFingerprint: rxIdentity.certFingerprint,
          );
          w.write(
            '${jsonEncode({'v': 2, 'role': 'data', 'sessionId': sid, 'workerIndex': idx})}\n',
          );
          w.add(buildV2FrameHeader(fileIndex: 0, fileOffset: 0, payloadLength: 512));
          w.add(chunk);
          w.add(buildV2EofFrame());
          await w.flush();
          await w.close();
        }

        await Future.wait([sendDupWorker(0), sendDupWorker(1)]);
        await failedOrCancelled.future.timeout(const Duration(seconds: 5));
        ctrl.destroy();

        expect(File(p.join(receiveDir.path, 'dup.bin')).existsSync(), isFalse);
        expect(
          receiveDir.listSync().where((e) => e.path.endsWith('.daphq-partial')),
          isEmpty,
        );
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }
    });

    test('reverse-connect rejects wrong reverseToken and missing receiver proof over TLS', () async {
      final sampleFile = File(p.join(sendDir.path, 'rev_sec.bin'));
      await sampleFile.writeAsString('protected-reverse-payload');

      final sender = SenderController();
      final reverseListening = Completer<int>();
      final sendDone = Completer<Object?>();

      unawaited(
        sender
            .sendData(
              paths: [sampleFile.path],
              targetIp: '127.0.0.1',
              port: 0,
              targetDeviceName: 'WinRx',
              senderDeviceName: 'AndroidTx',
              useTls: true,
              localIdentity: txIdentity,
              expectedPeerFingerprint: rxIdentity.certFingerprint,
              parallelStreams: 2,
              listenForReverseReceiver: true,
              reverseAuthToken: 'expected-secret-token',
              onReverseListening: (boundPort) {
                if (!reverseListening.isCompleted) reverseListening.complete(boundPort);
              },
              onUpdate: (_) {},
            )
            .then((_) {
              if (!sendDone.isCompleted) sendDone.complete(null);
            })
            .catchError((Object err) {
              if (!sendDone.isCompleted) sendDone.complete(err);
            }),
      );

      final port = await reverseListening.future.timeout(const Duration(seconds: 5));

      // 1. Rogue reverse_control with wrong reverseToken must be rejected/closed immediately
      final badTokSock = await connectTransferSocket(
        host: '127.0.0.1',
        port: port,
        useTls: true,
        timeout: const Duration(seconds: 5),
        expectedPeerFingerprint: txIdentity.certFingerprint,
      );
      badTokSock.write(
        '${jsonEncode({
          'v': 2,
          'role': 'reverse_control',
          'reverseToken': 'wrong-token',
        })}\n',
      );
      await badTokSock.flush();
      final rejectedRead = await BufferedSocketReader(badTokSock).readJsonHeader(
        timeout: const Duration(seconds: 3),
        maxHeaderBytes: 64 * 1024,
      );
      expect(rejectedRead, isNull);
      badTokSock.destroy();

      // 2. Reverse_control with valid token that sends READY without receiverProof must fail
      final spoofReadySock = await connectTransferSocket(
        host: '127.0.0.1',
        port: port,
        useTls: true,
        timeout: const Duration(seconds: 5),
        expectedPeerFingerprint: txIdentity.certFingerprint,
      );
      spoofReadySock.write(
        '${jsonEncode({
          'v': 2,
          'role': 'reverse_control',
          'reverseToken': 'expected-secret-token',
        })}\n',
      );
      await spoofReadySock.flush();

      final metaHeader = await BufferedSocketReader(spoofReadySock).readJsonHeader(
        timeout: const Duration(seconds: 5),
        maxHeaderBytes: 64 * 1024,
      );
      expect(metaHeader?.header['fileName'], 'rev_sec.bin');

      spoofReadySock.write(
        '${jsonEncode({
          's': 'r',
          'v': 2,
          'streams': 2,
          'receiverPeerId': rxIdentity.peerId,
          'receiverFp': rxIdentity.certFingerprint,
        })}\n',
      );
      await spoofReadySock.flush();

      final err = await sendDone.future.timeout(const Duration(seconds: 5));
      spoofReadySock.destroy();
      expect(err, isA<TransferSendException>());
    });

    test('concurrent acceptReverseTransfer bails cleanly without clobbering active transfer or firing onDone', () async {
      final payloadBytes = utf8.encode('primary-active-transfer-bytes');
      final sampleFile = File(p.join(sendDir.path, 'active_first.txt'));
      await sampleFile.writeAsBytes(payloadBytes);

      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();
      final firstAuthEntered = Completer<void>();
      final firstAuthDecision = Completer<bool>();
      final firstDone = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: receiveDir.path,
          deviceName: 'ConcurrentRx',
          port: 0,
          tlsContext: rxIdentity.createServerContext(),
          localIdentity: rxIdentity,
          onListening: (boundPort) {
            if (!listening.isCompleted) listening.complete(boundPort);
          },
          freeBytesProvider: () async => 1024 * 1024 * 1024,
          onUpdate: (m) {
            if (m.phase == TransferPhase.done && !firstDone.isCompleted) {
              firstDone.complete();
            }
          },
          onRequestAuth: (_, _, _, _) async => false,
          onRequestAuthV2: (_) async {
            if (!firstAuthEntered.isCompleted) firstAuthEntered.complete();
            return firstAuthDecision.future;
          },
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      try {
        final sendFuture = SenderController().sendData(
          paths: [sampleFile.path],
          targetIp: '127.0.0.1',
          port: port,
          targetDeviceName: 'ConcurrentRx',
          senderDeviceName: 'Tx1',
          useTls: true,
          expectedPeerFingerprint: rxIdentity.certFingerprint,
          localIdentity: txIdentity,
          onUpdate: (_) {},
        );

        await firstAuthEntered.future.timeout(const Duration(seconds: 5));

        bool concurrentDoneFired = false;
        await receiver.acceptReverseTransfer(
          senderIp: '127.0.0.1',
          port: 65001,
          saveDirectory: receiveDir.path,
          deviceName: 'ConcurrentRx',
          useTls: true,
          localIdentity: rxIdentity,
          onUpdate: (_) {},
          onRequestAuth: (_, _, _, _) async => true,
          onDone: () {
            concurrentDoneFired = true;
          },
        );
        expect(concurrentDoneFired, isFalse);

        firstAuthDecision.complete(true);
        await sendFuture.timeout(const Duration(seconds: 5));
        await firstDone.future.timeout(const Duration(seconds: 5));

        final saved = File(p.join(receiveDir.path, 'active_first.txt'));
        expect(saved.existsSync(), isTrue);
        expect(await saved.readAsBytes(), equals(payloadBytes));
        expect(concurrentDoneFired, isFalse);
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }
    });

    test('0-byte file in failed v2 batch is not created in saveDirectory before finalizeAndVerify', () async {
      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();
      final failedOrCancelled = Completer<TransferModel>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: receiveDir.path,
          deviceName: 'ZeroOrderRx',
          port: 0,
          tlsContext: rxIdentity.createServerContext(),
          localIdentity: rxIdentity,
          onListening: (boundPort) {
            if (!listening.isCompleted) listening.complete(boundPort);
          },
          freeBytesProvider: () async => 1024 * 1024 * 1024,
          onUpdate: (m) {
            if ((m.phase == TransferPhase.failed ||
                    m.phase == TransferPhase.cancelled) &&
                !failedOrCancelled.isCompleted) {
              failedOrCancelled.complete(m);
            }
          },
          onRequestAuth: (_, _, _, _) async => true,
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      try {
        const sid = 'zero-order-abort-sid';
        final ctrl = await connectTransferSocket(
          host: '127.0.0.1',
          port: port,
          useTls: true,
          timeout: const Duration(seconds: 5),
          expectedPeerFingerprint: rxIdentity.certFingerprint,
        );
        ctrl.write(
          '${jsonEncode({
            'v': 2,
            'sessionId': sid,
            'streams': 2,
            'fileName': 'zero_pack',
            'fileSize': 1024,
            'senderDeviceName': 'ZeroTx',
            'isFolder': true,
            'files': [
              {'path': 'zero_first.txt', 'size': 0},
              {'path': 'incomplete_second.bin', 'size': 1024},
            ],
          })}\n',
        );
        await ctrl.flush();

        final ready = await BufferedSocketReader(ctrl).readJsonHeader(
          timeout: const Duration(seconds: 5),
          maxHeaderBytes: 64 * 1024,
        );
        expect(ready?.header['s'], 'r');

        // Both workers send EOF without writing incomplete_second.bin
        Future<void> sendEmptyWorker(int idx) async {
          final w = await connectTransferSocket(
            host: '127.0.0.1',
            port: port,
            useTls: true,
            timeout: const Duration(seconds: 5),
            expectedPeerFingerprint: rxIdentity.certFingerprint,
          );
          w.write(
            '${jsonEncode({'v': 2, 'role': 'data', 'sessionId': sid, 'workerIndex': idx})}\n',
          );
          w.add(buildV2EofFrame());
          await w.flush();
          await w.close();
        }

        await Future.wait([sendEmptyWorker(0), sendEmptyWorker(1)]);
        await failedOrCancelled.future.timeout(const Duration(seconds: 5));
        ctrl.destroy();

        expect(File(p.join(receiveDir.path, 'zero_first.txt')).existsSync(), isFalse);
        expect(File(p.join(receiveDir.path, 'incomplete_second.bin')).existsSync(), isFalse);
        expect(
          receiveDir.listSync().where((e) => e.path.endsWith('.daphq-partial')),
          isEmpty,
        );
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }
    });

    test(
      'direct_control over LAN TLS verifies ECDSA proof, returns Direct host credentials, and rejects spoofed requests',
      () async {
        final rxIdentity = await DeviceIdentityService(
          directoryProvider: () async => Directory(p.join(tempRoot.path, 'dc_rx')),
        ).loadOrCreate();
        final txIdentity = await DeviceIdentityService(
          directoryProvider: () async => Directory(p.join(tempRoot.path, 'dc_tx')),
        ).loadOrCreate();
        final receiver = ReceiverController();
        final listening = Completer<int>();
        final stopped = Completer<void>();
        DirectControlRequest? observedReq;

        unawaited(
          receiver.startReceiver(
            saveDirectory: receiveDir.path,
            deviceName: 'DirectControlRx',
            port: 0,
            tlsContext: rxIdentity.createServerContext(),
            localIdentity: rxIdentity,
            onListening: (p0) {
              if (!listening.isCompleted) listening.complete(p0);
            },
            freeBytesProvider: () async => 1024 * 1024 * 1024,
            onUpdate: (_) {},
            onRequestAuth: (_, _, _, _) async => true,
            onDirectControlRequest: (req) async {
              observedReq = req;
              return <String, dynamic>{
                'ok': true,
                'ssid': 'DIRECT-DQ-9911',
                'psk': 'SecretPass9911',
                'hostIp': '192.168.49.1',
                'port': 62004,
                'frequencyMhz': 5180,
                'reverseConnect': false,
              };
            },
            onDone: () {
              if (!stopped.isCompleted) stopped.complete();
            },
          ),
        );

        final port = await listening.future.timeout(const Duration(seconds: 5));
        try {
          // 1. Valid signed request succeeds without ending receiver loop
          final resp = await sendDirectControl(
            host: '127.0.0.1',
            port: port,
            localIdentity: txIdentity,
            localDeviceName: 'WinLaptop',
            localPort: 62004,
            action: 'startHostAndWait',
            expectedPeerFingerprint: rxIdentity.certFingerprint,
          );
          expect(resp['ok'], isTrue);
          expect(resp['ssid'], 'DIRECT-DQ-9911');
          expect(resp['hostIp'], '192.168.49.1');
          expect(observedReq?.isIdentityVerified, isTrue);
          expect(observedReq?.senderPeerId, txIdentity.peerId);
          expect(observedReq?.action, 'startHostAndWait');

          // 2. Spoofed / invalid ECDSA signature is strictly rejected
          final rogueSock = await connectTransferSocket(
            host: '127.0.0.1',
            port: port,
            useTls: true,
            timeout: const Duration(seconds: 5),
            expectedPeerFingerprint: rxIdentity.certFingerprint,
          );
          rogueSock.write(
            '${jsonEncode({
              'v': 2,
              'role': 'direct_control',
              'requestId': 'forged-req-1',
              'action': 'joinHost',
              'peerId': txIdentity.peerId,
              'peerName': 'EvilSpoof',
              'senderFp': txIdentity.certFingerprint,
              'senderCertPem': txIdentity.certificatePem,
              'senderProof': 'invalid-base64-sig',
              'ssid': 'EVIL-AP',
              'psk': '12345678',
              'hostIp': '10.0.0.9',
            })}\n',
          );
          await rogueSock.flush();
          final rogueResp = await BufferedSocketReader(rogueSock).readJsonHeader(
            maxHeaderBytes: 64 * 1024,
            timeout: const Duration(seconds: 5),
          );
          rogueSock.destroy();
          expect(rogueResp?.header['ok'], isFalse);
          expect(rogueResp?.header['error'], 'unverifiedSender');
        } finally {
          receiver.stop();
          await stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test('TransferSpeedTracker smooths instantaneous spikes with EMA and aligns chunk size to 512 KB', () {
      expect(daphqChunkSizeBytes, 512 * 1024);

      final emitted = <double>[];
      var fakeNow = DateTime(2026, 11, 14, 12, 0, 0);
      final tracker = TransferSpeedTracker(
        nowProvider: () => fakeNow,
        intervalMs: 500,
        alpha: 0.35,
      );

      // Sub-interval writes do not emit noisy samples.
      fakeNow = fakeNow.add(const Duration(milliseconds: 100));
      tracker.recordBytes(10 * 1024 * 1024, 'a.bin', (spd, _) => emitted.add(spd));
      expect(emitted, isEmpty);

      // Sample 1 after 600ms (~20 MB total over 600ms = ~33.33 MB/s baseline).
      fakeNow = fakeNow.add(const Duration(milliseconds: 500));
      tracker.recordBytes(10 * 1024 * 1024, 'a.bin', (spd, _) => emitted.add(spd));
      expect(emitted, hasLength(1));
      final first = emitted.first;
      expect(first, closeTo(33.33, 0.2));

      // Sample 2 suffers a stall (0 bytes extra, 550ms elapsed with only small 1 MB tail).
      fakeNow = fakeNow.add(const Duration(milliseconds: 550));
      tracker.recordBytes(1 * 1024 * 1024, 'a.bin', (spd, _) => emitted.add(spd));
      expect(emitted, hasLength(2));
      // Instant speed was ~1.81 MB/s, EMA should cushion (> 20 MB/s, not crash to 1.8).
      expect(emitted[1], greaterThan(20.0));
      expect(emitted[1], lessThan(first));
    });

    test('V2OrderedChunkCoalescer coalesces out-of-order chunks and resolves delayed head chunks', () {
      const kChunk = 512 * 1024;
      Uint8List makeChunk(int offset, int fillByte) =>
          Uint8List(kChunk)..fillRange(0, kChunk, fillByte);

      final coalescer = V2OrderedChunkCoalescer();
      coalescer.enqueue(kChunk, makeChunk(kChunk, 0x22));
      coalescer.enqueue(kChunk * 2, makeChunk(kChunk * 2, 0x33));
      coalescer.enqueue(kChunk * 3, makeChunk(kChunk * 3, 0x44));
      expect(coalescer.pendingBytes, kChunk * 3);

      // Without fallback, holds briefly for head offset 0 so contiguous runs merge.
      expect(
        coalescer.takeNextBatch(maxBatchBytes: 2 * 1024 * 1024),
        isNull,
      );

      // Once offset 0 arrives, all 4 chunks coalesce into one 2 MB batch.
      coalescer.enqueue(0, makeChunk(0, 0x11));
      final batch = coalescer.takeNextBatch(maxBatchBytes: 2 * 1024 * 1024);
      expect(batch, isNotNull);
      expect(batch!.offset, 0);
      expect(batch.bytes.length, 4 * kChunk);
      expect(batch.bytes[0], 0x11);
      expect(batch.bytes[kChunk], 0x22);
      expect(batch.bytes[kChunk * 2], 0x33);
      expect(batch.bytes[kChunk * 3], 0x44);
      expect(coalescer.pendingBytes, 0);
      expect(coalescer.nextInOrderOffset, 4 * kChunk);

      // Out-of-order high-water fallback test: flush hole-adjacent tail, then bridge head.
      final skewed = V2OrderedChunkCoalescer();
      skewed.enqueue(kChunk, makeChunk(kChunk, 0xAA));
      skewed.enqueue(kChunk * 2, makeChunk(kChunk * 2, 0xBB));
      final tailBatch = skewed.takeNextBatch(allowOutOfOrderFallback: true);
      expect(tailBatch?.offset, kChunk);
      expect(tailBatch?.bytes.length, 2 * kChunk);
      expect(skewed.nextInOrderOffset, 0);

      skewed.enqueue(0, makeChunk(0, 0x01));
      skewed.enqueue(kChunk * 3, makeChunk(kChunk * 3, 0xCC));
      final headBatch = skewed.takeNextBatch();
      expect(headBatch?.offset, 0);
      expect(headBatch?.bytes.length, kChunk);
      expect(skewed.nextInOrderOffset, kChunk * 3);

      final tail2 = skewed.takeNextBatch();
      expect(tail2?.offset, kChunk * 3);
      expect(skewed.nextInOrderOffset, kChunk * 4);
    });

    test('4-stream 512 KB pipelined TLS transfer delivers >3.2 MB file byte-identically', () async {
      const size = 3 * 1024 * 1024 + 256 * 1024;
      final sourceBytes = Uint8List(size);
      for (int i = 0; i < size; i++) {
        sourceBytes[i] = (i * 7 + (i >> 9)) & 0xFF;
      }
      final srcFile = File(p.join(sendDir.path, 'large_pipeline.bin'));
      await srcFile.writeAsBytes(sourceBytes);

      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();
      final done = Completer<void>();
      final updates = <TransferModel>[];

      unawaited(
        receiver.startReceiver(
          saveDirectory: receiveDir.path,
          deviceName: 'PipeRx',
          port: 0,
          tlsContext: rxIdentity.createServerContext(),
          localIdentity: rxIdentity,
          onListening: (boundPort) {
            if (!listening.isCompleted) listening.complete(boundPort);
          },
          freeBytesProvider: () async => 1024 * 1024 * 1024,
          onUpdate: (m) {
            updates.add(m);
            if (m.phase == TransferPhase.done && !done.isCompleted) {
              done.complete();
            }
          },
          onRequestAuth: (_, _, _, _) async => false,
          onRequestAuthV2: (req) async => req.isIdentityVerified,
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      try {
        await SenderController().sendData(
          paths: [srcFile.path],
          targetIp: '127.0.0.1',
          port: port,
          targetDeviceName: 'PipeRx',
          senderDeviceName: 'PipeTx',
          useTls: true,
          expectedPeerFingerprint: rxIdentity.certFingerprint,
          localIdentity: txIdentity,
          onUpdate: (_) {},
        );
        await done.future.timeout(const Duration(seconds: 15));
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }

      final receivedFile = File(p.join(receiveDir.path, 'large_pipeline.bin'));
      expect(await receivedFile.exists(), isTrue);
      expect(await receivedFile.readAsBytes(), equals(sourceBytes));
      final partials = receiveDir
          .listSync()
          .where((e) => e.path.endsWith('.daphq-partial'))
          .toList();
      expect(partials, isEmpty);
    });

    test(
      'reverse-connect TLS auth rejection stops 4-stream sender immediately with TransferPhase.cancelled',
      () async {
        final payload = Uint8List.fromList(List<int>.generate(128 * 1024, (i) => i & 0xFF));
        final file = File(p.join(sendDir.path, 'reject_me.bin'));
        await file.writeAsBytes(payload);

        final sender = SenderController();
        final reverseListening = Completer<int>();
        final updates = <TransferModel>[];

        final sendFuture = sender.sendData(
          paths: [file.path],
          targetIp: '127.0.0.1',
          port: 0,
          targetDeviceName: 'WinRx',
          senderDeviceName: 'AndroidTx',
          useTls: true,
          localIdentity: txIdentity,
          expectedPeerFingerprint: rxIdentity.certFingerprint,
          parallelStreams: 4,
          listenForReverseReceiver: true,
          onReverseListening: (boundPort) {
            if (!reverseListening.isCompleted) {
              reverseListening.complete(boundPort);
            }
          },
          onUpdate: updates.add,
        );

        final listenPort = await reverseListening.future.timeout(const Duration(seconds: 5));
        final sendExpectation = expectLater(
          sendFuture.timeout(const Duration(seconds: 3)),
          throwsA(
            isA<TransferSendException>()
                .having((e) => e.phase, 'phase', TransferPhase.cancelled)
                .having((e) => e.message.toLowerCase(), 'message', contains('rejected')),
          ),
        );
        final receiver = ReceiverController();

        await receiver.acceptReverseTransfer(
          senderIp: '127.0.0.1',
          port: listenPort,
          saveDirectory: receiveDir.path,
          deviceName: 'WinRx',
          useTls: true,
          expectedSenderFingerprint: txIdentity.certFingerprint,
          localIdentity: rxIdentity,
          freeBytesProvider: () async => 1024 * 1024 * 1024,
          onUpdate: (_) {},
          onRequestAuth: (_, _, _, _) async => false,
          onRequestAuthV2: (_) async => false,
        );

        await sendExpectation;
        expect(updates.last.phase, TransferPhase.cancelled);
        expect(File(p.join(receiveDir.path, 'reject_me.bin')).existsSync(), isFalse);
      },
    );

    test(
      'mid-transfer cancelActiveTransfer stops 4-stream TLS reverse sender immediately',
      () async {
        const size = 4 * 1024 * 1024;
        final payload = Uint8List.fromList(
          List<int>.generate(size, (i) => (i * 13) & 0xFF),
        );
        final file = File(p.join(sendDir.path, 'cancel_mid_stream.bin'));
        await file.writeAsBytes(payload);

        final sender = SenderController();
        final reverseListening = Completer<int>();
        final startedReceiving = Completer<void>();
        final senderUpdates = <TransferModel>[];

        final sendFuture = sender.sendData(
          paths: [file.path],
          targetIp: '127.0.0.1',
          port: 0,
          targetDeviceName: 'WinRx',
          senderDeviceName: 'AndroidTx',
          useTls: true,
          localIdentity: txIdentity,
          expectedPeerFingerprint: rxIdentity.certFingerprint,
          parallelStreams: 4,
          listenForReverseReceiver: true,
          onReverseListening: (boundPort) {
            if (!reverseListening.isCompleted) {
              reverseListening.complete(boundPort);
            }
          },
          onUpdate: senderUpdates.add,
        );

        final listenPort = await reverseListening.future.timeout(const Duration(seconds: 5));
        final receiver = ReceiverController();

        final acceptFuture = receiver.acceptReverseTransfer(
          senderIp: '127.0.0.1',
          port: listenPort,
          saveDirectory: receiveDir.path,
          deviceName: 'WinRx',
          useTls: true,
          expectedSenderFingerprint: txIdentity.certFingerprint,
          localIdentity: rxIdentity,
          freeBytesProvider: () async => 1024 * 1024 * 1024,
          onUpdate: (m) {
            if (m.phase == TransferPhase.receiving && !startedReceiving.isCompleted) {
              startedReceiving.complete();
            }
          },
          onRequestAuth: (_, _, _, _) async => true,
          onRequestAuthV2: (_) async => true,
        );

        await startedReceiving.future.timeout(const Duration(seconds: 5));
        receiver.cancelActiveTransfer(reason: 'Cancelled by Receiver');

        await expectLater(
          sendFuture.timeout(const Duration(seconds: 3)),
          throwsA(
            isA<TransferSendException>().having(
              (e) => e.phase,
              'phase',
              TransferPhase.cancelled,
            ),
          ),
        );
        await acceptFuture.timeout(const Duration(seconds: 3));
        expect(senderUpdates.last.phase, TransferPhase.cancelled);
        expect(
          File(p.join(receiveDir.path, 'cancel_mid_stream.bin')).existsSync(),
          isFalse,
        );
      },
    );

    test(
      'reverse READY handshake echoes directFrequencyMhz and forward mid-stream cancel stops sender',
      () async {
        const size = 3 * 1024 * 1024;
        final payload = Uint8List.fromList(
          List<int>.generate(size, (i) => (i * 19) & 0xFF),
        );
        final okFile = File(p.join(sendDir.path, 'freq_echo.bin'));
        await okFile.writeAsBytes(payload.sublist(0, 65536));

        final sender = SenderController();
        final reverseListening = Completer<int>();
        final reportedFreqs = <int>[];

        final sendFuture = sender.sendData(
          paths: [okFile.path],
          targetIp: '127.0.0.1',
          port: 0,
          targetDeviceName: 'WinRxFreq',
          senderDeviceName: 'AndroidTxFreq',
          useTls: true,
          localIdentity: txIdentity,
          expectedPeerFingerprint: rxIdentity.certFingerprint,
          parallelStreams: 4,
          listenForReverseReceiver: true,
          onReverseListening: (boundPort) {
            if (!reverseListening.isCompleted) {
              reverseListening.complete(boundPort);
            }
          },
          onPeerReportedFrequency: reportedFreqs.add,
          onUpdate: (_) {},
        );

        final listenPort = await reverseListening.future.timeout(const Duration(seconds: 5));
        final receiver = ReceiverController();
        await receiver.acceptReverseTransfer(
          senderIp: '127.0.0.1',
          port: listenPort,
          saveDirectory: receiveDir.path,
          deviceName: 'WinRxFreq',
          useTls: true,
          expectedSenderFingerprint: txIdentity.certFingerprint,
          localIdentity: rxIdentity,
          directFrequencyMhz: 5745,
          freeBytesProvider: () async => 1024 * 1024 * 1024,
          onUpdate: (_) {},
          onRequestAuth: (_, _, _, _) async => true,
          onRequestAuthV2: (_) async => true,
        );
        await sendFuture.timeout(const Duration(seconds: 5));
        expect(reportedFreqs, contains(5745));

        // Now verify forward 4-stream TLS mid-transfer cancelActiveTransfer stops sender immediately.
        final largeFile = File(p.join(sendDir.path, 'forward_cancel_mid.bin'));
        await largeFile.writeAsBytes(payload);
        final fwdReceiver = ReceiverController();
        final listening = Completer<int>();
        final receivingStarted = Completer<void>();
        final stopped = Completer<void>();

        unawaited(
          fwdReceiver.startReceiver(
            saveDirectory: receiveDir.path,
            deviceName: 'AndroidRx',
            port: 0,
            tlsContext: rxIdentity.createServerContext(),
            localIdentity: rxIdentity,
            onListening: (p) {
              if (!listening.isCompleted) listening.complete(p);
            },
            freeBytesProvider: () async => 1024 * 1024 * 1024,
            onUpdate: (m) {
              if (m.phase == TransferPhase.receiving && !receivingStarted.isCompleted) {
                receivingStarted.complete();
              }
            },
            onRequestAuth: (_, _, _, _) async => true,
            onRequestAuthV2: (_) async => true,
            onDone: () {
              if (!stopped.isCompleted) stopped.complete();
            },
          ),
        );

        final fwdPort = await listening.future.timeout(const Duration(seconds: 5));
        try {
          final fwdSender = SenderController();
          final fwdSendFuture = fwdSender.sendData(
            paths: [largeFile.path],
            targetIp: '127.0.0.1',
            port: fwdPort,
            targetDeviceName: 'AndroidRx',
            senderDeviceName: 'WinTx',
            useTls: true,
            expectedPeerFingerprint: rxIdentity.certFingerprint,
            localIdentity: txIdentity,
            parallelStreams: 4,
            onUpdate: (_) {},
          );
          await receivingStarted.future.timeout(const Duration(seconds: 5));
          final fwdExpectation = expectLater(
            fwdSendFuture.timeout(const Duration(seconds: 3)),
            throwsA(
              isA<TransferSendException>().having(
                (e) => e.phase,
                'phase',
                TransferPhase.cancelled,
              ),
            ),
          );
          fwdReceiver.cancelActiveTransfer(reason: 'Cancelled by Receiver');
          await fwdExpectation;
          await fwdReceiver.waitForPendingRejection().timeout(const Duration(seconds: 2));
        } finally {
          fwdReceiver.stop();
          await stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test(
      'acceptReverseTransfer retries transient SocketException when sender binds shortly after dial begins',
      () async {
        final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final delayedPort = probe.port;
        await probe.close();

        final payload = Uint8List.fromList(
          List<int>.generate(128 * 1024, (i) => (i * 31) & 0xFF),
        );
        final srcFile = File(p.join(sendDir.path, 'delayed_reverse.bin'));
        await srcFile.writeAsBytes(payload);

        final receiver = ReceiverController();
        final rxUpdates = <TransferModel>[];
        final acceptFuture = receiver.acceptReverseTransfer(
          senderIp: '127.0.0.1',
          port: delayedPort,
          saveDirectory: receiveDir.path,
          deviceName: 'WinRxDelayed',
          useTls: true,
          expectedSenderFingerprint: txIdentity.certFingerprint,
          localIdentity: rxIdentity,
          freeBytesProvider: () async => 1024 * 1024 * 1024,
          onUpdate: rxUpdates.add,
          onRequestAuth: (_, _, _, _) async => true,
          onRequestAuthV2: (_) async => true,
        );

        // Bind the sender reverse listener 350ms AFTER receiver started dialing.
        await Future<void>.delayed(const Duration(milliseconds: 350));
        final sender = SenderController();
        final sendFuture = sender.sendData(
          paths: [srcFile.path],
          targetIp: '127.0.0.1',
          port: delayedPort,
          targetDeviceName: 'WinRxDelayed',
          senderDeviceName: 'AndroidTxDelayed',
          useTls: true,
          localIdentity: txIdentity,
          expectedPeerFingerprint: rxIdentity.certFingerprint,
          parallelStreams: 2,
          listenForReverseReceiver: true,
          onUpdate: (_) {},
        );

        await Future.wait([
          sendFuture.timeout(const Duration(seconds: 8)),
          acceptFuture.timeout(const Duration(seconds: 8)),
        ]);

        expect(
          rxUpdates.any((u) => u.phase == TransferPhase.failed),
          isFalse,
        );
        expect(rxUpdates.last.phase, TransferPhase.done);
        final saved = File(p.join(receiveDir.path, 'delayed_reverse.bin'));
        expect(saved.existsSync(), isTrue);
        expect(await saved.readAsBytes(), equals(payload));
      },
    );

    test(
      'acceptReverseTransfer pre-header failure does not emit TransferPhase.failed',
      () async {
        final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final closedPort = probe.port;
        await probe.close();

        final receiver = ReceiverController();
        final rxUpdates = <TransferModel>[];
        bool doneCalled = false;

        await receiver.acceptReverseTransfer(
          senderIp: '127.0.0.1',
          port: closedPort,
          saveDirectory: receiveDir.path,
          deviceName: 'WinRxPreHeaderFail',
          useTls: false,
          onUpdate: rxUpdates.add,
          onRequestAuth: (_, _, _, _) async => true,
          onDone: () => doneCalled = true,
        );

        expect(
          rxUpdates.any((u) => u.phase == TransferPhase.failed),
          isFalse,
          reason: 'Pre-header direct setup failures must not flash failed UI errors',
        );
        expect(doneCalled, isTrue);
      },
    );

    test(
      'reverse-connect FIFO data worker queue completes immediately when worker 2 arrives before worker 0',
      () async {
        final payload = Uint8List.fromList(
          List<int>.generate(600 * 1024, (i) => (i * 13) & 0xFF),
        );
        final srcFile = File(p.join(sendDir.path, 'fifo_workers.bin'));
        await srcFile.writeAsBytes(payload);

        final sender = SenderController();
        final listening = Completer<int>();
        final sendUpdates = <TransferModel>[];
        final sendFuture = sender.sendData(
          paths: [srcFile.path],
          targetIp: '127.0.0.1',
          port: 0,
          targetDeviceName: 'CustomRx',
          senderDeviceName: 'AndroidTx',
          useTls: false,
          parallelStreams: 4,
          listenForReverseReceiver: true,
          onReverseListening: (p) {
            if (!listening.isCompleted) listening.complete(p);
          },
          onUpdate: sendUpdates.add,
        );

        final port = await listening.future.timeout(const Duration(seconds: 5));
        final control = await Socket.connect('127.0.0.1', port);
        control.setOption(SocketOption.tcpNoDelay, true);
        final reader = BufferedSocketReader(control);
        addTearDown(() async {
          await reader.cancel();
          control.destroy();
        });

        control.write('${jsonEncode({'v': 2, 'role': 'reverse_control'})}\n');
        await control.flush();

        final headerRes = await reader.readJsonHeader(
          maxHeaderBytes: 64 * 1024,
          timeout: const Duration(seconds: 5),
        );
        expect(headerRes, isNotNull);
        final meta = headerRes!.header;
        final sessionId = meta['sessionId'] as String;
        final dataPort = (meta['dataPort'] as num?)?.toInt() ?? port;

        // Deliberately connect workerIndex 3 FIRST (before READY) so it lands in
        // _reverseUnclaimedData and gets claimed by acquireWorkerSocket(0), then
        // send READY and connect workerIndex 2, 1, 0 afterward — previously
        // deadlocking acquireWorkerSocket(3) for 15 seconds on a Map<int, Completer>.
        final workerSockets = <Socket>[];
        final workerReaders = <BufferedSocketReader>[];
        addTearDown(() async {
          for (final r in workerReaders) {
            await r.cancel();
          }
          for (final s in workerSockets) {
            s.destroy();
          }
        });

        Future<void> openWorker(int workerIndex) async {
          final ws = await Socket.connect('127.0.0.1', dataPort);
          ws.setOption(SocketOption.tcpNoDelay, true);
          ws.write(
            '${jsonEncode({'v': 2, 'role': 'data', 'sessionId': sessionId, 'workerIndex': workerIndex})}\n',
          );
          await ws.flush();
          workerSockets.add(ws);
          workerReaders.add(BufferedSocketReader(ws));
        }

        await openWorker(3);
        await Future<void>.delayed(const Duration(milliseconds: 40));

        // Send v2 READY negotiating 4 parallel streams.
        control.write('${jsonEncode({'s': 'r', 'v': 2, 'streams': 4})}\n');
        await control.flush();
        await Future<void>.delayed(const Duration(milliseconds: 40));

        for (final workerIndex in [2, 1, 0]) {
          await openWorker(workerIndex);
        }

        // Drain incoming framed chunks on all 4 data workers.
        final received = Uint8List(payload.length);
        int totalReceived = 0;

        Future<void> drainFramed(BufferedSocketReader r) {
          return consumeV2WorkerFrames(
            reader: r,
            chunkTimeout: const Duration(seconds: 5),
            isCancelled: () => false,
            onChunk: (fileIdx, fileOffset, chunk) {
              if (chunk.isNotEmpty) {
                received.setRange(fileOffset, fileOffset + chunk.length, chunk);
                totalReceived += chunk.length;
              }
            },
          );
        }

        await Future.wait(
          workerReaders.map(drainFramed),
        ).timeout(const Duration(seconds: 5));

        control.write('{"s":"d"}\n');
        await control.flush();
        await control.close();

        await sendFuture.timeout(const Duration(seconds: 5));
        expect(totalReceived, payload.length);
        expect(received, equals(payload));
        expect(sendUpdates.last.phase, TransferPhase.done);
      },
    );

    test(
      'preserves nested empty subfolders alongside real files and remaps duplicate folder root cleanly',
      () async {
        final projectDir = Directory(p.join(sendDir.path, 'Project'));
        final docsDir = Directory(p.join(projectDir.path, 'docs'));
        final emptySub = Directory(p.join(projectDir.path, 'empty_sub'));
        final deepEmpty = Directory(
          p.join(projectDir.path, 'nested', 'deep_empty'),
        );
        docsDir.createSync(recursive: true);
        emptySub.createSync(recursive: true);
        deepEmpty.createSync(recursive: true);

        final readme = File(p.join(docsDir.path, 'readme.txt'));
        await readme.writeAsString('hello empty subfolder world');

        final receiver = ReceiverController();
        final listening = Completer<int>();
        final stopped = Completer<void>();
        int completedCount = 0;
        Completer<void> nextDone = Completer<void>();

        unawaited(
          receiver.startReceiver(
            saveDirectory: receiveDir.path,
            deviceName: 'FolderRx',
            port: 0,
            tlsContext: rxIdentity.createServerContext(),
            localIdentity: rxIdentity,
            onListening: (boundPort) {
              if (!listening.isCompleted) listening.complete(boundPort);
            },
            freeBytesProvider: () async => 1024 * 1024 * 1024,
            onUpdate: (m) {
              if (m.phase == TransferPhase.done) {
                completedCount++;
                if (!nextDone.isCompleted) nextDone.complete();
              }
            },
            onRequestAuth: (_, _, _, _) async => true,
            onDone: () {
              if (!stopped.isCompleted) stopped.complete();
            },
          ),
        );

        final port = await listening.future.timeout(const Duration(seconds: 5));
        try {
          // 1. First transfer: original Project/ directory with files + empty subfolders
          await SenderController().sendData(
            paths: [projectDir.path],
            targetIp: '127.0.0.1',
            port: port,
            targetDeviceName: 'FolderRx',
            senderDeviceName: 'FolderTx',
            useTls: true,
            parallelStreams: 4,
            expectedPeerFingerprint: rxIdentity.certFingerprint,
            localIdentity: txIdentity,
            onUpdate: (_) {},
          );
          await nextDone.future.timeout(const Duration(seconds: 5));

          expect(
            await File(
              p.join(receiveDir.path, 'Project', 'docs', 'readme.txt'),
            ).readAsString(),
            'hello empty subfolder world',
          );
          expect(
            Directory(p.join(receiveDir.path, 'Project', 'empty_sub'))
                .existsSync(),
            isTrue,
          );
          expect(
            Directory(
              p.join(receiveDir.path, 'Project', 'nested', 'deep_empty'),
            ).existsSync(),
            isTrue,
          );

          // 2. Duplicate transfer: root remaps to Project (1) for BOTH files and emptyDirs
          nextDone = Completer<void>();
          await SenderController().sendData(
            paths: [projectDir.path],
            targetIp: '127.0.0.1',
            port: port,
            targetDeviceName: 'FolderRx',
            senderDeviceName: 'FolderTx',
            useTls: true,
            parallelStreams: 4,
            expectedPeerFingerprint: rxIdentity.certFingerprint,
            localIdentity: txIdentity,
            onUpdate: (_) {},
          );
          await nextDone.future.timeout(const Duration(seconds: 5));

          expect(completedCount, 2);
          expect(
            await File(
              p.join(receiveDir.path, 'Project (1)', 'docs', 'readme.txt'),
            ).readAsString(),
            'hello empty subfolder world',
          );
          expect(
            Directory(p.join(receiveDir.path, 'Project (1)', 'empty_sub'))
                .existsSync(),
            isTrue,
          );
          expect(
            Directory(
              p.join(receiveDir.path, 'Project (1)', 'nested', 'deep_empty'),
            ).existsSync(),
            isTrue,
          );
        } finally {
          receiver.stop();
          await stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test(
      'transfers a single 0-byte file and a completely empty folder end-to-end cleanly',
      () async {
        final zeroFile = File(p.join(sendDir.path, 'empty.txt'));
        await zeroFile.writeAsBytes(const <int>[]);

        final emptyTree = Directory(
          p.join(sendDir.path, 'OnlyEmpty', 'nested_empty'),
        );
        emptyTree.createSync(recursive: true);
        final emptyRoot = Directory(p.join(sendDir.path, 'OnlyEmpty'));

        final receiver = ReceiverController();
        final listening = Completer<int>();
        final stopped = Completer<void>();
        Completer<void> nextDone = Completer<void>();

        unawaited(
          receiver.startReceiver(
            saveDirectory: receiveDir.path,
            deviceName: 'ZeroRx',
            port: 0,
            tlsContext: rxIdentity.createServerContext(),
            localIdentity: rxIdentity,
            onListening: (boundPort) {
              if (!listening.isCompleted) listening.complete(boundPort);
            },
            freeBytesProvider: () async => 1024 * 1024 * 1024,
            onUpdate: (m) {
              if (m.phase == TransferPhase.done && !nextDone.isCompleted) {
                nextDone.complete();
              }
            },
            onRequestAuth: (_, _, _, _) async => true,
            onDone: () {
              if (!stopped.isCompleted) stopped.complete();
            },
          ),
        );

        final port = await listening.future.timeout(const Duration(seconds: 5));
        try {
          // 1. Single 0-byte file
          final zeroUpdates = <TransferModel>[];
          await SenderController().sendData(
            paths: [zeroFile.path],
            targetIp: '127.0.0.1',
            port: port,
            targetDeviceName: 'ZeroRx',
            senderDeviceName: 'ZeroTx',
            useTls: true,
            parallelStreams: 4,
            expectedPeerFingerprint: rxIdentity.certFingerprint,
            localIdentity: txIdentity,
            onUpdate: zeroUpdates.add,
          );
          await nextDone.future.timeout(const Duration(seconds: 5));

          final savedZero = File(p.join(receiveDir.path, 'empty.txt'));
          expect(savedZero.existsSync(), isTrue);
          expect(savedZero.lengthSync(), 0);
          expect(zeroUpdates.last.phase, TransferPhase.done);

          // 2. Completely empty nested folder
          nextDone = Completer<void>();
          final folderUpdates = <TransferModel>[];
          await SenderController().sendData(
            paths: [emptyRoot.path],
            targetIp: '127.0.0.1',
            port: port,
            targetDeviceName: 'ZeroRx',
            senderDeviceName: 'ZeroTx',
            useTls: true,
            parallelStreams: 4,
            expectedPeerFingerprint: rxIdentity.certFingerprint,
            localIdentity: txIdentity,
            onUpdate: folderUpdates.add,
          );
          await nextDone.future.timeout(const Duration(seconds: 5));

          expect(
            Directory(
              p.join(receiveDir.path, 'OnlyEmpty', 'nested_empty'),
            ).existsSync(),
            isTrue,
          );
          expect(folderUpdates.last.phase, TransferPhase.done);
        } finally {
          receiver.stop();
          await stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test(
      'rejects traversal paths in emptyDirs with INVALID_PATH and leaves zero stray folders',
      () async {
        final receiver = ReceiverController();
        final listening = Completer<int>();
        final stopped = Completer<void>();

        unawaited(
          receiver.startReceiver(
            saveDirectory: receiveDir.path,
            deviceName: 'SecEmptyRx',
            port: 0,
            tlsContext: rxIdentity.createServerContext(),
            localIdentity: rxIdentity,
            onListening: (boundPort) {
              if (!listening.isCompleted) listening.complete(boundPort);
            },
            freeBytesProvider: () async => 1024 * 1024 * 1024,
            onUpdate: (_) {},
            onRequestAuth: (_, _, _, _) async => true,
            onDone: () {
              if (!stopped.isCompleted) stopped.complete();
            },
          ),
        );

        final port = await listening.future.timeout(const Duration(seconds: 5));
        try {
          final sock = await connectTransferSocket(
            host: '127.0.0.1',
            port: port,
            useTls: true,
            timeout: const Duration(seconds: 5),
            expectedPeerFingerprint: rxIdentity.certFingerprint,
          );
          final reader = BufferedSocketReader(sock);
          addTearDown(() async {
            await reader.cancel();
            sock.destroy();
          });

          sock.write(
            '${jsonEncode({
              'v': 2,
              'sessionId': 'empty-traversal-sid',
              'streams': 1,
              'fileName': 'MaliciousFolder',
              'fileSize': 0,
              'senderDeviceName': 'Attacker',
              'isFolder': true,
              'files': const <Map<String, dynamic>>[],
              'emptyDirs': const ['../escaped_empty_dir'],
            })}\n',
          );
          await sock.flush();

          final reply = await reader.readJsonHeader(
            maxHeaderBytes: 64 * 1024,
            timeout: const Duration(seconds: 5),
          );
          expect(reply?.header['status'], 'REJECTED');
          expect(reply?.header['reason'], 'INVALID_PATH');
          expect(
            Directory(
              p.join(receiveDir.parent.path, 'escaped_empty_dir'),
            ).existsSync(),
            isFalse,
          );
        } finally {
          receiver.stop();
          await stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );
  });

  group('bindTransferServer resilient fallback', () {
    Future<int> reserveFreeTcpPort() async {
      final probe = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
      final port = probe.port;
      await probe.close();
      return port;
    }

    test('falls back immediately to alternate TCP port when primary throws OS error 10013', () async {
      final fallbackPort = await reserveFreeTcpPort();
      final attempts = <int>[];

      final bound = await bindTransferServer(
        port: 62004,
        fallbackPorts: [fallbackPort],
        retryDelay: const Duration(milliseconds: 10),
        maxAttempts: 2,
        isCancelled: () => false,
        onAttempt: (attempt, _) => attempts.add(attempt),
        plainBinder: (addr, port, {bool shared = true}) async {
          if (port == 62004) {
            throw const SocketException(
              'Excluded by Windows NAT',
              osError: OSError('WSAEACCES', 10013),
            );
          }
          return ServerSocket.bind(addr, port, shared: shared);
        },
      );

      expect(bound.plain, isNotNull);
      addTearDown(() => bound.plain!.close());
      expect(bound.plain!.port, fallbackPort);
      expect(attempts, [1]);

      final client = await Socket.connect('127.0.0.1', fallbackPort);
      await client.close();
    });

    test('falls back immediately to alternate TCP port when primary throws OS error 10048', () async {
      final fallbackPort = await reserveFreeTcpPort();

      final bound = await bindTransferServer(
        port: 62004,
        fallbackPorts: [fallbackPort],
        retryDelay: const Duration(milliseconds: 10),
        maxAttempts: 2,
        isCancelled: () => false,
        onAttempt: (_, _) {},
        plainBinder: (addr, port, {bool shared = true}) async {
          if (port == 62004) {
            throw const SocketException(
              'Address already in use',
              osError: OSError('WSAEADDRINUSE', 10048),
            );
          }
          return ServerSocket.bind(addr, port, shared: shared);
        },
      );

      expect(bound.plain, isNotNull);
      addTearDown(() => bound.plain!.close());
      expect(bound.plain!.port, fallbackPort);
    });
  });

  group('Refutation Gate Protocol Security & Integrity Regressions', () {
    late Directory tempRoot;
    late Directory sendDir;
    late Directory recvDir;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('daphq_refute_proto_');
      sendDir = await Directory('${tempRoot.path}/send').create();
      recvDir = await Directory('${tempRoot.path}/recv').create();
    });

    tearDown(() async {
      try {
        await tempRoot.delete(recursive: true);
      } catch (_) {}
    });

    test('Router LAN TLS 4-stream transfer never advertises plaintext dataPort and completes over pinned TLS', () async {
      final rxIdentity = await DeviceIdentityService(
        directoryProvider: () async => Directory('${tempRoot.path}/rx_id')..createSync(),
      ).loadOrCreate();
      final txIdentity = await DeviceIdentityService(
        directoryProvider: () async => Directory('${tempRoot.path}/tx_id')..createSync(),
      ).loadOrCreate();

      int? trackedDirectFreq;
      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: recvDir.path,
          deviceName: 'LanRx',
          port: 0,
          tlsContext: rxIdentity.createServerContext(),
          localIdentity: rxIdentity,
          directFrequencyProvider: () => trackedDirectFreq,
          isPrivateDirectLinkProvider: () => false,
          onPeerReportedFrequency: (f) => trackedDirectFreq = f,
          onListening: (p) {
            if (!listening.isCompleted) listening.complete(p);
          },
          onUpdate: (_) {},
          onRequestAuth: (_, _, _, _) async => true,
          onRequestAuthV2: (_) async => true,
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      try {
        // Connect as a raw TLS control client that ALSO attempts to poison
        // directFrequencyProvider by spoofing `"freqMhz": 5180` on Router LAN.
        final ctrl = await connectTransferSocket(
          host: '127.0.0.1',
          port: port,
          useTls: true,
          timeout: const Duration(seconds: 5),
          expectedPeerFingerprint: rxIdentity.certFingerprint,
        );
        final ctrlReader = BufferedSocketReader(ctrl);
        addTearDown(() async {
          await ctrlReader.cancel();
          ctrl.destroy();
        });

        final sessionId = generateTransferSessionId();
        final proofMsg = DeviceIdentityService.buildAuthProofMessage(
          sessionId: sessionId,
          senderPeerId: txIdentity.peerId,
          senderFingerprint: txIdentity.certFingerprint,
          serverFingerprint: rxIdentity.certFingerprint,
        );
        ctrl.write(
          '${jsonEncode({
            'v': 2,
            'sessionId': sessionId,
            'streams': 4,
            'dataAuth': true,
            'freqMhz': 5180,
            'senderPeerId': txIdentity.peerId,
            'senderFp': txIdentity.certFingerprint,
            'senderCertPem': txIdentity.certificatePem,
            'senderProof': DeviceIdentityService.signAuthProof(
              privateKeyPem: txIdentity.privateKeyPem,
              message: proofMsg,
            ),
            'fileName': 'secret.bin',
            'fileSize': 16,
            'senderDeviceName': 'LanTx',
            'isFolder': false,
            'files': [
              {'path': 'secret.bin', 'size': 16},
            ],
          })}\n',
        );
        await ctrl.flush();

        final readyRes = await ctrlReader.readJsonHeader(
          maxHeaderBytes: 64 * 1024,
          timeout: const Duration(seconds: 5),
        );
        expect(readyRes, isNotNull);
        expect(readyRes!.header['s'], 'r');
        // BLOCKER regression check: shared Router LAN TLS must NEVER advertise
        // an unencrypted plaintext dataPort, even when a peer spoofs freqMhz!
        expect(readyRes.header.containsKey('dataPort'), isFalse);
        expect(readyRes.header['dataToken'], isA<String>());
        expect(trackedDirectFreq, isNull);
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }
    });

    test('Direct P2P fast data port requires TLS-exchanged dataToken and rejects rogue workers', () async {
      final rxIdentity = await DeviceIdentityService(
        directoryProvider: () async => Directory('${tempRoot.path}/rx_direct')..createSync(),
      ).loadOrCreate();

      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: recvDir.path,
          deviceName: 'DirectRx',
          port: 0,
          tlsContext: rxIdentity.createServerContext(),
          localIdentity: rxIdentity,
          directFrequencyProvider: () => 5200,
          isPrivateDirectLinkProvider: () => true,
          onListening: (p) {
            if (!listening.isCompleted) listening.complete(p);
          },
          onUpdate: (_) {},
          onRequestAuth: (_, _, _, _) async => true,
          onRequestAuthV2: (_) async => true,
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      try {
        final ctrl = await connectTransferSocket(
          host: '127.0.0.1',
          port: port,
          useTls: true,
          timeout: const Duration(seconds: 5),
          expectedPeerFingerprint: rxIdentity.certFingerprint,
        );
        final ctrlReader = BufferedSocketReader(ctrl);
        addTearDown(() async {
          await ctrlReader.cancel();
          ctrl.destroy();
        });

        final sessionId = generateTransferSessionId();
        ctrl.write(
          '${jsonEncode({
            'v': 2,
            'sessionId': sessionId,
            'streams': 2,
            'dataAuth': true,
            'fileName': 'fast.bin',
            'fileSize': 8,
            'senderDeviceName': 'DirectTx',
            'isFolder': false,
            'files': [
              {'path': 'fast.bin', 'size': 8},
            ],
          })}\n',
        );
        await ctrl.flush();

        final readyRes = await ctrlReader.readJsonHeader(
          maxHeaderBytes: 64 * 1024,
          timeout: const Duration(seconds: 5),
        );
        expect(readyRes, isNotNull);
        final dataPort = readyRes!.header['dataPort'] as int?;
        final dataToken = readyRes.header['dataToken'] as String?;
        expect(dataPort, isNotNull);
        expect(dataPort!, greaterThan(0));
        expect(dataToken, isNotNull);
        expect(dataToken!, isNotEmpty);

        // Rogue worker connecting with matching sessionId but WRONG dataToken
        // must be rejected with INVALID_SESSION.
        final rogue = await Socket.connect('127.0.0.1', dataPort);
        final rogueReader = BufferedSocketReader(rogue);
        addTearDown(() async {
          await rogueReader.cancel();
          rogue.destroy();
        });
        rogue.write(
          '${jsonEncode({
            'v': 2,
            'role': 'data',
            'sessionId': sessionId,
            'workerIndex': 0,
            'dataToken': 'wrong-token',
          })}\n',
        );
        await rogue.flush();
        final rogueReply = await rogueReader.readJsonHeader(
          maxHeaderBytes: 4096,
          timeout: const Duration(seconds: 3),
        );
        expect(rogueReply?.header['status'], 'REJECTED');
        expect(rogueReply?.header['reason'], 'INVALID_SESSION');
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }
    });

    test('isBusyProvider rejects incoming transfers with BUSY cleanly', () async {
      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: recvDir.path,
          deviceName: 'BusyRx',
          port: 0,
          isBusyProvider: () => true,
          onListening: (p) {
            if (!listening.isCompleted) listening.complete(p);
          },
          onUpdate: (_) {},
          onRequestAuth: (_, _, _, _) async => true,
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      try {
        final f = File('${sendDir.path}/busy_test.txt')..writeAsStringSync('hi');
        final sender = SenderController();
        Object? sendErr;
        try {
          await sender.sendData(
            paths: [f.path],
            targetIp: '127.0.0.1',
            targetDeviceName: 'BusyRx',
            senderDeviceName: 'Tx',
            port: port,
            onUpdate: (_) {},
          );
        } catch (e) {
          sendErr = e;
        }
        expect(sendErr.toString(), contains('busy with another transfer'));
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }
    });

    test('mixed file and same-named empty folder plus trailing-dot/control-char filenames transfer without collision or crash', () async {
      final notesFile = File('${sendDir.path}/notes')..writeAsStringSync('file-body');
      final otherParent = await Directory('${sendDir.path}/other').create();
      final emptyNotesDir = await Directory('${otherParent.path}/notes').create();

      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();
      final done = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: recvDir.path,
          deviceName: 'MixedRx',
          port: 0,
          onListening: (p) {
            if (!listening.isCompleted) listening.complete(p);
          },
          onUpdate: (m) {
            if (m.phase == TransferPhase.done && !done.isCompleted) {
              done.complete();
            }
          },
          onRequestAuth: (_, _, _, _) async => true,
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      try {
        final sender = SenderController();
        await sender.sendData(
          paths: [notesFile.path, emptyNotesDir.path],
          targetIp: '127.0.0.1',
          targetDeviceName: 'MixedRx',
          senderDeviceName: 'Tx',
          port: port,
          onUpdate: (_) {},
        );
        await done.future.timeout(const Duration(seconds: 5));

        expect(File('${recvDir.path}/notes').existsSync(), isTrue);
        expect(File('${recvDir.path}/notes').readAsStringSync(), 'file-body');
        expect(Directory('${recvDir.path}/notes (1)').existsSync(), isTrue);
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }

      // Verify Windows-unsafe trailing dots/spaces and ASCII control chars sanitize cleanly.
      expect(ReceiverController.safeRelativePath('Report.'), 'Report');
      expect(ReceiverController.safeRelativePath('CON '), 'file_CON');
      expect(ReceiverController.safeRelativePath('hello\tworld.txt'), 'hello_world.txt');
    });

    test('rapid cancel and immediate retry on SenderController does not tear down Transfer #2', () async {
      final f1 = File('${sendDir.path}/first.bin')..writeAsBytesSync(List<int>.filled(4096, 1));
      final f2 = File('${sendDir.path}/second.bin')..writeAsBytesSync(List<int>.filled(4096, 2));

      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();
      final authGate1 = Completer<bool>();
      var authCalls = 0;

      unawaited(
        receiver.startReceiver(
          saveDirectory: recvDir.path,
          deviceName: 'RetryRx',
          port: 0,
          onListening: (p) {
            if (!listening.isCompleted) listening.complete(p);
          },
          onUpdate: (_) {},
          onRequestAuth: (_, _, _, _) {
            authCalls++;
            if (authCalls == 1) return authGate1.future;
            return Future<bool>.value(true);
          },
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      try {
        final sender = SenderController();
        final send1 = sender
            .sendData(
              paths: [f1.path],
              targetIp: '127.0.0.1',
              targetDeviceName: 'RetryRx',
              senderDeviceName: 'Tx',
              port: port,
              onUpdate: (_) {},
            )
            .catchError((_) {});

        await Future<void>.delayed(const Duration(milliseconds: 80));
        sender.cancel();
        if (!authGate1.isCompleted) authGate1.complete(false);

        // Start Transfer #2 immediately while Transfer #1's async teardown is still settling.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await sender.sendData(
          paths: [f2.path],
          targetIp: '127.0.0.1',
          targetDeviceName: 'RetryRx',
          senderDeviceName: 'Tx',
          port: port,
          onUpdate: (_) {},
        );
        await send1;

        final saved = File('${recvDir.path}/second.bin');
        expect(saved.existsSync(), isTrue);
        expect(saved.lengthSync(), 4096);
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }
    });

    test('receiver waits for final ACK in background without blocking TransferPhase.done when sender reads DONE late', () async {
      final rxIdentity = await DeviceIdentityService(
        directoryProvider: () async =>
            Directory('${tempRoot.path}/rx_late_ack')..createSync(),
      ).loadOrCreate();

      final receiver = ReceiverController();
      final listening = Completer<int>();
      final stopped = Completer<void>();
      final rxDoneUi = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: recvDir.path,
          deviceName: 'LateAckRx',
          port: 0,
          tlsContext: rxIdentity.createServerContext(),
          localIdentity: rxIdentity,
          directFrequencyProvider: () => 5200,
          isPrivateDirectLinkProvider: () => true,
          onListening: (p) {
            if (!listening.isCompleted) listening.complete(p);
          },
          onUpdate: (model) {
            if (model.phase == TransferPhase.done && !rxDoneUi.isCompleted) {
              rxDoneUi.complete();
            }
          },
          onRequestAuth: (_, _, _, _) async => true,
          onRequestAuthV2: (_) async => true,
          onDone: () {
            if (!stopped.isCompleted) stopped.complete();
          },
        ),
      );

      final port = await listening.future.timeout(const Duration(seconds: 5));
      try {
        final ctrl = await connectTransferSocket(
          host: '127.0.0.1',
          port: port,
          useTls: true,
          timeout: const Duration(seconds: 5),
          expectedPeerFingerprint: rxIdentity.certFingerprint,
        );
        final ctrlReader = BufferedSocketReader(ctrl);
        addTearDown(() async {
          await ctrlReader.cancel();
          ctrl.destroy();
        });

        final sessionId = generateTransferSessionId();
        final payload = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
        ctrl.write(
          '${jsonEncode({
            'v': 2,
            'sessionId': sessionId,
            'streams': 2,
            'dataAuth': true,
            'fileName': 'late_ack.bin',
            'fileSize': payload.length,
            'senderDeviceName': 'DirectTx',
            'isFolder': false,
            'files': [
              {'path': 'late_ack.bin', 'size': payload.length},
            ],
          })}\n',
        );
        await ctrl.flush();

        final readyRes = await ctrlReader.readJsonHeader(
          maxHeaderBytes: 64 * 1024,
          timeout: const Duration(seconds: 5),
        );
        final dataPort = readyRes!.header['dataPort'] as int;
        final dataToken = readyRes.header['dataToken'] as String;

        for (int idx = 0; idx < 2; idx++) {
          final worker = await Socket.connect('127.0.0.1', dataPort);
          worker.write(
            '${jsonEncode({
              'v': 2,
              'role': 'data',
              'sessionId': sessionId,
              'workerIndex': idx,
              'dataToken': dataToken,
            })}\n',
          );
          if (idx == 0) {
            final frame = Uint8List(daphqFrameHeaderSize + payload.length);
            writeV2FrameHeaderTo(
              frame,
              fileIndex: 0,
              fileOffset: 0,
              payloadLength: payload.length,
            );
            frame.setRange(daphqFrameHeaderSize, frame.length, payload);
            worker.add(frame);
          }
          final eofFrame = Uint8List(daphqFrameHeaderSize);
          writeV2FrameHeaderTo(
            eofFrame,
            fileIndex: daphqEofFileIndex,
            fileOffset: 0,
            payloadLength: 0,
          );
          worker.add(eofFrame);
          await worker.flush();
          await worker.close();
          worker.destroy();
        }

        // Receiver UI marks TransferPhase.done promptly without blocking on sender close.
        await rxDoneUi.future.timeout(const Duration(seconds: 2));

        // Simulate slow Wi-Fi Direct ACK / late close (> old 200ms cutoff):
        // while sender still holds controlSocket open, waitForPendingFinalAck()
        // must stay pending so Direct Wi-Fi AP stays alive until sender finishes.
        await Future<void>.delayed(const Duration(milliseconds: 350));
        expect(receiver.hasPendingFinalAck, isTrue);

        // Sender finally reads "s":"d" cleanly and closes controlSocket.
        final doneHeader = await ctrlReader.readJsonHeader(
          maxHeaderBytes: 64 * 1024,
          timeout: const Duration(seconds: 3),
        );
        expect(doneHeader, isNotNull);
        expect(doneHeader!.header['s'], 'd');
        await ctrlReader.cancel();
        await ctrl.close();
        ctrl.destroy();

        await receiver.waitForPendingFinalAck().timeout(
          const Duration(seconds: 2),
        );
        expect(receiver.hasPendingFinalAck, isFalse);

        final saved = File(p.join(recvDir.path, 'late_ack.bin'));
        expect(saved.existsSync(), isTrue);
        expect(await saved.readAsBytes(), equals(payload));
      } finally {
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
      }
    });

    test(
      'mid-transfer cancelActiveTransfer on 1000-file v2 batch never emits finalizing, cleans touched partials fast, and is double-cancel safe',
      () async {
        final recvDir = Directory.systemTemp.createTempSync('daphq_cancel_1000_v2_');
        addTearDown(() {
          if (recvDir.existsSync()) recvDir.deleteSync(recursive: true);
        });
        final receiver = ReceiverController();
        final listening = Completer<int>();
        final stopped = Completer<void>();
        final receivingStarted = Completer<void>();
        final cancelledDone = Completer<void>();
        final observedPhases = <TransferPhase>[];
        final observedStatuses = <String>[];

        unawaited(
          receiver.startReceiver(
            saveDirectory: recvDir.path,
            deviceName: 'PhoneRx',
            port: 0,
            onListening: (boundPort) {
              if (!listening.isCompleted) listening.complete(boundPort);
            },
            freeBytesProvider: () async => 10 * 1024 * 1024 * 1024,
            onUpdate: (model) {
              observedPhases.add(model.phase);
              observedStatuses.add(model.status);
              if (model.phase == TransferPhase.receiving &&
                  !receivingStarted.isCompleted) {
                receivingStarted.complete();
              }
              if (model.phase == TransferPhase.cancelled &&
                  !cancelledDone.isCompleted) {
                cancelledDone.complete();
              }
            },
            onRequestAuth: (_, _, _, _) async => true,
            onDone: () {
              if (!stopped.isCompleted) stopped.complete();
            },
          ),
        );

        final port = await listening.future.timeout(const Duration(seconds: 5));
        final workers = <Socket>[];
        Socket? ctrl;
        BufferedSocketReader? ctrlReader;
        try {
          ctrl = await Socket.connect('127.0.0.1', port);
          ctrlReader = BufferedSocketReader(ctrl);
          const sessionId = 'cancel-1000-v2-session';
          const fileCount = 1000;
          const fileSize = 64 * 1024;
          final files = List<Map<String, dynamic>>.generate(
            fileCount,
            (i) => <String, dynamic>{
              'path': 'First-term/file_${i.toString().padLeft(4, '0')}.bin',
              'size': fileSize,
            },
          );
          ctrl.write(
            '${jsonEncode({
              'v': 2,
              'sessionId': sessionId,
              'streams': 2,
              'senderName': 'WinTx',
              'originalName': 'First-term',
              'totalSize': fileCount * fileSize,
              'files': files,
            })}\n',
          );
          await ctrl.flush();

          final readyRes = await ctrlReader.readJsonHeader(
            maxHeaderBytes: 64 * 1024,
            timeout: const Duration(seconds: 5),
          );
          expect(readyRes, isNotNull);
          final dataPort = (readyRes!.header['dataPort'] as num?)?.toInt() ?? port;
          final dataToken = readyRes.header['dataToken'] as String?;

          final halfPayload = Uint8List.fromList(
            List<int>.generate(32 * 1024, (i) => i & 0xFF),
          );
          for (int idx = 0; idx < 2; idx++) {
            final worker = await Socket.connect('127.0.0.1', dataPort);
            workers.add(worker);
            worker.write(
              '${jsonEncode({
                'v': 2,
                'role': 'data',
                'sessionId': sessionId,
                'workerIndex': idx,
                'dataToken': ?dataToken,
              })}\n',
            );
            final frame = Uint8List(daphqFrameHeaderSize + halfPayload.length);
            writeV2FrameHeaderTo(
              frame,
              fileIndex: idx,
              fileOffset: 0,
              payloadLength: halfPayload.length,
            );
            frame.setRange(daphqFrameHeaderSize, frame.length, halfPayload);
            worker.add(frame);
            await worker.flush();
          }

          // Wait until both workers have written partial chunks into receiver.
          await receivingStarted.future.timeout(const Duration(seconds: 5));
          await Future<void>.delayed(const Duration(milliseconds: 50));

          final sw = Stopwatch()..start();
          receiver.cancelActiveTransfer();
          // Simulate rapid second tap on Cancel Receiving button.
          await Future<void>.delayed(const Duration(milliseconds: 5));
          receiver.cancelActiveTransfer();

          await cancelledDone.future.timeout(const Duration(seconds: 3));
          sw.stop();

          // Must never jump to "Finishing up..." (TransferPhase.finalizing) or done.
          expect(observedPhases, isNot(contains(TransferPhase.finalizing)));
          expect(observedPhases, isNot(contains(TransferPhase.done)));
          expect(
            observedStatuses.where((s) => s.contains('Finishing up')),
            isEmpty,
          );
          expect(observedPhases.last, TransferPhase.cancelled);
          expect(sw.elapsedMilliseconds, lessThan(1500));

          // Wait briefly for cleanup and confirm zero leftover partial or final files.
          await Future<void>.delayed(const Duration(milliseconds: 100));
          final remainingFiles = recvDir
              .listSync(recursive: true)
              .whereType<File>()
              .toList();
          expect(remainingFiles, isEmpty);
        } finally {
          for (final w in workers) {
            try {
              w.destroy();
            } catch (_) {}
          }
          try {
            await ctrlReader?.cancel();
          } catch (_) {}
          try {
            ctrl?.destroy();
          } catch (_) {}
          receiver.stop();
          await stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test(
      'SenderController aborts cleanly via flushTimeout when v2 peer stalls without closing sockets',
      () async {
        final srcDir = Directory.systemTemp.createTempSync('daphq_stall_tx_');
        addTearDown(() {
          if (srcDir.existsSync()) srcDir.deleteSync(recursive: true);
        });
        // 24 MB exceeds loopback TCP buffers + 8 MB socketFlushThresholdBytes.
        final srcFile = File(p.join(srcDir.path, 'stalled.bin'));
        final chunk = Uint8List(1024 * 1024);
        final raf = srcFile.openSync(mode: FileMode.write);
        for (int i = 0; i < 24; i++) {
          raf.writeFromSync(chunk);
        }
        raf.closeSync();

        final ctrlServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final dataServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final openSockets = <Socket>[];
        final pausedSubs = <StreamSubscription<Uint8List>>[];
        addTearDown(() async {
          for (final sub in pausedSubs) {
            try {
              await sub.cancel();
            } catch (_) {}
          }
          for (final s in openSockets) {
            try {
              s.destroy();
            } catch (_) {}
          }
          await ctrlServer.close();
          await dataServer.close();
        });

        dataServer.listen((sock) {
          openSockets.add(sock);
          // Pause immediately so TCP receive window fills to zero without FIN/RST.
          final sub = sock.listen((_) {});
          sub.pause();
          pausedSubs.add(sub);
        });

        ctrlServer.listen((ctrl) async {
          openSockets.add(ctrl);
          final reader = BufferedSocketReader(ctrl);
          final header = await reader.readJsonHeader(
            maxHeaderBytes: 64 * 1024,
            timeout: const Duration(seconds: 5),
          );
          if (header == null) return;
          ctrl.write(
            '${jsonEncode({
              's': 'r',
              'v': 2,
              'streams': 2,
              'dataPort': dataServer.port,
            })}\n',
          );
          await ctrl.flush();
          // Intentionally keep control socket open and silent (simulates frozen peer).
        });

        final sender = SenderController();
        final updates = <TransferModel>[];
        final sw = Stopwatch()..start();
        await expectLater(
          sender
              .sendData(
                paths: [srcFile.path],
                targetIp: '127.0.0.1',
                port: ctrlServer.port,
                targetDeviceName: 'FrozenPhone',
                senderDeviceName: 'WinPC',
                useTls: false,
                parallelStreams: 2,
                flushTimeout: const Duration(milliseconds: 350),
                onUpdate: updates.add,
              )
              .timeout(const Duration(seconds: 5)),
          throwsA(
            isA<TransferSendException>()
                .having((e) => e.phase, 'phase', TransferPhase.failed)
                .having(
                  (e) => e.message.toLowerCase(),
                  'message',
                  contains('connection lost'),
                ),
          ),
        );
        sw.stop();
        expect(sw.elapsedMilliseconds, lessThan(4000));
        expect(updates.last.phase, TransferPhase.failed);
      },
    );

    test(
      'SenderController.cancel wakes up a blocked v2 socket flush immediately',
      () async {
        final srcDir = Directory.systemTemp.createTempSync('daphq_cancel_tx_');
        addTearDown(() {
          if (srcDir.existsSync()) srcDir.deleteSync(recursive: true);
        });
        final srcFile = File(p.join(srcDir.path, 'cancel_stalled.bin'));
        final chunk = Uint8List(1024 * 1024);
        final raf = srcFile.openSync(mode: FileMode.write);
        for (int i = 0; i < 24; i++) {
          raf.writeFromSync(chunk);
        }
        raf.closeSync();

        final ctrlServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final dataServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final openSockets = <Socket>[];
        final pausedSubs = <StreamSubscription<Uint8List>>[];
        final workersConnected = Completer<void>();
        int connectedCount = 0;
        addTearDown(() async {
          for (final sub in pausedSubs) {
            try {
              await sub.cancel();
            } catch (_) {}
          }
          for (final s in openSockets) {
            try {
              s.destroy();
            } catch (_) {}
          }
          await ctrlServer.close();
          await dataServer.close();
        });

        dataServer.listen((sock) {
          openSockets.add(sock);
          final sub = sock.listen((_) {});
          sub.pause();
          pausedSubs.add(sub);
          connectedCount++;
          if (connectedCount >= 2 && !workersConnected.isCompleted) {
            workersConnected.complete();
          }
        });

        ctrlServer.listen((ctrl) async {
          openSockets.add(ctrl);
          final reader = BufferedSocketReader(ctrl);
          final header = await reader.readJsonHeader(
            maxHeaderBytes: 64 * 1024,
            timeout: const Duration(seconds: 5),
          );
          if (header == null) return;
          ctrl.write(
            '${jsonEncode({
              's': 'r',
              'v': 2,
              'streams': 2,
              'dataPort': dataServer.port,
            })}\n',
          );
          await ctrl.flush();
        });

        final sender = SenderController();
        final sendFuture = sender.sendData(
          paths: [srcFile.path],
          targetIp: '127.0.0.1',
          port: ctrlServer.port,
          targetDeviceName: 'FrozenPhone',
          senderDeviceName: 'WinPC',
          useTls: false,
          parallelStreams: 2,
          flushTimeout: const Duration(seconds: 30),
          onUpdate: (_) {},
        );

        await workersConnected.future.timeout(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 120));

        final sw = Stopwatch()..start();
        sender.cancel();
        await expectLater(
          sendFuture.timeout(const Duration(seconds: 3)),
          throwsA(
            isA<TransferSendException>().having(
              (e) => e.phase,
              'phase',
              TransferPhase.cancelled,
            ),
          ),
        );
        sw.stop();
        expect(sw.elapsedMilliseconds, lessThan(2000));
      },
    );

    test(
      'E2E 4-stream Direct-link folder stress: 250 mixed files + empty dirs + 0-byte files + consecutive transfer',
      () async {
        final root = Directory.systemTemp.createTempSync('daphq_e2e_stress_');
        addTearDown(() {
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
        final txIdDir = Directory(p.join(root.path, 'tx_id'))..createSync();
        final rxIdDir = Directory(p.join(root.path, 'rx_id'))..createSync();
        final srcFolder = Directory(p.join(root.path, 'src', 'First-term'))
          ..createSync(recursive: true);
        final recvDir = Directory(p.join(root.path, 'recv'))..createSync();

        final txId = await DeviceIdentityService(
          directoryProvider: () async => txIdDir,
        ).loadOrCreate();
        final rxId = await DeviceIdentityService(
          directoryProvider: () async => rxIdDir,
        ).loadOrCreate();

        // Populate a realistic mixed dev/study folder (250 files + nested empty dirs + 0-byte files).
        final expectedFiles = <String, List<int>>{};
        // 3 larger binary files (4 MB each = 12 MB total) to saturate 4 streams.
        for (int b = 0; b < 3; b++) {
          final rel = 'First-term/lectures/ATmega48A_part_$b.pdf';
          final data = Uint8List.fromList(
            List<int>.generate(4 * 1024 * 1024, (i) => (i + b * 31) & 0xFF),
          );
          final f = File(p.join(root.path, 'src', rel))
            ..parent.createSync(recursive: true)
            ..writeAsBytesSync(data);
          expect(f.existsSync(), isTrue);
          expectedFiles[rel] = data;
        }
        // 240 small files (index.mjs.map, source files, etc.)
        for (int i = 0; i < 240; i++) {
          final rel = 'First-term/bundle/sub_${i % 10}/chunk_$i.mjs.map';
          final data = Uint8List.fromList(
            List<int>.generate(4096 + (i * 17) % 8192, (k) => (k + i) & 0xFF),
          );
          File(p.join(root.path, 'src', rel))
            ..parent.createSync(recursive: true)
            ..writeAsBytesSync(data);
          expectedFiles[rel] = data;
        }
        // 7 zero-byte files
        for (int z = 0; z < 7; z++) {
          final rel = 'First-term/markers/empty_$z.keep';
          File(p.join(root.path, 'src', rel))
            ..parent.createSync(recursive: true)
            ..writeAsBytesSync(const <int>[]);
          expectedFiles[rel] = const <int>[];
        }
        // 2 nested empty directories
        Directory(p.join(srcFolder.path, 'empty_notes', 'week1'))
            .createSync(recursive: true);
        Directory(p.join(srcFolder.path, 'empty_lab'))
            .createSync(recursive: true);

        final receiver = ReceiverController();
        final listening = Completer<int>();
        final stopped = Completer<void>();
        var rxDoneCount = 0;
        Completer<void> rxDoneSignal = Completer<void>();
        final rxPhases = <TransferPhase>[];

        unawaited(
          receiver.startReceiver(
            saveDirectory: recvDir.path,
            deviceName: 'PhoneRx',
            port: 0,
            tlsContext: rxId.createServerContext(),
            localIdentity: rxId,
            directFrequencyProvider: () => 5180,
            isPrivateDirectLinkProvider: () => true,
            freeBytesProvider: () async => 20 * 1024 * 1024 * 1024,
            onListening: (boundPort) {
              if (!listening.isCompleted) listening.complete(boundPort);
            },
            onUpdate: (model) {
              rxPhases.add(model.phase);
              if (model.phase == TransferPhase.done) {
                rxDoneCount++;
                if (!rxDoneSignal.isCompleted) rxDoneSignal.complete();
              }
            },
            onRequestAuthV2: (req) async => req.isIdentityVerified,
            onDone: () {
              if (!stopped.isCompleted) stopped.complete();
            },
          ),
        );

        final port = await listening.future.timeout(const Duration(seconds: 5));
        try {
          int? reportedFreq;
          final txPhases = <TransferPhase>[];
          final sender = SenderController();
          await sender.sendData(
            paths: [srcFolder.path],
            targetIp: '127.0.0.1',
            port: port,
            targetDeviceName: 'PhoneRx',
            senderDeviceName: 'WinTx',
            useTls: true,
            expectedPeerFingerprint: rxId.certFingerprint,
            localIdentity: txId,
            parallelStreams: 4,
            isPrivateDirectLinkProvider: () => true,
            onPeerReportedFrequency: (f) => reportedFreq = f,
            onUpdate: (m) => txPhases.add(m.phase),
          );
          await rxDoneSignal.future.timeout(const Duration(seconds: 10));
          await receiver.waitForPendingFinalAck().timeout(
            const Duration(seconds: 5),
          );

          expect(reportedFreq, 5180);
          expect(txPhases.last, TransferPhase.done);
          expect(rxDoneCount, 1);
          expect(rxPhases, isNot(contains(TransferPhase.failed)));

          // Verify every single file byte-for-byte & both empty directories & zero partials.
          for (final entry in expectedFiles.entries) {
            final receivedFile = File(p.join(recvDir.path, entry.key));
            expect(
              receivedFile.existsSync(),
              isTrue,
              reason: 'Missing received file ${entry.key}',
            );
            expect(receivedFile.readAsBytesSync(), equals(entry.value));
          }
          expect(
            Directory(p.join(recvDir.path, 'First-term', 'empty_notes', 'week1'))
                .existsSync(),
            isTrue,
          );
          expect(
            Directory(p.join(recvDir.path, 'First-term', 'empty_lab'))
                .existsSync(),
            isTrue,
          );
          final leftoverPartials = recvDir
              .listSync(recursive: true)
              .where((e) => e.path.endsWith('.daphq-partial'))
              .toList();
          expect(leftoverPartials, isEmpty);

          // 2nd consecutive transfer on the same running receiver must succeed cleanly.
          rxDoneSignal = Completer<void>();
          final secondFile = File(p.join(root.path, 'src', 'followup.apk'))
            ..writeAsBytesSync(
              Uint8List.fromList(List<int>.generate(256 * 1024, (i) => i & 0xFF)),
            );
          await sender.sendData(
            paths: [secondFile.path],
            targetIp: '127.0.0.1',
            port: port,
            targetDeviceName: 'PhoneRx',
            senderDeviceName: 'WinTx',
            useTls: true,
            expectedPeerFingerprint: rxId.certFingerprint,
            localIdentity: txId,
            parallelStreams: 4,
            isPrivateDirectLinkProvider: () => true,
            onUpdate: (_) {},
          );
          await rxDoneSignal.future.timeout(const Duration(seconds: 5));
          expect(rxDoneCount, 2);
          expect(
            File(p.join(recvDir.path, 'followup.apk')).readAsBytesSync(),
            equals(secondFile.readAsBytesSync()),
          );
        } finally {
          receiver.stop();
          await stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test(
      'E2E live 4-stream mid-transfer double-cancel stops both sides cleanly with zero finalizing flash and allows immediate retry',
      () async {
        final root = Directory.systemTemp.createTempSync('daphq_e2e_cancel_');
        addTearDown(() {
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
        final txIdDir = Directory(p.join(root.path, 'tx_id'))..createSync();
        final rxIdDir = Directory(p.join(root.path, 'rx_id'))..createSync();
        final srcFolder = Directory(p.join(root.path, 'src', 'BigFolder'))
          ..createSync(recursive: true);
        final recvDir = Directory(p.join(root.path, 'recv'))..createSync();

        final txId = await DeviceIdentityService(
          directoryProvider: () async => txIdDir,
        ).loadOrCreate();
        final rxId = await DeviceIdentityService(
          directoryProvider: () async => rxIdDir,
        ).loadOrCreate();

        // 200 files (~60 MB) so all 4 workers are actively mid-flight when cancel fires.
        final block = Uint8List.fromList(
          List<int>.generate(300 * 1024, (i) => (i * 7) & 0xFF),
        );
        for (int i = 0; i < 200; i++) {
          File(p.join(srcFolder.path, 'item_${i.toString().padLeft(3, '0')}.bin'))
              .writeAsBytesSync(block);
        }

        final receiver = ReceiverController();
        final listening = Completer<int>();
        final stopped = Completer<void>();
        final firstTransferPhases = <TransferPhase>[];
        final cancelDone = Completer<void>();
        final retryDone = Completer<void>();
        bool triggeredCancel = false;
        bool inRetryPhase = false;

        unawaited(
          receiver.startReceiver(
            saveDirectory: recvDir.path,
            deviceName: 'PhoneRx',
            port: 0,
            tlsContext: rxId.createServerContext(),
            localIdentity: rxId,
            directFrequencyProvider: () => 5200,
            isPrivateDirectLinkProvider: () => true,
            freeBytesProvider: () async => 20 * 1024 * 1024 * 1024,
            onListening: (boundPort) {
              if (!listening.isCompleted) listening.complete(boundPort);
            },
            onUpdate: (model) {
              if (!inRetryPhase) {
                firstTransferPhases.add(model.phase);
                if (!triggeredCancel &&
                    model.phase == TransferPhase.receiving) {
                  triggeredCancel = true;
                  unawaited(
                    Future<void>.delayed(const Duration(milliseconds: 40), () {
                      receiver.cancelActiveTransfer();
                      // Double tap Cancel immediately.
                      receiver.cancelActiveTransfer();
                    }),
                  );
                }
                if (model.phase == TransferPhase.cancelled &&
                    !cancelDone.isCompleted) {
                  cancelDone.complete();
                }
              } else if (model.phase == TransferPhase.done &&
                  !retryDone.isCompleted) {
                retryDone.complete();
              }
            },
            onRequestAuthV2: (req) async => req.isIdentityVerified,
            onDone: () {
              if (!stopped.isCompleted) stopped.complete();
            },
          ),
        );

        final port = await listening.future.timeout(const Duration(seconds: 5));
        try {
          final sender = SenderController();
          final sw = Stopwatch()..start();
          await expectLater(
            sender
                .sendData(
                  paths: [srcFolder.path],
                  targetIp: '127.0.0.1',
                  port: port,
                  targetDeviceName: 'PhoneRx',
                  senderDeviceName: 'WinTx',
                  useTls: true,
                  expectedPeerFingerprint: rxId.certFingerprint,
                  localIdentity: txId,
                  parallelStreams: 4,
                  isPrivateDirectLinkProvider: () => true,
                  onUpdate: (_) {},
                )
                .timeout(const Duration(seconds: 8)),
            throwsA(
              isA<TransferSendException>().having(
                (e) => e.phase,
                'phase',
                TransferPhase.cancelled,
              ),
            ),
          );
          await cancelDone.future.timeout(const Duration(seconds: 3));
          sw.stop();

          expect(triggeredCancel, isTrue);
          expect(sw.elapsedMilliseconds, lessThan(6000));
          expect(firstTransferPhases, isNot(contains(TransferPhase.finalizing)));
          expect(firstTransferPhases, isNot(contains(TransferPhase.done)));
          expect(firstTransferPhases.last, TransferPhase.cancelled);

          await Future<void>.delayed(const Duration(milliseconds: 100));
          final partials = recvDir
              .listSync(recursive: true)
              .where((e) => e.path.endsWith('.daphq-partial'))
              .toList();
          expect(partials, isEmpty);

          // Immediate retry after cancel must succeed completely on the same receiver.
          inRetryPhase = true;
          final retryFile = File(p.join(root.path, 'src', 'after_cancel.bin'))
            ..writeAsBytesSync(
              Uint8List.fromList(List<int>.generate(128 * 1024, (i) => i & 0xFF)),
            );
          await sender.sendData(
            paths: [retryFile.path],
            targetIp: '127.0.0.1',
            port: port,
            targetDeviceName: 'PhoneRx',
            senderDeviceName: 'WinTx',
            useTls: true,
            expectedPeerFingerprint: rxId.certFingerprint,
            localIdentity: txId,
            parallelStreams: 4,
            isPrivateDirectLinkProvider: () => true,
            onUpdate: (_) {},
          );
          await retryDone.future.timeout(const Duration(seconds: 5));
          expect(
            File(p.join(recvDir.path, 'after_cancel.bin')).readAsBytesSync(),
            equals(retryFile.readAsBytesSync()),
          );
        } finally {
          receiver.stop();
          await stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test(
      'E2E Reverse-Connect 4-stream (Android Sender -> Windows 5GHz Host Receiver) verifies ECDSA proof, fast data port, and frequency propagation',
      () async {
        final root = Directory.systemTemp.createTempSync('daphq_e2e_rev5g_');
        addTearDown(() {
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
        final androidIdDir = Directory(p.join(root.path, 'and_id'))..createSync();
        final winIdDir = Directory(p.join(root.path, 'win_id'))..createSync();
        final srcDir = Directory(p.join(root.path, 'src', 'Photos'))
          ..createSync(recursive: true);
        final recvDir = Directory(p.join(root.path, 'recv'))..createSync();

        final androidId = await DeviceIdentityService(
          directoryProvider: () async => androidIdDir,
        ).loadOrCreate();
        final winId = await DeviceIdentityService(
          directoryProvider: () async => winIdDir,
        ).loadOrCreate();

        final payloadA = Uint8List.fromList(
          List<int>.generate(3 * 1024 * 1024, (i) => (i * 11) & 0xFF),
        );
        final payloadB = Uint8List.fromList(
          List<int>.generate(2 * 1024 * 1024, (i) => (i * 19) & 0xFF),
        );
        File(p.join(srcDir.path, 'IMG_001.jpg')).writeAsBytesSync(payloadA);
        File(p.join(srcDir.path, 'IMG_002.jpg')).writeAsBytesSync(payloadB);

        const revToken = 'rev-5g-secret-token-123456';
        final listening = Completer<int>();
        int? androidObservedFreq;
        int? winObservedFreq;

        final sender = SenderController();
        final sendFuture = sender.sendData(
          paths: [srcDir.path],
          targetIp: '127.0.0.1',
          port: 0,
          targetDeviceName: 'Omar-PC',
          senderDeviceName: 'OnePlus',
          useTls: true,
          localIdentity: androidId,
          expectedPeerFingerprint: winId.certFingerprint,
          parallelStreams: 4,
          listenForReverseReceiver: true,
          reverseAuthToken: revToken,
          directFrequencyProvider: () => 5220,
          isPrivateDirectLinkProvider: () => true,
          onPeerReportedFrequency: (f) => androidObservedFreq = f,
          onReverseListening: (boundPort) {
            if (!listening.isCompleted) listening.complete(boundPort);
          },
          onUpdate: (_) {},
        );

        final reversePort =
            await listening.future.timeout(const Duration(seconds: 5));
        final receiver = ReceiverController();
        await receiver.acceptReverseTransfer(
          senderIp: '127.0.0.1',
          port: reversePort,
          saveDirectory: recvDir.path,
          deviceName: 'Omar-PC',
          useTls: true,
          expectedSenderFingerprint: androidId.certFingerprint,
          reverseAuthToken: revToken,
          localIdentity: winId,
          directFrequencyMhz: 5220,
          isPrivateDirectLink: true,
          onPeerReportedFrequency: (f) => winObservedFreq = f,
          freeBytesProvider: () async => 20 * 1024 * 1024 * 1024,
          onUpdate: (_) {},
          onRequestAuthV2: (req) async => req.isIdentityVerified,
        );

        await sendFuture.timeout(const Duration(seconds: 15));
        await receiver.waitForPendingFinalAck().timeout(
          const Duration(seconds: 5),
        );

        expect(androidObservedFreq ?? winObservedFreq, 5220);
        expect(
          File(p.join(recvDir.path, 'Photos', 'IMG_001.jpg')).readAsBytesSync(),
          equals(payloadA),
        );
        expect(
          File(p.join(recvDir.path, 'Photos', 'IMG_002.jpg')).readAsBytesSync(),
          equals(payloadB),
        );
      },
    );

    test(
      'E2E sendDirectControl serializes senderCanHost5g over real TLS and ReceiverController parses it into DirectControlRequest',
      () async {
        final root = Directory.systemTemp.createTempSync('daphq_e2e_5g_ctrl_');
        addTearDown(() {
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
        final txId = await DeviceIdentityService(
          directoryProvider: () async => Directory(p.join(root.path, 'tx')),
        ).loadOrCreate();
        final rxId = await DeviceIdentityService(
          directoryProvider: () async => Directory(p.join(root.path, 'rx')),
        ).loadOrCreate();
        final recvDir = Directory(p.join(root.path, 'recv'))..createSync();

        final receiver = ReceiverController();
        final listening = Completer<int>();
        final stopped = Completer<void>();
        DirectControlRequest? observedReq;

        unawaited(
          receiver.startReceiver(
            saveDirectory: recvDir.path,
            deviceName: 'PhoneRx',
            port: 0,
            tlsContext: rxId.createServerContext(),
            localIdentity: rxId,
            onListening: (boundPort) {
              if (!listening.isCompleted) listening.complete(boundPort);
            },
            onUpdate: (_) {},
            onDirectControlRequest: (req) async {
              observedReq = req;
              return <String, dynamic>{'ok': true, 'echoed5g': req.senderCanHost5g};
            },
            onDone: () {
              if (!stopped.isCompleted) stopped.complete();
            },
          ),
        );

        final port = await listening.future.timeout(const Duration(seconds: 5));
        try {
          final resp = await sendDirectControl(
            host: '127.0.0.1',
            port: port,
            localIdentity: txId,
            localDeviceName: 'Omar-PC',
            localPort: 62004,
            action: 'startHostAndWait',
            expectedPeerFingerprint: rxId.certFingerprint,
            senderCanHost5g: true,
          );
          expect(resp['ok'], isTrue);
          expect(resp['echoed5g'], isTrue);
          expect(observedReq, isNotNull);
          expect(observedReq!.isIdentityVerified, isTrue);
          expect(observedReq!.senderCanHost5g, isTrue);
        } finally {
          receiver.stop();
          await stopped.future.timeout(const Duration(seconds: 5));
        }
      },
    );

    test(
      'E2E resolveDirectFrequency propagates delayed 5GHz frequency and failReverseSetup ignores stale expectedTransferSeq',
      () async {
        final root = Directory.systemTemp.createTempSync('daphq_e2e_freq_seq_');
        addTearDown(() {
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
        final txId = await DeviceIdentityService(
          directoryProvider: () async => Directory(p.join(root.path, 'tx')),
        ).loadOrCreate();
        final rxId = await DeviceIdentityService(
          directoryProvider: () async => Directory(p.join(root.path, 'rx')),
        ).loadOrCreate();
        final recvDir = Directory(p.join(root.path, 'recv'))..createSync();
        final srcFile = File(p.join(root.path, 'freq_test.bin'))
          ..writeAsBytesSync(
            Uint8List.fromList(List<int>.generate(64 * 1024, (i) => i & 0xFF)),
          );

        final sender = SenderController();
        final listening = Completer<int>();
        int? receiverReportedFreq;
        int? senderReportedFreq;

        final sendFuture = sender.sendData(
          paths: [srcFile.path],
          targetIp: '127.0.0.1',
          port: 0,
          targetDeviceName: 'WinHost',
          senderDeviceName: 'AndroidTx',
          useTls: true,
          localIdentity: txId,
          expectedPeerFingerprint: rxId.certFingerprint,
          listenForReverseReceiver: true,
          directFrequencyProvider: () => null,
          resolveDirectFrequency: () async {
            await Future<void>.delayed(const Duration(milliseconds: 40));
            return 5180;
          },
          onPeerReportedFrequency: (f) => senderReportedFreq = f,
          onReverseListening: (boundPort) {
            if (!listening.isCompleted) listening.complete(boundPort);
          },
          onUpdate: (_) {},
        );

        final reversePort =
            await listening.future.timeout(const Duration(seconds: 5));
        // Stale sequence from an earlier cancelled transfer must NOT abort active reverse setup!
        final activeSeq = sender.activeTransferSeq;
        sender.failReverseSetup(
          'Stale earlier transfer aborted',
          null,
          activeSeq - 1,
        );

        final receiver = ReceiverController();
        await receiver.acceptReverseTransfer(
          senderIp: '127.0.0.1',
          port: reversePort,
          saveDirectory: recvDir.path,
          deviceName: 'WinHost',
          useTls: true,
          expectedSenderFingerprint: txId.certFingerprint,
          localIdentity: rxId,
          directFrequencyMhz: 5180,
          onPeerReportedFrequency: (f) => receiverReportedFreq = f,
          freeBytesProvider: () async => 1024 * 1024 * 1024,
          onUpdate: (_) {},
          onRequestAuthV2: (req) async => req.isIdentityVerified,
        );

        await sendFuture.timeout(const Duration(seconds: 10));
        await receiver.waitForPendingFinalAck().timeout(
          const Duration(seconds: 5),
        );

        expect(receiverReportedFreq, 5180);
        expect(senderReportedFreq, 5180);
        expect(
          File(p.join(recvDir.path, 'freq_test.bin')).readAsBytesSync(),
          equals(srcFile.readAsBytesSync()),
        );
      },
    );

    test(
      'E2E R2 Refutation: Router LAN TLS receive never binds plaintext dataPort, skips resolveDirectFrequency, and reports activeTransferIsPrivateDirect=false',
      () async {
        final root = Directory.systemTemp.createTempSync('daphq_e2e_lan_sec_');
        addTearDown(() {
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
        final txId = await DeviceIdentityService(
          directoryProvider: () async => Directory(p.join(root.path, 'tx')),
        ).loadOrCreate();
        final rxId = await DeviceIdentityService(
          directoryProvider: () async => Directory(p.join(root.path, 'rx')),
        ).loadOrCreate();
        final recvDir = Directory(p.join(root.path, 'recv'))..createSync();
        final srcFile = File(p.join(root.path, 'lan_strict_tls.bin'))
          ..writeAsBytesSync(
            Uint8List.fromList(List<int>.generate(2 * 1024 * 1024, (i) => i & 0xFF)),
          );

        final receiver = ReceiverController();
        final listening = Completer<int>();
        final stopped = Completer<void>();
        final done = Completer<void>();
        bool resolveDirectFreqCalled = false;
        int? senderObservedFreq;
        bool? observedPrivateDirectDuringReceive;

        unawaited(
          receiver.startReceiver(
            saveDirectory: recvDir.path,
            deviceName: 'LanRx',
            port: 0,
            tlsContext: rxId.createServerContext(),
            localIdentity: rxId,
            directFrequencyProvider: () => 5200,
            resolveDirectFrequency: () async {
              resolveDirectFreqCalled = true;
              return 5200;
            },
            // Explicitly not on active Direct subnet (simulates Router LAN peer during unrelated hosted AP).
            isPrivateDirectLinkForPeer: (_) => false,
            freeBytesProvider: () async => 2 * 1024 * 1024 * 1024,
            onListening: (boundPort) {
              if (!listening.isCompleted) listening.complete(boundPort);
            },
            onUpdate: (m) {
              if (m.phase == TransferPhase.receiving) {
                observedPrivateDirectDuringReceive ??=
                    receiver.activeTransferIsPrivateDirect;
              }
              if (m.phase == TransferPhase.done && !done.isCompleted) {
                done.complete();
              }
            },
            onRequestAuthV2: (req) async => req.isIdentityVerified,
            onDone: () {
              if (!stopped.isCompleted) stopped.complete();
            },
          ),
        );

        final port = await listening.future.timeout(const Duration(seconds: 5));
        try {
          await SenderController().sendData(
            paths: [srcFile.path],
            targetIp: '127.0.0.1',
            port: port,
            targetDeviceName: 'LanRx',
            senderDeviceName: 'LanTx',
            useTls: true,
            expectedPeerFingerprint: rxId.certFingerprint,
            localIdentity: txId,
            parallelStreams: 4,
            onPeerReportedFrequency: (f) => senderObservedFreq = f,
            onUpdate: (_) {},
          );
          await done.future.timeout(const Duration(seconds: 10));
        } finally {
          receiver.stop();
          await stopped.future.timeout(const Duration(seconds: 5));
        }

        expect(resolveDirectFreqCalled, isFalse);
        expect(senderObservedFreq, isNull);
        expect(observedPrivateDirectDuringReceive, isFalse);
        expect(
          File(p.join(recvDir.path, 'lan_strict_tls.bin')).readAsBytesSync(),
          equals(srcFile.readAsBytesSync()),
        );
      },
    );

    test(
      'E2E R2 Refutation: ReceiverController.stop() during final-ACK inline window aborts cleanly with zero lingering pendingFinalAck',
      () async {
        final root = Directory.systemTemp.createTempSync('daphq_e2e_ack_stop_');
        addTearDown(() {
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
        final recvDir = Directory(p.join(root.path, 'recv'))..createSync();
        final receiver = ReceiverController();
        final listening = Completer<int>();
        final stopped = Completer<void>();

        unawaited(
          receiver.startReceiver(
            saveDirectory: recvDir.path,
            deviceName: 'AckRx',
            port: 0,
            freeBytesProvider: () async => 1024 * 1024 * 1024,
            onListening: (boundPort) {
              if (!listening.isCompleted) listening.complete(boundPort);
            },
            onUpdate: (_) {},
            onRequestAuthV2: (_) async => true,
            onDone: () {
              if (!stopped.isCompleted) stopped.complete();
            },
          ),
        );

        final port = await listening.future.timeout(const Duration(seconds: 5));
        final client = await Socket.connect('127.0.0.1', port);
        addTearDown(() {
          try {
            client.destroy();
          } catch (_) {}
        });
        // Send a 1-byte v1 transfer and deliberately hold the client socket open
        // (never reading/closing after READY) so _sendFinalAckAndClose enters its inline wait.
        final payload = Uint8List.fromList([0x42]);
        client.write(
          '${jsonEncode({
            'fileName': 'tiny.bin',
            'senderDeviceName': 'SlowReader',
            'totalSize': 1,
            'files': [
              {'path': 'tiny.bin', 'size': 1},
            ],
          })}\n',
        );
        await client.flush();
        final reader = BufferedSocketReader(client);
        final ready = await reader.readJsonHeader(
          maxHeaderBytes: 64 * 1024,
          timeout: const Duration(seconds: 5),
        );
        expect(ready?.header['s'], 'r');
        client.add(payload);
        await client.flush();

        // Wait briefly so receiver finalizes and enters _sendFinalAckAndClose's 150ms inline window,
        // then call stop() mid-window.
        await Future<void>.delayed(const Duration(milliseconds: 40));
        receiver.stop();
        await stopped.future.timeout(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 220));

        // Must NOT have spawned an orphaned 2.5s linger after stop()!
        expect(receiver.hasPendingFinalAck, isFalse);
        await reader.cancel();
      },
    );

    test(
      'E2E 4-stream tiny-file node_modules stress: 1200 nested tiny files + mixed MB files transfer fast without timeout or partial leaks',
      () async {
        final root = Directory.systemTemp.createTempSync('daphq_e2e_tiny1200_');
        addTearDown(() {
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
        final txId = await DeviceIdentityService(
          directoryProvider: () async => Directory(p.join(root.path, 'tx')),
        ).loadOrCreate();
        final rxId = await DeviceIdentityService(
          directoryProvider: () async => Directory(p.join(root.path, 'rx')),
        ).loadOrCreate();
        final srcRoot = Directory(p.join(root.path, 'src', 'First-term'))
          ..createSync(recursive: true);
        final recvDir = Directory(p.join(root.path, 'recv'))..createSync();

        // Create 40 nested package folders with 30 tiny JS/JSON files each (1200 tiny files)
        // plus 2 multi-MB files to exercise both maxActiveFilePumps and 8MB chunking together.
        const int pkgCount = 40;
        const int filesPerPkg = 30;
        for (int pkg = 0; pkg < pkgCount; pkg++) {
          final pkgDir = Directory(
            p.join(srcRoot.path, 'node_modules', 'pkg_$pkg', 'dist'),
          )..createSync(recursive: true);
          for (int f = 0; f < filesPerPkg; f++) {
            final bytes = Uint8List.fromList(
              List<int>.generate(
                1024 + ((pkg * 31 + f * 17) % 3072),
                (i) => (i + pkg + f) & 0xFF,
              ),
            );
            File(p.join(pkgDir.path, 'mod_$f.min.js')).writeAsBytesSync(bytes);
          }
        }
        final bigPayload = Uint8List.fromList(
          List<int>.generate(2 * 1024 * 1024, (i) => (i * 13) & 0xFF),
        );
        File(p.join(srcRoot.path, 'bundle.bin')).writeAsBytesSync(bigPayload);

        final receiver = ReceiverController();
        final listening = Completer<int>();
        final stopped = Completer<void>();
        final done = Completer<void>();

        unawaited(
          receiver.startReceiver(
            saveDirectory: recvDir.path,
            deviceName: 'TinyRx',
            port: 0,
            tlsContext: rxId.createServerContext(),
            localIdentity: rxId,
            directFrequencyProvider: () => 5200,
            isPrivateDirectLinkProvider: () => true,
            freeBytesProvider: () async => 20 * 1024 * 1024 * 1024,
            onListening: (boundPort) {
              if (!listening.isCompleted) listening.complete(boundPort);
            },
            onUpdate: (m) {
              if (m.phase == TransferPhase.done && !done.isCompleted) {
                done.complete();
              }
            },
            onRequestAuthV2: (req) async => req.isIdentityVerified,
            onDone: () {
              if (!stopped.isCompleted) stopped.complete();
            },
          ),
        );

        final port = await listening.future.timeout(const Duration(seconds: 5));
        final sw = Stopwatch()..start();
        try {
          await SenderController().sendData(
            paths: [srcRoot.path],
            targetIp: '127.0.0.1',
            port: port,
            targetDeviceName: 'TinyRx',
            senderDeviceName: 'TinyTx',
            useTls: true,
            expectedPeerFingerprint: rxId.certFingerprint,
            localIdentity: txId,
            parallelStreams: 4,
            isPrivateDirectLinkProvider: () => true,
            onUpdate: (_) {},
          );
          await done.future.timeout(const Duration(seconds: 20));
          sw.stop();
        } finally {
          receiver.stop();
          await stopped.future.timeout(const Duration(seconds: 5));
        }

        // Verify exact file count (1200 tiny JS files + 1 big bundle), content fidelity,
        // and zero leftover .daphq-partial files.
        final receivedFiles = Directory(p.join(recvDir.path, 'First-term'))
            .listSync(recursive: true)
            .whereType<File>()
            .toList();
        expect(receivedFiles.length, pkgCount * filesPerPkg + 1);
        expect(
          receivedFiles.where((f) => f.path.endsWith('.daphq-partial')),
          isEmpty,
        );
        expect(
          File(p.join(recvDir.path, 'First-term', 'bundle.bin')).readAsBytesSync(),
          equals(bigPayload),
        );
        expect(
          File(
            p.join(
              recvDir.path,
              'First-term',
              'node_modules',
              'pkg_39',
              'dist',
              'mod_29.min.js',
            ),
          ).readAsBytesSync(),
          equals(
            File(
              p.join(
                srcRoot.path,
                'node_modules',
                'pkg_39',
                'dist',
                'mod_29.min.js',
              ),
            ).readAsBytesSync(),
          ),
        );
      },
    );

    test(
      'E2E v2 control-channel keepalive ({"s":"k"}) prevents false flushTimeout during slow receiver disk drain and completes cleanly',
      () async {
        final root = Directory.systemTemp.createTempSync('daphq_e2e_keepalive_');
        addTearDown(() {
          if (root.existsSync()) root.deleteSync(recursive: true);
        });
        // 16 MB payload so flushWithTimeout blocks while fake slow receiver pauses reading.
        final srcFile = File(p.join(root.path, 'slow_disk.bin'))
          ..writeAsBytesSync(
            Uint8List.fromList(
              List<int>.generate(16 * 1024 * 1024, (i) => i & 0xFF),
            ),
          );

        final server = await ServerSocket.bind('127.0.0.1', 0);
        addTearDown(server.close);
        final workerSubs = <StreamSubscription<Uint8List>>[];
        Timer? keepaliveTimer;
        Socket? controlSock;
        final workerSockets = <Socket>[];
        int workersCompleted = 0;

        server.listen((sock) async {
          final reader = BufferedSocketReader(sock);
          final hdr = await reader.readJsonHeader(
            maxHeaderBytes: 64 * 1024,
            timeout: const Duration(seconds: 5),
          );
          if (hdr == null) {
            sock.destroy();
            return;
          }
          if (hdr.header['role'] == 'data') {
            workerSockets.add(sock);
            // Deliberately hold the worker stream paused for 700ms (> 300ms flushTimeout!)
            // simulating slow Android FUSE tiny-file draining while keepalives prove liveness.
            await Future<void>.delayed(const Duration(milliseconds: 700));
            // Drain all bytes cleanly until EOF frame/close.
            while (await reader.moveNext(timeout: const Duration(seconds: 10))) {
              // Consume payload
            }
            await reader.cancel();
            workersCompleted++;
            if (workersCompleted >= 2) {
              keepaliveTimer?.cancel();
              try {
                controlSock?.write('${jsonEncode({'s': 'd'})}\n');
                await controlSock?.flush();
              } catch (_) {}
            }
            return;
          }

          controlSock = sock;
          sock.write(
            '${jsonEncode({'s': 'r', 'v': 2, 'streams': 2})}\n',
          );
          await sock.flush();
          keepaliveTimer = Timer.periodic(
            const Duration(milliseconds: 100),
            (_) {
              try {
                sock.write('{"s":"k"}\n');
              } catch (_) {}
            },
          );
        });

        try {
          final updates = <TransferModel>[];
          await SenderController().sendData(
            paths: [srcFile.path],
            targetIp: '127.0.0.1',
            port: server.port,
            targetDeviceName: 'SlowFusePhone',
            senderDeviceName: 'WinTx',
            useTls: false,
            parallelStreams: 2,
            flushTimeout: const Duration(milliseconds: 300),
            onUpdate: updates.add,
          );
          expect(updates.last.phase, TransferPhase.done);
        } finally {
          keepaliveTimer?.cancel();
          for (final sub in workerSubs) {
            await sub.cancel();
          }
          for (final ws in workerSockets) {
            ws.destroy();
          }
          controlSock?.destroy();
        }
      },
    );
  });
}
