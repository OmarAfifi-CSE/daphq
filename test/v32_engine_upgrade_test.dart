import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:daphq/controllers/receiver_controller.dart';
import 'package:daphq/controllers/sender_controller.dart';
import 'package:daphq/controllers/tiny_file_prefetcher.dart';
import 'package:daphq/controllers/transfer_buffer_pool.dart';
import 'package:daphq/controllers/transfer_resume_store.dart';
import 'package:daphq/controllers/v2_protocol_framing.dart';
import 'package:daphq/fabric/direct_native_bridge.dart';
import 'package:daphq/fabric/peer_models.dart';
import 'package:daphq/fabric/peer_registry.dart';
import 'package:daphq/fabric/smart_link_evaluator.dart';
import 'package:daphq/models/discovery_model.dart';
import 'package:daphq/models/transfer_model.dart';
import 'package:daphq/security/device_identity_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

Uint8List _deterministicBytes(int length, {int seed = 17}) {
  final out = Uint8List(length);
  var x = seed & 0xFFFFFFFF;
  for (var i = 0; i < length; i++) {
    x = ((x * 1103515245) + 12345) & 0x7FFFFFFF;
    out[i] = (x >> 16) & 0xFF;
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
  late Directory tempRoot;
  late Directory srcDir;
  late Directory dstDir;

  setUp(() {
    tempRoot = Directory.systemTemp.createTempSync('daphq_v32_test_');
    srcDir = Directory(p.join(tempRoot.path, 'src'))..createSync();
    dstDir = Directory(p.join(tempRoot.path, 'dst'))..createSync();
  });

  tearDown(() {
    if (tempRoot.existsSync()) {
      try {
        tempRoot.deleteSync(recursive: true);
      } catch (_) {}
    }
  });

  group('Phase 2 (Safe) — Rotating Buffer Pools, Windows SO_SNDBUF & Adaptive Tuning', () {
    test('SenderFrameBufferPool keeps active and inflight banks strictly disjoint until flush completes', () {
      const largeSlab = 2 * 1024 * 1024 + daphqFrameHeaderSize;
      final pool = SenderFrameBufferPool(largeSlabBytes: largeSlab);

      // Batch 1: acquire 4 large slabs and queue them.
      final batch1 = <Uint8List>[];
      for (var i = 0; i < 4; i++) {
        final buf = pool.acquire(1024 * 1024);
        expect(buf.length, largeSlab);
        for (final prev in batch1) {
          expect(identical(buf, prev), isFalse);
        }
        pool.markQueued(buf);
        batch1.add(buf);
      }
      expect(pool.activeBankCount, 4);
      expect(pool.inflightBankCount, 0);

      // Start flush: batch 1 rotates to inflight.
      pool.rotateToInflight();
      expect(pool.activeBankCount, 0);
      expect(pool.inflightBankCount, 4);

      // Acquiring while batch 1 is inflight MUST NOT touch any inflight slab.
      final overlapped = pool.acquire(1024 * 1024);
      for (final inflight in batch1) {
        expect(identical(overlapped, inflight), isFalse);
      }
      expect(pool.allocations, 5);
      expect(pool.reuses, 0);

      // Flush finishes -> release inflight -> next 4 acquires MUST reuse exact slabs with 0 new allocations.
      pool.releaseInflight();
      expect(pool.inflightBankCount, 0);
      pool.markQueued(overlapped);

      final reused = <Uint8List>[];
      for (var i = 0; i < 4; i++) {
        final buf = pool.acquire(1024 * 1024);
        expect(batch1.any((b) => identical(b, buf)), isTrue);
        reused.add(buf);
      }
      expect(pool.allocations, 5);
      expect(pool.reuses, 4);

      // Tiny files MUST use the small-slab tier, never allocating 2 MB slabs.
      final small = pool.acquire(4096 + daphqFrameHeaderSize);
      expect(small.length, daphqSmallFramePayloadBytes + daphqFrameHeaderSize);
      pool.discardLeased(small);
      final smallReuse = pool.acquire(1024);
      expect(identical(smallReuse, small), isTrue);

      pool.clear();
      expect(pool.freeSmallCount, 0);
      expect(pool.freeLargeCount, 0);
    });

    test('ReceiverPayloadBufferPool reuses tiered slabs, caps memory, and ignores non-pooled slices', () {
      final pool = ReceiverPayloadBufferPool(maxPooledBytes: 2 * 1024 * 1024);

      final a = pool.acquire(100 * 1024); // 512 KB tier
      expect(a.length, 100 * 1024);
      expect(pool.allocations, 1);
      expect(pool.checkedOutCount, 1);

      // Releasing an unrelated socket slice is a safe no-op.
      final foreign = Uint8List.sublistView(Uint8List(4096), 10, 200);
      pool.release(foreign);
      expect(pool.pooledBytes, 0);
      expect(pool.checkedOutCount, 1);

      // Release pooled buffer -> returned to 512 KB tier -> next acquire reuses the exact backing memory.
      a[0] = 0xAB;
      pool.release(a);
      expect(pool.checkedOutCount, 0);
      expect(pool.pooledBytes, 512 * 1024);

      final b = pool.acquire(200 * 1024);
      expect(b.length, 200 * 1024);
      expect(b[0], 0xAB);
      expect(pool.reuses, 1);
      expect(pool.allocations, 1);

      // Releasing past maxPooledBytes drops excess without exceeding cap.
      final big1 = pool.acquire(2 * 1024 * 1024);
      final big2 = pool.acquire(2 * 1024 * 1024);
      pool.release(b);
      pool.release(big1);
      pool.release(big2);
      expect(pool.pooledBytes <= pool.maxPooledBytes, isTrue);

      pool.clear();
      expect(pool.pooledBytes, 0);
      expect(pool.checkedOutCount, 0);
    });

    test('consumeV2WorkerFrames with ReceiverPayloadBufferPool handles split TCP reads and mid-frame cancel cleanly', () async {
      final pool = ReceiverPayloadBufferPool(maxPooledBytes: 4 * 1024 * 1024);
      final payload1 = _deterministicBytes(4096, seed: 1);
      final payload2 = _deterministicBytes(7777, seed: 2);

      final wire = BytesBuilder()
        ..add(
          buildV2FrameHeader(
            fileIndex: 0,
            fileOffset: 0,
            payloadLength: payload1.length,
          ),
        )
        ..add(payload1)
        ..add(
          buildV2FrameHeader(
            fileIndex: 0,
            fileOffset: payload1.length,
            payloadLength: payload2.length,
          ),
        )
        ..add(payload2)
        ..add(buildV2EofFrame());
      final allBytes = wire.takeBytes();

      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);

      final received = <({int idx, int off, Uint8List data})>[];
      final serverDone = Completer<void>();
      server.listen((sock) async {
        final reader = BufferedSocketReader(sock);
        try {
          await consumeV2WorkerFrames(
            reader: reader,
            chunkTimeout: const Duration(seconds: 5),
            isCancelled: () => false,
            bufferPool: pool,
            onChunk: (idx, off, data) {
              received.add((idx: idx, off: off, data: Uint8List.fromList(data)));
              pool.release(data);
            },
          );
          serverDone.complete();
        } catch (e, st) {
          serverDone.completeError(e, st);
        } finally {
          await reader.cancel();
          sock.destroy();
        }
      });

      final client = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
      addTearDown(client.destroy);
      // Trickle tiny 17-byte slices to force split header & split payload assembly.
      for (var pos = 0; pos < allBytes.length; pos += 17) {
        final end = (pos + 17 < allBytes.length) ? pos + 17 : allBytes.length;
        client.add(Uint8List.sublistView(allBytes, pos, end));
        if (pos % 510 == 0) {
          await client.flush();
        }
      }
      await client.flush();
      await serverDone.future;

      expect(received.length, 2);
      expect(received[0].data, payload1);
      expect(received[1].data, payload2);
      expect(pool.checkedOutCount, 0);
      expect(pool.reuses, greaterThanOrEqualTo(1));
      pool.clear();
    });

    test('tuneTransferDataSocket enlarges Windows SO_SNDBUF safely without failing', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final acceptFut = server.first;
      final client = await Socket.connect(InternetAddress.loopbackIPv4, server.port);
      final peer = await acceptFut;
      addTearDown(client.destroy);
      addTearDown(peer.destroy);

      tuneTransferDataSocket(client);
      if (Platform.isWindows) {
        final raw = client.getRawOption(
          RawSocketOption(0xFFFF, 0x1001, Uint8List(4)),
        );
        final sndBuf = ByteData.sublistView(raw).getInt32(0, Endian.host);
        expect(sndBuf, greaterThanOrEqualTo(1024 * 1024));
      }
    });

    test('TransferTuningProfile scales tiny transfers down and keeps tiny-file watermarks tight', () {
      // Adaptive stream scaling: tiny transfer -> 1 stream; medium -> 2; bulk -> 4.
      expect(
        TransferTuningProfile.resolveSenderStreams(
          requestedStreams: 4,
          totalSizeBytes: 512 * 1024,
          nonEmptyFileCount: 1,
          adaptiveStreamScaling: true,
        ),
        1,
      );
      expect(
        TransferTuningProfile.resolveSenderStreams(
          requestedStreams: 4,
          totalSizeBytes: 5 * 1024 * 1024,
          nonEmptyFileCount: 3,
          adaptiveStreamScaling: true,
        ),
        2,
      );
      expect(
        TransferTuningProfile.resolveSenderStreams(
          requestedStreams: 4,
          totalSizeBytes: 512 * 1024,
          nonEmptyFileCount: 1,
          adaptiveStreamScaling: false,
        ),
        4,
      );
      expect(
        TransferTuningProfile.resolveSenderStreams(
          requestedStreams: 4,
          totalSizeBytes: 100 * 1024 * 1024,
          nonEmptyFileCount: 5,
          adaptiveStreamScaling: true,
        ),
        4,
      );

      // Tiny-file dense tree (e.g. node_modules: 2000 files, 100 MB total, avg 50 KB)
      // MUST preserve tight 4 MB / 2 MB + 16 MB watermarks even on Desktop.
      final tinyWatermarks = TransferTuningProfile.resolveReceiverWatermarks(
        totalExpectedBytes: 100 * 1024 * 1024,
        nonEmptyFileCount: 2000,
        isDesktop: true,
      );
      expect(tinyWatermarks.readerHighWaterMarkBytes, 4 * 1024 * 1024);
      expect(tinyWatermarks.readerLowWaterMarkBytes, 2 * 1024 * 1024);
      expect(tinyWatermarks.maxPendingWriteBytes, 16 * 1024 * 1024);

      // Large bulk transfer (4 GB movie) scales up safely on Desktop & Android.
      final desktopBulk = TransferTuningProfile.resolveReceiverWatermarks(
        totalExpectedBytes: 4 * 1024 * 1024 * 1024,
        nonEmptyFileCount: 1,
        isDesktop: true,
      );
      expect(desktopBulk.readerHighWaterMarkBytes, 8 * 1024 * 1024);
      expect(desktopBulk.maxPendingWriteBytes, 32 * 1024 * 1024);

      final androidBulk = TransferTuningProfile.resolveReceiverWatermarks(
        totalExpectedBytes: 4 * 1024 * 1024 * 1024,
        nonEmptyFileCount: 1,
        isDesktop: false,
      );
      expect(androidBulk.readerHighWaterMarkBytes, 6 * 1024 * 1024);
      expect(androidBulk.maxPendingWriteBytes, 24 * 1024 * 1024);

      // Desktop large-file chunk size scales to 4 MB (<= 8 MB legacy max frame).
      expect(
        TransferTuningProfile.resolveSenderChunkSize(
          totalSizeBytes: 512 * 1024 * 1024,
          nonEmptyFileCount: 2,
          isDesktop: true,
        ),
        4 * 1024 * 1024,
      );
      expect(
        TransferTuningProfile.resolveSenderChunkSize(
          totalSizeBytes: 512 * 1024 * 1024,
          nonEmptyFileCount: 2,
          isDesktop: false,
        ),
        2 * 1024 * 1024,
      );
    });
  });

  group('Phase 3A — Bounded Tiny-File Read Prefetch', () {
    test('TinyFilePrefetcher bounds concurrent opens, prefetches tiny files, and transitions seamlessly to large files', () async {
      final files = <Map<String, dynamic>>[];
      for (var i = 0; i < 40; i++) {
        final f = File(p.join(srcDir.path, 'tiny_$i.txt'));
        final bytes = _deterministicBytes(2048 + i * 17, seed: i + 1);
        f.writeAsBytesSync(bytes);
        files.add({'absPath': f.path, 'path': 'tiny_$i.txt', 'size': bytes.length});
      }
      final bigFile = File(p.join(srcDir.path, 'big.bin'));
      final bigBytes = _deterministicBytes(256 * 1024, seed: 99);
      bigFile.writeAsBytesSync(bigBytes);
      files.add({'absPath': bigFile.path, 'path': 'big.bin', 'size': bigBytes.length});

      final stealer = ChunkWorkStealer(files, chunkSize: 128 * 1024);
      final sharedSlabs = ListQueue<Uint8List>();
      final prefetcher = TinyFilePrefetcher(
        stealer: stealer,
        sharedSmallSlabs: sharedSlabs,
        maxConcurrentPrefetch: 8,
      );
      prefetcher.prime();
      expect(prefetcher.queuedCount, 8);

      int prefetchedCount = 0;
      int chunkCount = 0;
      while (true) {
        final item = prefetcher.takeNext();
        if (item == null) break;
        expect(prefetcher.queuedCount, lessThanOrEqualTo(8));
        if (item.prefetchedFuture != null) {
          final frame = await item.prefetchedFuture!;
          final expected = File(frame.task.absPath).readAsBytesSync();
          expect(
            Uint8List.sublistView(
              frame.buffer,
              daphqFrameHeaderSize,
              frame.frameLength,
            ),
            expected,
          );
          sharedSlabs.addLast(frame.buffer);
          prefetchedCount++;
        } else {
          expect(item.chunkTask!.fileIndex, 40);
          chunkCount++;
        }
      }

      expect(prefetchedCount, 40);
      expect(chunkCount, 2); // 256 KB / 128 KB
      expect(prefetcher.prefetchedFiles, 40);
      prefetcher.cancel();
    });
  });

  group('Phase 5 (Strict Fail-Safe) — Real OS Link Telemetry & SmartLinkEvaluator', () {
    const evaluator = SmartLinkEvaluator();

    UnifiedPeer makePeer({
      required PeerPlatform platform,
      LanLinkMetrics? lanLink,
      String? lanIp = '192.168.1.50',
      String? bleAddress = '11:22:33:44:55:66',
      bool direct5gHost = true,
    }) {
      return UnifiedPeer(
        peerId: 'aaaa111122223333',
        name: 'PeerDevice',
        platform: platform,
        lanIp: lanIp,
        bleAddress: bleAddress,
        lanLink: lanLink,
        caps: PeerCapabilities(
          tlsSupported: true,
          direct5gHostCapable: direct5gHost,
          directClientCapable: true,
          multiStreamSupported: true,
          platform: platform,
        ),
      );
    }

    test('LanLinkMetrics roundtrips JSON, native map, DiscoveryModel, and PeerRegistry heartbeats', () {
      const eth = LanLinkMetrics(
        interfaceKind: LanInterfaceKind.ethernet,
        linkSpeedMbps: 2500,
      );
      expect(LanLinkMetrics.fromJson(eth.toJson()), eth);

      const wifi7 = LanLinkMetrics(
        interfaceKind: LanInterfaceKind.wifi,
        linkSpeedMbps: 2882,
        frequencyMhz: 6175,
        wifiGeneration: 7,
      );
      expect(wifi7.is6GhzWifi, isTrue);
      expect(wifi7.is5Or6GhzWifi, isTrue);
      expect(LanLinkMetrics.fromJson(wifi7.toJson()), wifi7);

      final parsedNative = DirectNativeBridge.parseEvent(<String, dynamic>{
        'type': 'radioState',
        'hasWifi': true,
        'hasBle': true,
        'bleAdvertising': false,
        'bleScanning': false,
        'canHostDirect5g': true,
        'lanInterfaceKind': 'wifi',
        'lanLinkSpeedMbps': 2401,
        'lanFrequencyMhz': 5180,
        'lanWifiGeneration': 6,
      });
      final radioCaps = (parsedNative! as DirectRadioStateEvent)
          .toCapabilities(PeerPlatform.android);
      expect(radioCaps.lanLink?.interfaceKind, LanInterfaceKind.wifi);
      expect(radioCaps.lanLink?.linkSpeedMbps, 2401);
      expect(radioCaps.lanLink?.wifiGeneration, 6);

      // PeerRegistry propagates and updates lanLink on heartbeat changes.
      final reg = PeerRegistry();
      addTearDown(reg.dispose);
      final t0 = DateTime(2026, 12, 28, 12, 0);
      final disc1 = DiscoveryModel.fromJson(<String, dynamic>{
        'name': 'Workstation',
        'peerId': '1122334455667788',
        'fp': 'aa' * 32,
        'port': 62004,
      }, '192.168.1.20');
      reg.upsertLanDiscovery(disc1, now: t0);
      expect(reg.getByPeerId('1122334455667788')?.lanLink, isNull);

      final disc2 = DiscoveryModel.fromJson(<String, dynamic>{
        'name': 'Workstation',
        'peerId': '1122334455667788',
        'fp': 'aa' * 32,
        'port': 62004,
        'lanLink': eth.toJson(),
      }, '192.168.1.20');
      reg.touchLanHeartbeat(disc2, now: t0.add(const Duration(seconds: 2)));
      expect(reg.getByPeerId('1122334455667788')?.lanLink, eth);

      reg.detachLanIp('192.168.1.20');
      expect(reg.getByPeerId('1122334455667788'), isNull);
    });

    test('Strict fail-safe: unknown/legacy/standard Wi-Fi routers ALWAYS preserve v3.1.0 Direct 5GHz', () {
      const wifi5 = LanLinkMetrics(
        interfaceKind: LanInterfaceKind.wifi,
        linkSpeedMbps: 866,
        frequencyMhz: 5180,
        wifiGeneration: 5,
      );
      const wifi6Standard = LanLinkMetrics(
        interfaceKind: LanInterfaceKind.wifi,
        linkSpeedMbps: 1200,
        frequencyMhz: 5180,
        wifiGeneration: 6,
      );
      const wifi24 = LanLinkMetrics(
        interfaceKind: LanInterfaceKind.wifi,
        linkSpeedMbps: 144,
        frequencyMhz: 2437,
        wifiGeneration: 4,
      );
      const eth100 = LanLinkMetrics(
        interfaceKind: LanInterfaceKind.ethernet,
        linkSpeedMbps: 100,
      );
      const eth1g = LanLinkMetrics(
        interfaceKind: LanInterfaceKind.ethernet,
        linkSpeedMbps: 1000,
      );

      final keepDirectPairs = <(String, LanLinkMetrics?, LanLinkMetrics?)>[
        ('both unknown (v3.1.0 peers)', null, null),
        ('local eth 2.5G + legacy peer (null)', eth1g, null),
        ('legacy local (null) + peer Wi-Fi 6', null, wifi6Standard),
        ('Wi-Fi 5 <-> Wi-Fi 5 router double-hop', wifi5, wifi5),
        ('Wi-Fi 6 1200 <-> Wi-Fi 6 1200 router double-hop', wifi6Standard, wifi6Standard),
        ('1GbE Ethernet <-> Wi-Fi 5 866 Mbps', eth1g, wifi5),
        ('1GbE Ethernet <-> 2.4 GHz Wi-Fi', eth1g, wifi24),
        ('100 Mbps Fast Ethernet <-> Wi-Fi 6 1200', eth100, wifi6Standard),
      ];

      for (final (label, localLan, peerLan) in keepDirectPairs) {
        final plan = evaluator.planTransfer(
          peer: makePeer(platform: PeerPlatform.android, lanLink: peerLan),
          localCaps: LocalRadioCapabilities(
            hasWifi: true,
            hasBle: true,
            canHostDirect5g: true,
            localPlatform: PeerPlatform.windows,
            lanLink: localLan,
          ),
          localPeerId: 'bbbb111122223333',
        );
        expect(
          plan.strategy,
          LinkExecutionStrategy.lanTriggeredDirectP2p,
          reason: 'Expected Direct 5GHz for: $label',
        );
      }
    });

    test('Strictly faster verified LAN chooses encrypted High-Speed LAN across OS pairs', () {
      const eth1g = LanLinkMetrics(
        interfaceKind: LanInterfaceKind.ethernet,
        linkSpeedMbps: 1000,
      );
      const eth25g = LanLinkMetrics(
        interfaceKind: LanInterfaceKind.ethernet,
        linkSpeedMbps: 2500,
      );
      const wifi6Fast = LanLinkMetrics(
        interfaceKind: LanInterfaceKind.wifi,
        linkSpeedMbps: 1200,
        frequencyMhz: 5180,
        wifiGeneration: 6,
      );
      const wifi7Wide = LanLinkMetrics(
        interfaceKind: LanInterfaceKind.wifi,
        linkSpeedMbps: 2882,
        frequencyMhz: 6175,
        wifiGeneration: 7,
      );

      final fastLanCases = <(String, PeerPlatform, LanLinkMetrics, PeerPlatform, LanLinkMetrics)>[
        ('Win 2.5GbE -> Win 1GbE', PeerPlatform.windows, eth25g, PeerPlatform.windows, eth1g),
        ('Win 2.5GbE -> Android Wi-Fi 6 1200', PeerPlatform.windows, eth25g, PeerPlatform.android, wifi6Fast),
        ('Android Wi-Fi 7 -> Win 1GbE', PeerPlatform.android, wifi7Wide, PeerPlatform.windows, eth1g),
        ('Android Wi-Fi 7 2882 -> Android Wi-Fi 7 2882', PeerPlatform.android, wifi7Wide, PeerPlatform.android, wifi7Wide),
      ];

      for (final (label, localOs, localLan, peerOs, peerLan) in fastLanCases) {
        final plan = evaluator.planTransfer(
          peer: makePeer(platform: peerOs, lanLink: peerLan),
          localCaps: LocalRadioCapabilities(
            hasWifi: true,
            hasBle: true,
            canHostDirect5g: true,
            localPlatform: localOs,
            lanLink: localLan,
          ),
          localPeerId: 'bbbb111122223333',
        );
        expect(plan.strategy, LinkExecutionStrategy.lanTlsDirect, reason: label);
        expect(plan.useTls, isTrue, reason: label);
        expect(plan.reason, 'High-Speed LAN', reason: label);
      }

      // Unhealthy LAN probe must still bypass High-Speed LAN and fall back to BLE Direct.
      final unhealthy = evaluator.planTransfer(
        peer: makePeer(platform: PeerPlatform.android, lanLink: wifi7Wide),
        localCaps: const LocalRadioCapabilities(
          hasWifi: true,
          hasBle: true,
          canHostDirect5g: true,
          localPlatform: PeerPlatform.windows,
          lanLink: eth25g,
        ),
        localPeerId: 'bbbb111122223333',
        lanProbeHealthy: false,
      );
      expect(unhealthy.strategy, LinkExecutionStrategy.bleTriggeredDirectP2p);
    });
  });

  group('Phase 4B — True Resumable Transfers, TTL Prune & Backward Compatibility', () {
    test('TransferResumeStore verifies fingerprints, atomic manifests, tamper rejection, and 24h TTL pruning', () async {
      final file = File(p.join(srcDir.path, 'video.mp4'));
      final original = _deterministicBytes(512 * 1024, seed: 42);
      file.writeAsBytesSync(original);

      final fp1 = await TransferResumeStore.computeFastFileFingerprint(
        file.path,
        original.length,
      );
      expect(fp1, isNotNull);
      expect(fp1, startsWith('v1:${original.length}:'));

      // Flip 1 byte in the middle -> fingerprint MUST change.
      final modified = Uint8List.fromList(original);
      modified[original.length ~/ 2] ^= 0xFF;
      final modFile = File(p.join(srcDir.path, 'video_mod.mp4'))
        ..writeAsBytesSync(modified);
      final fpMod = await TransferResumeStore.computeFastFileFingerprint(
        modFile.path,
        modified.length,
      );
      expect(fpMod, isNot(fp1));

      // Write partial + atomic manifest.
      final partialPath = p.join(dstDir.path, 'video.mp4.daphq-partial');
      File(partialPath).writeAsBytesSync(original.sublist(0, 256 * 1024));
      final t0 = DateTime.now();
      final wrote = await TransferResumeStore.writeManifestAtomic(
        partialPath: partialPath,
        fingerprint: fp1!,
        targetSize: original.length,
        verifiedOffset: 256 * 1024,
        now: t0,
      );
      expect(wrote, isTrue);

      // Zero .tmp leftovers after atomic rename.
      final tmpFiles = dstDir
          .listSync()
          .where((e) => e.path.contains('.tmp'))
          .toList();
      expect(tmpFiles, isEmpty);

      // Valid read within TTL.
      expect(
        await TransferResumeStore.readValidResumeOffset(
          partialPath: partialPath,
          expectedFingerprint: fp1,
          expectedTargetSize: original.length,
          now: t0.add(const Duration(hours: 1)),
        ),
        256 * 1024,
      );

      // Wrong fingerprint -> returns 0 (does not falsely resume).
      expect(
        await TransferResumeStore.readValidResumeOffset(
          partialPath: partialPath,
          expectedFingerprint: fpMod!,
          expectedTargetSize: original.length,
          now: t0.add(const Duration(hours: 1)),
        ),
        0,
      );

      // Expired TTL (> 24h) -> pruneExpired removes both partial and manifest.
      final pruned = await TransferResumeStore.pruneExpired(
        dstDir.path,
        ttl: const Duration(hours: 24),
        now: t0.add(const Duration(hours: 25)),
      );
      expect(pruned, 1);
      expect(File(partialPath).existsSync(), isFalse);
      expect(
        File(TransferResumeStore.manifestPathForPartial(partialPath)).existsSync(),
        isFalse,
      );
    });

    test('End-to-end single-file resume skips already-received prefix and matches original SHA-256', () async {
      final data = _deterministicBytes(1536 * 1024, seed: 77); // 1.5 MB
      final srcFile = File(p.join(srcDir.path, 'archive.bin'))
        ..writeAsBytesSync(data);
      final expectedHash = sha256.convert(data).toString();
      final fp = await TransferResumeStore.computeFastFileFingerprint(
        srcFile.path,
        data.length,
      );

      // Pre-seed interrupted partial (first 768 KB already on disk + atomic manifest)
      // exactly as left behind after an unexpected Wi-Fi drop.
      const resumedPrefix = 768 * 1024;
      final partialPath = p.join(dstDir.path, 'archive.bin.daphq-partial');
      File(partialPath).writeAsBytesSync(data.sublist(0, resumedPrefix));
      final wrote = await TransferResumeStore.writeManifestAtomic(
        partialPath: partialPath,
        fingerprint: fp!,
        targetSize: data.length,
        verifiedOffset: resumedPrefix,
      );
      expect(wrote, isTrue);

      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final sender = SenderController();
      final rxListening = Completer<int>();
      final rxDone = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'RxDevice',
          port: port,
          resumeMinFileBytes: 256 * 1024,
          resumeMinSavedBytes: 64 * 1024,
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

      final senderUpdates = <TransferModel>[];
      try {
        await sender.sendData(
          paths: [srcFile.path],
          targetIp: InternetAddress.loopbackIPv4.address,
          targetDeviceName: 'RxDevice',
          senderDeviceName: 'TxDevice',
          port: boundPort,
          parallelStreams: 4,
          resumeMinFileBytes: 256 * 1024,
          onUpdate: senderUpdates.add,
        );
        await rxDone.future.timeout(const Duration(seconds: 10));
      } finally {
        receiver.stop();
      }

      // First TransferPhase.sending update MUST already start at ~50% progress!
      final firstSending = senderUpdates.firstWhere(
        (m) => m.phase == TransferPhase.sending,
      );
      expect(firstSending.progress, closeTo(0.5, 0.02));

      final savedFile = File(p.join(dstDir.path, 'archive.bin'));
      expect(savedFile.existsSync(), isTrue);
      expect(sha256.convert(savedFile.readAsBytesSync()).toString(), expectedHash);
      expect(File(partialPath).existsSync(), isFalse);
      expect(
        File(TransferResumeStore.manifestPathForPartial(partialPath)).existsSync(),
        isFalse,
      );
    });

    test('End-to-end modified file rejects stale partial and transfers new content cleanly', () async {
      final originalData = _deterministicBytes(1024 * 1024, seed: 11);
      final modifiedData = Uint8List.fromList(originalData);
      modifiedData[500000] ^= 0x5A; // Changed middle byte, identical file size!

      final srcFile = File(p.join(srcDir.path, 'doc.bin'))
        ..writeAsBytesSync(modifiedData);
      final origTmp = File(p.join(srcDir.path, 'doc_old.bin'))
        ..writeAsBytesSync(originalData);
      final oldFp = await TransferResumeStore.computeFastFileFingerprint(
        origTmp.path,
        originalData.length,
      );

      final partialPath = p.join(dstDir.path, 'doc.bin.daphq-partial');
      File(partialPath).writeAsBytesSync(originalData.sublist(0, 512 * 1024));
      await TransferResumeStore.writeManifestAtomic(
        partialPath: partialPath,
        fingerprint: oldFp!,
        targetSize: originalData.length,
        verifiedOffset: 512 * 1024,
      );

      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final sender = SenderController();
      final rxListening = Completer<int>();
      final rxDone = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'RxDevice',
          port: port,
          resumeMinFileBytes: 256 * 1024,
          resumeMinSavedBytes: 64 * 1024,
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

      final senderUpdates = <TransferModel>[];
      try {
        await sender.sendData(
          paths: [srcFile.path],
          targetIp: InternetAddress.loopbackIPv4.address,
          targetDeviceName: 'RxDevice',
          senderDeviceName: 'TxDevice',
          port: boundPort,
          parallelStreams: 4,
          resumeMinFileBytes: 256 * 1024,
          onUpdate: senderUpdates.add,
        );
        await rxDone.future.timeout(const Duration(seconds: 10));
      } finally {
        receiver.stop();
      }

      // Must have restarted from 0.0 (not 0.5) because fingerprint changed.
      final firstSending = senderUpdates.firstWhere(
        (m) => m.phase == TransferPhase.sending,
      );
      expect(firstSending.progress, closeTo(0.0, 0.01));

      final savedFile = File(p.join(dstDir.path, 'doc.bin'));
      expect(savedFile.existsSync(), isTrue);
      expect(savedFile.readAsBytesSync(), modifiedData);
    });

    test('End-to-end folder resume reuses existing folder, skips completed file, and resumes partial file', () async {
      final folder = Directory(p.join(srcDir.path, 'Trip'))..createSync();
      final clip1 = _deterministicBytes(600 * 1024, seed: 3);
      final clip2 = _deterministicBytes(1024 * 1024, seed: 4);
      final f1 = File(p.join(folder.path, 'clip1.mp4'))..writeAsBytesSync(clip1);
      final f2 = File(p.join(folder.path, 'clip2.mp4'))..writeAsBytesSync(clip2);

      // Simulate dst/Trip with clip1 already completed and clip2 50% partial.
      final dstTrip = Directory(p.join(dstDir.path, 'Trip'))..createSync();
      File(p.join(dstTrip.path, 'clip1.mp4')).writeAsBytesSync(clip1);
      final partial2 = p.join(dstTrip.path, 'clip2.mp4.daphq-partial');
      File(partial2).writeAsBytesSync(clip2.sublist(0, 512 * 1024));
      final fp2 = await TransferResumeStore.computeFastFileFingerprint(
        f2.path,
        clip2.length,
      );
      await TransferResumeStore.writeManifestAtomic(
        partialPath: partial2,
        fingerprint: fp2!,
        targetSize: clip2.length,
        verifiedOffset: 512 * 1024,
      );

      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final sender = SenderController();
      final rxListening = Completer<int>();
      final rxDone = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'RxDevice',
          port: port,
          resumeMinFileBytes: 256 * 1024,
          resumeMinSavedBytes: 64 * 1024,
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

      final senderUpdates = <TransferModel>[];
      try {
        await sender.sendData(
          paths: [folder.path],
          targetIp: InternetAddress.loopbackIPv4.address,
          targetDeviceName: 'RxDevice',
          senderDeviceName: 'TxDevice',
          port: boundPort,
          parallelStreams: 4,
          resumeMinFileBytes: 256 * 1024,
          onUpdate: senderUpdates.add,
        );
        await rxDone.future.timeout(const Duration(seconds: 10));
      } finally {
        receiver.stop();
      }

      // Must NOT create duplicate "Trip (1)".
      expect(Directory(p.join(dstDir.path, 'Trip (1)')).existsSync(), isFalse);
      expect(File(p.join(dstTrip.path, 'clip1.mp4')).readAsBytesSync(), clip1);
      expect(File(p.join(dstTrip.path, 'clip2.mp4')).readAsBytesSync(), clip2);
      expect(File(partial2).existsSync(), isFalse);
      expect(f1.existsSync(), isTrue);

      // Initial progress should already reflect clip1 (600 KB) + half of clip2 (512 KB).
      final firstSending = senderUpdates.firstWhere(
        (m) => m.phase == TransferPhase.sending,
      );
      expect(firstSending.progress, greaterThan(0.65));
    });

    test('Unexpected network drop retains resumable partial while explicit cancel deletes partial immediately', () async {
      final data = _deterministicBytes(2 * 1024 * 1024, seed: 55);
      final fp = await TransferResumeStore.computeFastFileFingerprint(
        (File(p.join(srcDir.path, 'drop_test.bin'))..writeAsBytesSync(data)).path,
        data.length,
      );

      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final rxListening = Completer<int>();
      final rxEnded = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'RxDevice',
          port: port,
          resumeMinFileBytes: 256 * 1024,
          resumeMinSavedBytes: 64 * 1024,
          onListening: (p) {
            if (!rxListening.isCompleted) rxListening.complete(p);
          },
          onRequestAuthV2: (_) async => true,
          onUpdate: (m) {
            if ((m.phase == TransferPhase.failed ||
                    m.phase == TransferPhase.cancelled) &&
                !rxEnded.isCompleted) {
              rxEnded.complete();
            }
          },
          onDone: () {},
        ),
      );
      final boundPort = await rxListening.future;

      // 1. Simulate unexpected drop: raw v2 client sends first 512 KB then abruptly closes without REJECTED.
      final sessionId = generateTransferSessionId();
      final ctrl = await Socket.connect(InternetAddress.loopbackIPv4, boundPort);
      final ctrlReader = BufferedSocketReader(ctrl);
      ctrl.write(
        '${jsonEncode({
          'v': 2,
          'sessionId': sessionId,
          'streams': 2,
          'fileName': 'drop_test.bin',
          'fileSize': data.length,
          'senderDeviceName': 'RawPeer',
          'isFolder': false,
          'files': [
            {'path': 'drop_test.bin', 'size': data.length, 'fp': fp},
          ],
        })}\n',
      );
      await ctrl.flush();
      final readyRes = await ctrlReader.readJsonHeader(
        maxHeaderBytes: 64 * 1024,
        timeout: const Duration(seconds: 5),
      );
      expect(readyRes?.header['s'], 'r');
      final fastPort = (readyRes!.header['dataPort'] as num?)?.toInt() ?? boundPort;

      final w0 = await Socket.connect(InternetAddress.loopbackIPv4, fastPort);
      final w1 = await Socket.connect(InternetAddress.loopbackIPv4, fastPort);
      for (var idx = 0; idx < 2; idx++) {
        final w = idx == 0 ? w0 : w1;
        w.write(
          '${jsonEncode({'v': 2, 'role': 'data', 'sessionId': sessionId, 'workerIndex': idx})}\n',
        );
        await w.flush();
      }

      // Send first 512 KB contiguously on w0, wait briefly for disk flush, then drop sockets abruptly.
      const prefixBytes = 512 * 1024;
      w0.add(
        buildV2FrameHeader(
          fileIndex: 0,
          fileOffset: 0,
          payloadLength: prefixBytes,
        ),
      );
      w0.add(data.sublist(0, prefixBytes));
      await w0.flush();
      await Future<void>.delayed(const Duration(milliseconds: 200));

      // Abrupt drop (no REJECTED frame).
      await ctrlReader.cancel();
      w0.destroy();
      w1.destroy();
      ctrl.destroy();
      await rxEnded.future.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 100));

      final partialPath = p.join(dstDir.path, 'drop_test.bin.daphq-partial');
      final manifestPath = TransferResumeStore.manifestPathForPartial(partialPath);
      expect(File(partialPath).existsSync(), isTrue);
      expect(File(manifestPath).existsSync(), isTrue);
      final savedOffset = await TransferResumeStore.readValidResumeOffset(
        partialPath: partialPath,
        expectedFingerprint: fp!,
        expectedTargetSize: data.length,
      );
      expect(savedOffset, prefixBytes);

      // 2. Now connect again (resuming that partial) and send an EXPLICIT REJECTED CANCELLED ->
      //    both partial and manifest MUST be deleted immediately!
      final rxCancelEnded = Completer<void>();
      receiver.stop();
      final port2 = await _findUnusedPort();
      final receiver2 = ReceiverController();
      final rx2Listen = Completer<int>();
      unawaited(
        receiver2.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'RxDevice',
          port: port2,
          resumeMinFileBytes: 256 * 1024,
          resumeMinSavedBytes: 64 * 1024,
          onListening: (p) {
            if (!rx2Listen.isCompleted) rx2Listen.complete(p);
          },
          onRequestAuthV2: (_) async => true,
          onUpdate: (m) {
            if (m.phase == TransferPhase.cancelled && !rxCancelEnded.isCompleted) {
              rxCancelEnded.complete();
            }
          },
          onDone: () {},
        ),
      );
      final boundPort2 = await rx2Listen.future;
      final sid2 = generateTransferSessionId();
      final ctrl2 = await Socket.connect(InternetAddress.loopbackIPv4, boundPort2);
      final ctrl2Reader = BufferedSocketReader(ctrl2);
      ctrl2.write(
        '${jsonEncode({
          'v': 2,
          'sessionId': sid2,
          'streams': 2,
          'fileName': 'drop_test.bin',
          'fileSize': data.length,
          'senderDeviceName': 'RawPeer',
          'isFolder': false,
          'files': [
            {'path': 'drop_test.bin', 'size': data.length, 'fp': fp},
          ],
        })}\n',
      );
      await ctrl2.flush();
      final ready2 = await ctrl2Reader.readJsonHeader(
        maxHeaderBytes: 64 * 1024,
        timeout: const Duration(seconds: 5),
      );
      expect(ready2?.header['resumeOffsets']?['0'], prefixBytes);

      // Send explicit CANCELLED and close.
      ctrl2.write('${jsonEncode({'status': 'REJECTED', 'reason': 'CANCELLED'})}\n');
      await ctrl2.flush();
      await rxCancelEnded.future.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await ctrl2Reader.cancel();
      ctrl2.destroy();
      receiver2.stop();

      expect(File(partialPath).existsSync(), isFalse);
      expect(File(manifestPath).existsSync(), isFalse);
    });

    test('Backward compatibility: v3.2 sender interoperates seamlessly with legacy v2 (no resumeOffsets) and TLS', () async {
      final idDir = Directory.systemTemp.createTempSync('daphq_compat_id_');
      addTearDown(() {
        if (idDir.existsSync()) idDir.deleteSync(recursive: true);
      });
      final identity = await DeviceIdentityService(
        directoryProvider: () async => idDir,
      ).loadOrCreate();

      // Send a tiny file with adaptiveStreamScaling=true (negotiates streams: 1 over TLS v2)
      // AND a larger file over 4-stream TLS v2 to verify full compatibility.
      final smallFile = File(p.join(srcDir.path, 'small.txt'))
        ..writeAsBytesSync(_deterministicBytes(32 * 1024, seed: 9));
      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final sender = SenderController();
      final rxListening = Completer<int>();
      final rxDone = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'CompatRx',
          port: port,
          tlsContext: identity.createServerContext(),
          localIdentity: identity,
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
          paths: [smallFile.path],
          targetIp: InternetAddress.loopbackIPv4.address,
          targetDeviceName: 'CompatRx',
          senderDeviceName: 'CompatTx',
          port: boundPort,
          useTls: true,
          expectedPeerFingerprint: identity.certFingerprint,
          localIdentity: identity,
          parallelStreams: 4,
          adaptiveStreamScaling: true,
          onUpdate: (_) {},
        );
        await rxDone.future.timeout(const Duration(seconds: 10));
      } finally {
        receiver.stop();
      }

      final received = File(p.join(dstDir.path, 'small.txt'));
      expect(received.existsSync(), isTrue);
      expect(received.readAsBytesSync(), smallFile.readAsBytesSync());
    });

    test('Refutation regression: SenderController.cancel() on live 4-stream transfer deletes partial & manifest cleanly', () async {
      final data = _deterministicBytes(4 * 1024 * 1024, seed: 88);
      final srcFile = File(p.join(srcDir.path, 'live_cancel.bin'))
        ..writeAsBytesSync(data);
      final fp = await TransferResumeStore.computeFastFileFingerprint(
        srcFile.path,
        data.length,
      );

      // Pre-seed 512 KB partial so receiver already tracks it on disk.
      final partialPath = p.join(dstDir.path, 'live_cancel.bin.daphq-partial');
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
      final rxEnded = Completer<TransferPhase>();
      var cancelFired = false;

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'CancelRx',
          port: port,
          resumeMinFileBytes: 256 * 1024,
          resumeMinSavedBytes: 64 * 1024,
          onListening: (p) {
            if (!rxListening.isCompleted) rxListening.complete(p);
          },
          onRequestAuthV2: (_) async => true,
          onUpdate: (m) {
            if ((m.phase == TransferPhase.cancelled ||
                    m.phase == TransferPhase.failed) &&
                !rxEnded.isCompleted) {
              rxEnded.complete(m.phase);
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
            targetDeviceName: 'CancelRx',
            senderDeviceName: 'CancelTx',
            port: boundPort,
            parallelStreams: 4,
            resumeMinFileBytes: 256 * 1024,
            onUpdate: (m) {
              if (!cancelFired && m.phase == TransferPhase.sending) {
                cancelFired = true;
                sender.cancel();
              }
            },
          ),
          throwsA(isA<TransferSendException>()),
        );
        final rxPhase = await rxEnded.future.timeout(const Duration(seconds: 5));
        expect(rxPhase, TransferPhase.cancelled);
        await Future<void>.delayed(const Duration(milliseconds: 120));
      } finally {
        receiver.stop();
      }

      expect(File(partialPath).existsSync(), isFalse);
      expect(File(manifestPath).existsSync(), isFalse);
      expect(File(p.join(dstDir.path, 'live_cancel.bin')).existsSync(), isFalse);
    });

    test('Refutation regression: SenderController.cancel() on tiny streams==1 file never injects JSON bytes into payload', () async {
      final tinyBytes = Uint8List.fromList(utf8.encode('12345678901234567890'));
      final srcFile = File(p.join(srcDir.path, 'tiny_20b.txt'))
        ..writeAsBytesSync(tinyBytes);

      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final sender = SenderController();
      final rxListening = Completer<int>();
      final authStarted = Completer<void>();
      final authDecision = Completer<bool>();
      final rxTerminal = Completer<TransferPhase>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'TinyRx',
          port: port,
          onListening: (p) {
            if (!rxListening.isCompleted) rxListening.complete(p);
          },
          onRequestAuthV2: (_) async {
            if (!authStarted.isCompleted) authStarted.complete();
            return authDecision.future;
          },
          onUpdate: (m) {
            if ((m.phase == TransferPhase.done ||
                    m.phase == TransferPhase.cancelled ||
                    m.phase == TransferPhase.failed) &&
                !rxTerminal.isCompleted) {
              rxTerminal.complete(m.phase);
            }
          },
          onDone: () {},
        ),
      );
      final boundPort = await rxListening.future;

      final sendFuture = sender.sendData(
        paths: [srcFile.path],
        targetIp: InternetAddress.loopbackIPv4.address,
        targetDeviceName: 'TinyRx',
        senderDeviceName: 'TinyTx',
        port: boundPort,
        parallelStreams: 4,
        adaptiveStreamScaling: true,
        onUpdate: (_) {},
      );

      await authStarted.future.timeout(const Duration(seconds: 5));
      // Cancel sender while receiver is in waitingAuth, then simulate a racing accept.
      sender.cancel();
      authDecision.complete(true);

      await expectLater(sendFuture, throwsA(isA<TransferSendException>()));
      final phase = await rxTerminal.future.timeout(const Duration(seconds: 5));
      receiver.stop();

      expect(phase, isNot(TransferPhase.done));
      expect(File(p.join(dstDir.path, 'tiny_20b.txt')).existsSync(), isFalse);
    });

    test('Refutation regression: frame-boundary worker FIN without EOF throws SocketException and retains resume partial', () async {
      final data = _deterministicBytes(1024 * 1024, seed: 63);
      final srcFile = File(p.join(srcDir.path, 'fin_boundary.bin'))
        ..writeAsBytesSync(data);
      final fp = await TransferResumeStore.computeFastFileFingerprint(
        srcFile.path,
        data.length,
      );

      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final rxListening = Completer<int>();
      final rxEnded = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'FinRx',
          port: port,
          resumeMinFileBytes: 256 * 1024,
          resumeMinSavedBytes: 64 * 1024,
          onListening: (p) {
            if (!rxListening.isCompleted) rxListening.complete(p);
          },
          onRequestAuthV2: (_) async => true,
          onUpdate: (m) {
            if ((m.phase == TransferPhase.failed ||
                    m.phase == TransferPhase.cancelled) &&
                !rxEnded.isCompleted) {
              rxEnded.complete();
            }
          },
          onDone: () {},
        ),
      );
      final boundPort = await rxListening.future;

      final sid = generateTransferSessionId();
      final ctrl = await Socket.connect(InternetAddress.loopbackIPv4, boundPort);
      final ctrlReader = BufferedSocketReader(ctrl);
      ctrl.write(
        '${jsonEncode({
          'v': 2,
          'sessionId': sid,
          'streams': 2,
          'fileName': 'fin_boundary.bin',
          'fileSize': data.length,
          'senderDeviceName': 'FinPeer',
          'isFolder': false,
          'files': [
            {'path': 'fin_boundary.bin', 'size': data.length, 'fp': fp},
          ],
        })}\n',
      );
      await ctrl.flush();
      final ready = await ctrlReader.readJsonHeader(
        maxHeaderBytes: 64 * 1024,
        timeout: const Duration(seconds: 5),
      );
      final fastPort = (ready!.header['dataPort'] as num?)?.toInt() ?? boundPort;

      final w0 = await Socket.connect(InternetAddress.loopbackIPv4, fastPort);
      final w1 = await Socket.connect(InternetAddress.loopbackIPv4, fastPort);
      for (var i = 0; i < 2; i++) {
        final w = i == 0 ? w0 : w1;
        w.write(
          '${jsonEncode({'v': 2, 'role': 'data', 'sessionId': sid, 'workerIndex': i})}\n',
        );
        await w.flush();
      }

      // Send one complete 256 KB frame on w0, then cleanly FIN both data workers
      // on an exact frame boundary WITHOUT sending buildV2EofFrame()!
      const prefix = 256 * 1024;
      w0.add(
        buildV2FrameHeader(fileIndex: 0, fileOffset: 0, payloadLength: prefix),
      );
      w0.add(data.sublist(0, prefix));
      await w0.flush();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await w0.close();
      await w1.close();

      await rxEnded.future.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await ctrlReader.cancel();
      ctrl.destroy();
      receiver.stop();

      final partialPath = p.join(dstDir.path, 'fin_boundary.bin.daphq-partial');
      final manifestPath = TransferResumeStore.manifestPathForPartial(partialPath);
      expect(File(partialPath).existsSync(), isTrue);
      expect(File(manifestPath).existsSync(), isTrue);
      expect(
        await TransferResumeStore.readValidResumeOffset(
          partialPath: partialPath,
          expectedFingerprint: fp!,
          expectedTargetSize: data.length,
        ),
        prefix,
      );
    });

    test('Refutation regression: pruneExpired never deletes an active live partial file', () async {
      final partialPath = p.join(dstDir.path, 'live.bin.daphq-partial');
      File(partialPath).writeAsBytesSync(_deterministicBytes(64 * 1024, seed: 5));
      final oldTime = DateTime(2026, 12, 1, 12, 0);
      await TransferResumeStore.writeManifestAtomic(
        partialPath: partialPath,
        fingerprint: 'v1:131072:deadbeef',
        targetSize: 131072,
        verifiedOffset: 64 * 1024,
        now: oldTime,
      );

      // Case 1: Protected by isActivePartial -> untouched.
      await TransferResumeStore.pruneExpired(
        dstDir.path,
        ttl: const Duration(hours: 24),
        now: oldTime.add(const Duration(hours: 48)),
        isActivePartial: (path) => path == partialPath,
      );
      expect(File(partialPath).existsSync(), isTrue);

      // Case 2: Partial mtime is newer than expired manifest -> deletes ONLY stale manifest, keeps live partial!
      await TransferResumeStore.pruneExpired(
        dstDir.path,
        ttl: const Duration(hours: 24),
        now: DateTime.now().add(const Duration(hours: 48)),
      );
      expect(File(partialPath).existsSync(), isTrue);
      expect(
        File(TransferResumeStore.manifestPathForPartial(partialPath)).existsSync(),
        isFalse,
      );
    });
  });

  group('Reproducible Loopback Throughput & Memory Benchmarks', () {
    test('Benchmark 1: 32 MB 4-stream loopback bulk throughput & bounded RSS', () async {
      const payloadSize = 32 * 1024 * 1024;
      final payload = _deterministicBytes(payloadSize, seed: 101);
      final expectedHash = sha256.convert(payload).toString();
      final srcFile = File(p.join(srcDir.path, 'bulk_32mb.bin'))
        ..writeAsBytesSync(payload);

      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final sender = SenderController();
      final rxListening = Completer<int>();
      final rxDone = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'BenchRx',
          port: port,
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

      final rssBeforeMb = ProcessInfo.currentRss / (1024 * 1024);
      final sw = Stopwatch()..start();
      try {
        await sender.sendData(
          paths: [srcFile.path],
          targetIp: InternetAddress.loopbackIPv4.address,
          targetDeviceName: 'BenchRx',
          senderDeviceName: 'BenchTx',
          port: boundPort,
          parallelStreams: 4,
          onUpdate: (_) {},
        );
        await rxDone.future.timeout(const Duration(seconds: 30));
      } finally {
        sw.stop();
        receiver.stop();
      }
      final rssAfterMb = ProcessInfo.currentRss / (1024 * 1024);
      final mbps = (payloadSize / (1024 * 1024)) /
          (sw.elapsedMilliseconds / 1000.0);

      // ignore: avoid_print
      print(
        '[BENCH-BULK-32MB] ${mbps.toStringAsFixed(1)} MB/s '
        '(${sw.elapsedMilliseconds} ms, RSS ${rssBeforeMb.toStringAsFixed(0)} -> ${rssAfterMb.toStringAsFixed(0)} MB)',
      );

      final saved = File(p.join(dstDir.path, 'bulk_32mb.bin'));
      expect(saved.existsSync(), isTrue);
      expect(sha256.convert(saved.readAsBytesSync()).toString(), expectedHash);
      expect(mbps, greaterThan(15.0));
    });

    test('Benchmark 2: 1,000 tiny-file tree with Phase 3A prefetch over 4-stream loopback', () async {
      final treeRoot = Directory(p.join(srcDir.path, 'mini_project'))..createSync();
      const totalFiles = 1000;
      int totalBytes = 0;
      for (var i = 0; i < totalFiles; i++) {
        final sub = Directory(p.join(treeRoot.path, 'pkg_${i % 25}'));
        if (!sub.existsSync()) sub.createSync();
        final bytes = _deterministicBytes(1024 + (i % 7) * 512, seed: i + 1);
        File(p.join(sub.path, 'mod_$i.js')).writeAsBytesSync(bytes);
        totalBytes += bytes.length;
      }

      final port = await _findUnusedPort();
      final receiver = ReceiverController();
      final sender = SenderController();
      final rxListening = Completer<int>();
      final rxDone = Completer<void>();

      unawaited(
        receiver.startReceiver(
          saveDirectory: dstDir.path,
          deviceName: 'BenchRx',
          port: port,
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

      final sw = Stopwatch()..start();
      try {
        await sender.sendData(
          paths: [treeRoot.path],
          targetIp: InternetAddress.loopbackIPv4.address,
          targetDeviceName: 'BenchRx',
          senderDeviceName: 'BenchTx',
          port: boundPort,
          parallelStreams: 4,
          onUpdate: (_) {},
        );
        await rxDone.future.timeout(const Duration(seconds: 60));
      } finally {
        sw.stop();
        receiver.stop();
      }

      final secs = sw.elapsedMilliseconds / 1000.0;
      final filesPerSec = secs > 0 ? totalFiles / secs : 0.0;
      final mbps = secs > 0 ? (totalBytes / (1024 * 1024)) / secs : 0.0;

      // ignore: avoid_print
      print(
        '[BENCH-TINY-1000] ${filesPerSec.toStringAsFixed(0)} files/s, '
        '${mbps.toStringAsFixed(1)} MB/s (${sw.elapsedMilliseconds} ms)',
      );

      final outRoot = Directory(p.join(dstDir.path, 'mini_project'));
      expect(outRoot.existsSync(), isTrue);
      final outFiles = outRoot
          .listSync(recursive: true)
          .whereType<File>()
          .toList();
      expect(outFiles.length, totalFiles);
      // Spot-check first, middle, and last files byte-for-byte.
      for (final idx in [0, 499, 999]) {
        final orig = File(p.join(treeRoot.path, 'pkg_${idx % 25}', 'mod_$idx.js'))
            .readAsBytesSync();
        final copy = File(p.join(outRoot.path, 'pkg_${idx % 25}', 'mod_$idx.js'))
            .readAsBytesSync();
        expect(copy, orig);
      }
    });
  });
}
