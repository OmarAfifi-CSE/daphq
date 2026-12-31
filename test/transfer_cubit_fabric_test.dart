import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:daphq/protocol/receiver_controller.dart';
import 'package:daphq/protocol/sender_controller.dart';
import 'package:daphq/protocol/transfer_resume_store.dart';
import 'package:daphq/protocol/transfer_protocol.dart';
import 'package:daphq/cubits/transfer_cubit.dart';
import 'package:daphq/cubits/transfer_state.dart';
import 'package:daphq/fabric/ble_beacon_codec.dart';
import 'package:daphq/fabric/direct_native_bridge.dart';
import 'package:daphq/fabric/peer_models.dart';
import 'package:daphq/fabric/peer_registry.dart';
import 'package:daphq/fabric/smart_link_evaluator.dart';
import 'package:daphq/models/transfer_model.dart';
import 'package:daphq/security/device_identity_service.dart';
import 'package:daphq/security/trusted_devices_service.dart';
import 'package:daphq/services/discovery_service.dart';
import 'package:daphq/services/history_service.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeDirectNativeBridge extends DirectNativeBridge {
  final StreamController<DirectFabricEvent> controller =
      StreamController<DirectFabricEvent>.broadcast();

  LocalRadioCapabilities capabilities = const LocalRadioCapabilities(
    hasWifi: true,
    hasBle: true,
    canHostDirect5g: true,
    localPlatform: PeerPlatform.android,
  );
  bool bleDiscoveryStarted = false;
  bool stopDirectCalled = false;
  bool? lastPrefer5Ghz;
  String? lastStableTag;
  bool? lastAllow24GhzFallback;
  int startDirectHostCalls = 0;
  int connectClientCalls = 0;
  Future<DirectHostInfo?> Function()? onStartDirectHost;
  final List<bool> powerLockCalls = <bool>[];
  DirectHostInfo? hostToReturn = const DirectHostInfo(
    ssid: 'DIRECT-DQ-TEST',
    psk: 'secret1234',
    hostIp: '192.168.49.1',
    frequencyMhz: 5180,
  );
  DirectClientConnection? clientToReturn = const DirectClientConnection(
    localIp: '192.168.49.2',
    gatewayIp: '192.168.49.1',
  );
  final List<Map<String, dynamic>> gattExchanges = [];
  Map<String, dynamic>? gattResponse;
  List<String> hostClientsToReturn = const <String>[];
  List<String>? sharedEventOrderLog;
  Uint8List? lastBeaconPayload;

  @override
  Stream<DirectFabricEvent> get events => controller.stream;

  @override
  Future<LocalRadioCapabilities> getCapabilities() async => capabilities;

  @override
  Future<bool> startBleDiscovery({
    required Uint8List beaconPayload,
    required String peerId,
    required String peerName,
    required String fingerprint,
  }) async {
    bleDiscoveryStarted = true;
    lastBeaconPayload = beaconPayload;
    return true;
  }

  @override
  Future<void> stopBleDiscovery() async {
    bleDiscoveryStarted = false;
  }

  @override
  Future<DirectHostInfo?> startDirectHost({
    bool prefer5Ghz = true,
    String? stableTag,
    bool allow24GhzFallback = true,
  }) async {
    startDirectHostCalls++;
    lastPrefer5Ghz = prefer5Ghz;
    lastStableTag = stableTag;
    lastAllow24GhzFallback = allow24GhzFallback;
    if (onStartDirectHost != null) {
      return onStartDirectHost!();
    }
    return hostToReturn;
  }

  @override
  Future<DirectClientConnection?> connectDirectClient({
    required String ssid,
    required String psk,
    int? frequencyMhz,
    String? expectedGatewayIp,
  }) async {
    connectClientCalls++;
    return clientToReturn;
  }

  @override
  Future<Map<String, dynamic>?> exchangeGattLink({
    required String bleAddress,
    required Map<String, dynamic> payload,
  }) async {
    gattExchanges.add({'bleAddress': bleAddress, 'payload': payload});
    return gattResponse;
  }

  @override
  Future<List<String>> getDirectHostClients() async => hostClientsToReturn;

  Future<void> Function()? onStopDirectSession;

  @override
  Future<void> stopDirectSession() async {
    stopDirectCalled = true;
    sharedEventOrderLog?.add('stopDirectSession');
    if (onStopDirectSession != null) {
      await onStopDirectSession!();
    }
  }

  @override
  Future<void> setTransferPowerLock(bool enabled) async {
    powerLockCalls.add(enabled);
  }

  void dispose() {
    controller.close();
  }
}

class _FakeSenderController extends SenderController {
  String? lastTargetIp;
  int? lastPort;
  bool? lastUseTls;
  int? lastParallelStreams;
  bool? lastListenReverse;
  String? lastExpectedFingerprint;
  String? Function()? lastExpectedFingerprintProvider;
  int? Function()? lastDirectFrequencyProvider;
  int? lastObservedDirectFrequency;
  String? lastReverseAuthToken;
  int callCount = 0;
  int cancelCount = 0;
  Object? lastReverseSetupError;
  void Function(Object error)? onFailReverseSetup;
  bool triggerReverseListeningOnCustomSend = false;
  Future<void> Function(int callIndex)? onSend;
  Future<void> Function(int callIndex, Function(TransferModel) onUpdate)?
      onSendWithUpdate;

  @override
  Future<void> sendData({
    required List<String> paths,
    required String targetIp,
    required String targetDeviceName,
    required String senderDeviceName,
    required Function(TransferModel) onUpdate,
    int port = 62004,
    bool useTls = false,
    String? expectedPeerFingerprint,
    String? Function()? expectedPeerFingerprintProvider,
    DeviceIdentity? localIdentity,
    int parallelStreams = 1,
    bool adaptiveStreamScaling = false,
    int resumeMinFileBytes = daphqResumeMinFileBytes,
    bool listenForReverseReceiver = false,
    String? reverseAuthToken,
    Duration reverseConnectTimeout = const Duration(seconds: 30),
    void Function(int boundPort)? onReverseListening,
    int? Function()? directFrequencyProvider,
    Future<int?> Function()? resolveDirectFrequency,
    bool Function()? isPrivateDirectLinkProvider,
    void Function(int frequencyMhz)? onPeerReportedFrequency,
    Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
    Duration flushTimeout = const Duration(seconds: 60),
    bool useBackgroundIsolate = true,
  }) async {
    final idx = ++callCount;
    lastTargetIp = targetIp;
    lastPort = port;
    lastUseTls = useTls;
    lastParallelStreams = parallelStreams;
    lastListenReverse = listenForReverseReceiver;
    lastExpectedFingerprint = expectedPeerFingerprint;
    lastExpectedFingerprintProvider = expectedPeerFingerprintProvider;
    lastDirectFrequencyProvider = directFrequencyProvider;
    lastObservedDirectFrequency = directFrequencyProvider?.call();
    lastReverseAuthToken = reverseAuthToken;

    if (onSendWithUpdate != null) {
      if (listenForReverseReceiver && triggerReverseListeningOnCustomSend) {
        onReverseListening?.call(45678);
      }
      await onSendWithUpdate!(idx, onUpdate);
      return;
    }

    if (onSend != null) {
      await onSend!(idx);
      return;
    }

    if (listenForReverseReceiver) {
      onReverseListening?.call(45678);
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    onUpdate(
      TransferModel(
        status: 'Transfer Complete',
        progress: 1.0,
        phase: TransferPhase.done,
      ),
    );
  }

  @override
  void failReverseSetup(
    Object error, [
    StackTrace? stackTrace,
    int? expectedTransferSeq,
  ]) {
    lastReverseSetupError = error;
    onFailReverseSetup?.call(error);
    super.failReverseSetup(error, stackTrace, expectedTransferSeq);
  }

  @override
  void cancel({String? reason}) {
    cancelCount++;
    super.cancel(reason: reason);
  }
}

class _FakeReceiverController extends ReceiverController {
  SecurityContext? lastTlsContext;
  Future<bool> Function(TransferAuthRequest request)? capturedAuthV2;
  Future<Map<String, dynamic>> Function(DirectControlRequest request)?
      capturedDirectControl;
  Function(TransferModel)? capturedOnUpdate;
  void Function()? capturedOnDone;
  void Function(int boundPort)? capturedOnListening;
  void Function(int frequencyMhz)? capturedOnPeerReportedFrequency;
  final List<Map<String, dynamic>> reverseCalls = [];
  bool cancelActiveCalled = false;
  String? cancelActiveReason;
  bool? fakeIsActiveTransferCancelled;
  bool? fakeActiveTransferIsPrivateDirect;
  Future<void> Function()? onWaitForPendingRejection;

  @override
  bool get isActiveTransferCancelled =>
      fakeIsActiveTransferCancelled ?? super.isActiveTransferCancelled;

  @override
  bool? get activeTransferIsPrivateDirect =>
      fakeActiveTransferIsPrivateDirect ?? super.activeTransferIsPrivateDirect;
  Future<void> Function()? onWaitForPendingFinalAck;
  List<String>? sharedEventOrderLog;

  int? Function()? capturedDirectFrequencyProvider;
  bool Function(String peerIp)? capturedIsPrivateDirectLinkForPeer;
  Future<void>? lastReverseAbortSignal;
  bool Function()? lastReverseIsAborted;

  @override
  Future<void> startReceiver({
    required String saveDirectory,
    required String deviceName,
    required Function(TransferModel) onUpdate,
    Future<bool> Function(
      String senderIp,
      String senderDeviceName,
      int fileCount,
      double totalSizeMB,
    )?
    onRequestAuth,
    required void Function() onDone,
    void Function()? onAuthDismissed,
    int port = 62004,
    void Function(int boundPort)? onListening,
    Future<int?> Function()? freeBytesProvider,
    SecurityContext? tlsContext,
    DeviceIdentity? localIdentity,
    Future<bool> Function(TransferAuthRequest request)? onRequestAuthV2,
    Future<Map<String, dynamic>> Function(DirectControlRequest request)?
        onDirectControlRequest,
    int? Function()? directFrequencyProvider,
    Future<int?> Function()? resolveDirectFrequency,
    bool Function()? isPrivateDirectLinkProvider,
    bool Function(String peerIp)? isPrivateDirectLinkForPeer,
    void Function(int frequencyMhz)? onPeerReportedFrequency,
    bool Function()? isBusyProvider,
    int maxParallelStreams = 4,
    int resumeMinFileBytes = daphqResumeMinFileBytes,
    int resumeMinSavedBytes = daphqResumeMinSavedBytes,
    Duration resumeTtl = daphqResumeDefaultTtl,
    bool useBackgroundIsolate = true,
  }) async {
    lastTlsContext = tlsContext;
    capturedOnUpdate = onUpdate;
    capturedAuthV2 = onRequestAuthV2;
    capturedDirectControl = onDirectControlRequest;
    capturedOnDone = onDone;
    capturedOnListening = onListening;
    capturedOnPeerReportedFrequency = onPeerReportedFrequency;
    capturedDirectFrequencyProvider = directFrequencyProvider;
    capturedIsPrivateDirectLinkForPeer = isPrivateDirectLinkForPeer;
  }

  @override
  Future<void> acceptReverseTransfer({
    required String senderIp,
    required int port,
    required String saveDirectory,
    required String deviceName,
    required Function(TransferModel) onUpdate,
    Future<bool> Function(
      String senderIp,
      String senderDeviceName,
      int fileCount,
      double totalSizeMB,
    )?
    onRequestAuth,
    Future<bool> Function(TransferAuthRequest request)? onRequestAuthV2,
    void Function()? onAuthDismissed,
    bool useTls = false,
    String? expectedSenderFingerprint,
    String? reverseAuthToken,
    DeviceIdentity? localIdentity,
    Future<int?> Function()? freeBytesProvider,
    int? directFrequencyMhz,
    bool isPrivateDirectLink = false,
    void Function(int frequencyMhz)? onPeerReportedFrequency,
    bool Function()? isAborted,
    Future<void>? abortSignal,
    bool Function()? isBusyProvider,
    int maxParallelStreams = 4,
    int resumeMinFileBytes = daphqResumeMinFileBytes,
    int resumeMinSavedBytes = daphqResumeMinSavedBytes,
    Duration resumeTtl = daphqResumeDefaultTtl,
    bool useBackgroundIsolate = true,
    void Function()? onDone,
  }) async {
    capturedOnUpdate = onUpdate;
    capturedOnPeerReportedFrequency = onPeerReportedFrequency;
    lastReverseIsAborted = isAborted;
    lastReverseAbortSignal = abortSignal;
    reverseCalls.add({
      'senderIp': senderIp,
      'port': port,
      'useTls': useTls,
      'expectedSenderFingerprint': expectedSenderFingerprint,
      'reverseAuthToken': reverseAuthToken,
      'directFrequencyMhz': directFrequencyMhz,
    });
  }

  @override
  void cancelActiveTransfer({String? reason}) {
    cancelActiveCalled = true;
    cancelActiveReason = reason;
    sharedEventOrderLog?.add('cancelActiveTransfer');
  }

  @override
  Future<void> waitForPendingRejection() async {
    sharedEventOrderLog?.add('waitForPendingRejection_start');
    if (onWaitForPendingRejection != null) {
      await onWaitForPendingRejection!();
    }
    sharedEventOrderLog?.add('waitForPendingRejection_end');
  }

  @override
  Future<void> waitForPendingFinalAck() async {
    sharedEventOrderLog?.add('waitForPendingFinalAck_start');
    if (onWaitForPendingFinalAck != null) {
      await onWaitForPendingFinalAck!();
    }
    sharedEventOrderLog?.add('waitForPendingFinalAck_end');
  }

  @override
  void stop({String? reason}) {}
}

void main() {
  late Directory tempDir;
  late DeviceIdentityService identityService;
  late TrustedDevicesService trustedService;
  late _FakeDirectNativeBridge fakeBridge;
  late _FakeSenderController fakeSender;
  late _FakeReceiverController fakeReceiver;
  late PeerRegistry registry;
  late DiscoveryService discovery;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('daphq_cubit_fabric_');
    HistoryService.directoryProvider = () async => tempDir;
    identityService = DeviceIdentityService(directoryProvider: () async => tempDir);
    trustedService = TrustedDevicesService(directoryProvider: () async => tempDir);
    fakeBridge = _FakeDirectNativeBridge();
    fakeSender = _FakeSenderController();
    fakeReceiver = _FakeReceiverController();
    registry = PeerRegistry();
    discovery = DiscoveryService();
  });

  tearDown(() async {
    HistoryService.directoryProvider = null;
    fakeBridge.dispose();
    registry.dispose();
    discovery.dispose();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  TransferCubit buildCubit({
    DirectControlSenderFn? directControlSender,
    HostedClientProberFn? hostedClientProber,
    Duration existingClientProbeGrace = const Duration(seconds: 3),
  }) {
    return TransferCubit(
      sender: fakeSender,
      receiver: fakeReceiver,
      discoveryService: discovery,
      identityService: identityService,
      trustedDevicesService: trustedService,
      directBridge: fakeBridge,
      peerRegistry: registry,
      directControlSender: directControlSender,
      hostedClientProber: hostedClientProber,
      existingClientProbeGrace: existingClientProbeGrace,
      autoStart: false,
    );
  }

  test('initializeFabric loads identity, trusted devices, and ingests BLE beacons', () async {
    final cubit = buildCubit();
    addTearDown(cubit.close);

    await cubit.initializeFabric(deviceName: 'Pixel 9');

    expect(cubit.state.localPeerId, isNotNull);
    expect(cubit.state.localFingerprint, hasLength(64));
    expect(fakeBridge.bleDiscoveryStarted, isTrue);

    final remoteFp = List.filled(64, 'a').join();
    final payload = BleBeaconCodec.encode(
      BleBeaconPayload(
        peerId: 'deadbeef01020304',
        fingerprintPrefix: remoteFp.substring(0, 16),
        transferPort: 62004,
        caps: const PeerCapabilities(
          directClientCapable: true,
          tlsSupported: true,
          multiStreamSupported: true,
          platform: PeerPlatform.windows,
        ),
      ),
    );
    fakeBridge.controller.add(
      DirectBleBeaconEvent(
        bleAddress: 'AA:BB:CC:DD:EE:FF',
        deviceName: 'WinBox',
        rssi: -45,
        payloadBytes: payload,
        decodedPayload: BleBeaconCodec.decode(payload),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(cubit.state.unifiedPeers.length, 1);
    expect(cubit.state.unifiedPeers.first.name, 'WinBox');
    expect(cubit.state.discoveredDevices.first.ip, 'ble:AA:BB:CC:DD:EE:FF');
  });

  test('trusted peer auto-accepts while fingerprint mismatch warns and prompts', () async {
    const remotePeerId = '0011223344556677';
    final expectedFp = List.filled(64, 'b').join();
    final mismatchedFp = List.filled(64, 'c').join();
    await trustedService.trustDevice(
      peerId: remotePeerId,
      displayName: 'Work PC',
      certFingerprint: expectedFp,
      platform: 'windows',
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'Phone');
    await cubit.startReceiver();

    final authHandler = fakeReceiver.capturedAuthV2!;
    expect(fakeReceiver.lastTlsContext, isNotNull);

    final trustedResult = await authHandler(
      TransferAuthRequest(
        senderIp: '192.168.1.50',
        senderDeviceName: 'Work PC',
        fileCount: 2,
        totalSizeMB: 12.0,
        senderPeerId: remotePeerId,
        senderFingerprint: expectedFp,
        isTls: true,
        isIdentityVerified: true,
      ),
    );
    expect(trustedResult, isTrue);
    expect(cubit.state.authRequest, isNull);

    // Spoofed/unverified sender claiming trusted peerId+fingerprint MUST NOT auto-accept
    final spoofFuture = authHandler(
      TransferAuthRequest(
        senderIp: '192.168.1.88',
        senderDeviceName: 'Work PC',
        fileCount: 1,
        totalSizeMB: 1.0,
        senderPeerId: remotePeerId,
        senderFingerprint: expectedFp,
        isTls: true,
        isIdentityVerified: false,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(cubit.state.authRequest, isNotNull);
    expect(cubit.state.authRequest!.isTrustedPeer, isFalse);
    cubit.resolveAuth(false);
    expect(await spoofFuture, isFalse);

    final mismatchFuture = authHandler(
      TransferAuthRequest(
        senderIp: '192.168.1.99',
        senderDeviceName: 'Work PC',
        fileCount: 1,
        totalSizeMB: 5.0,
        senderPeerId: remotePeerId,
        senderFingerprint: mismatchedFp,
        isTls: true,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(cubit.state.authRequest, isNotNull);
    expect(cubit.state.authRequest!.isFingerprintMismatch, isTrue);
    expect(cubit.state.authRequest!.isTls, isTrue);

    cubit.resolveAuth(false);
    expect(await mismatchFuture, isFalse);
  });

  test('resolveAuth with trustPeer and revokeTrustedDevice update trustedDevices & UnifiedPeers', () async {
    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'Laptop');
    await cubit.startReceiver();

    final peerFp = List.filled(64, 'e').join();
    registry.upsertBleBeacon(
      BleBeaconPayload(
        peerId: 'ffeeddccbbaa9988',
        fingerprintPrefix: peerFp.substring(0, 16),
        transferPort: 62004,
        caps: const PeerCapabilities(
          tlsSupported: true,
          multiStreamSupported: true,
          platform: PeerPlatform.android,
        ),
      ),
      bleAddress: 'AA:BB:CC:DD:EE:99',
      deviceName: 'Office Phone',
    );

    final authFuture = fakeReceiver.capturedAuthV2!(
      TransferAuthRequest(
        senderIp: '192.168.1.77',
        senderDeviceName: 'Office Phone',
        fileCount: 1,
        totalSizeMB: 4.0,
        senderPeerId: 'ffeeddccbbaa9988',
        senderFingerprint: peerFp,
        isTls: true,
        isIdentityVerified: true,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await cubit.resolveAuth(true, trustPeer: true);
    expect(await authFuture, isTrue);

    expect(cubit.state.trustedDevices.length, 1);
    expect(cubit.state.unifiedPeers.first.isTrusted, isTrue);

    await cubit.revokeTrustedDevice('ffeeddccbbaa9988');
    expect(cubit.state.trustedDevices, isEmpty);
    expect(cubit.state.unifiedPeers.first.isTrusted, isFalse);
  });

  test('sendToPeer escalates BLE-only peer to Direct 5GHz Link + Reverse-Connect', () async {
    final sampleFile = File('${tempDir.path}/sample.txt');
    await sampleFile.writeAsString('hello direct fabric');

    final cubit = buildCubit();
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'Pixel 9');

    final remoteFp = List.filled(64, 'd').join();
    fakeBridge.gattResponse = {
      'ok': true,
      'peerId': '1122334455667788',
      'fp': remoteFp,
    };

    final blePeer = UnifiedPeer(
      peerId: '1122334455667788',
      name: 'Surface Laptop',
      platform: PeerPlatform.windows,
      bleAddress: '11:22:33:44:55:66',
      fingerprintPrefix: remoteFp.substring(0, 16),
      caps: const PeerCapabilities(
        directClientCapable: true,
        tlsSupported: true,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenBle: DateTime.now(),
    );

    await cubit.sendToPeer(blePeer, paths: [sampleFile.path]);

    expect(fakeBridge.gattExchanges.length, 1);
    final sentPayload =
        fakeBridge.gattExchanges.first['payload'] as Map<String, dynamic>;
    expect(sentPayload['action'], 'joinHost');
    expect(sentPayload['ssid'], 'DIRECT-DQ-TEST');
    expect(sentPayload['port'], 45678);
    expect(sentPayload['reverseConnect'], isTrue);
    expect(fakeSender.lastUseTls, isTrue);
    expect(fakeSender.lastParallelStreams, 4);
    expect(fakeSender.lastListenReverse, isTrue);
    expect(fakeBridge.stopDirectCalled, isTrue);
  });

  test('cancelSending followed immediately by new send does not let stale error clobber active transfer', () async {
    final sampleFile = File('${tempDir.path}/race.txt');
    await sampleFile.writeAsString('race-check');

    final cubit = buildCubit();
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'SenderBox');

    final firstGate = Completer<void>();
    final secondGate = Completer<void>();
    fakeSender.onSend = (idx) async {
      if (idx == 1) {
        await firstGate.future;
        throw const TransferSendException('Transfer Cancelled', TransferPhase.cancelled);
      }
      await secondGate.future;
    };

    final lanPeer = UnifiedPeer(
      peerId: 'aaaa222233334444',
      name: 'PeerLan',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.70',
      certFingerprint: List.filled(64, 'f').join(),
      caps: const PeerCapabilities(
        tlsSupported: true,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    final f1 = cubit.sendToPeer(lanPeer, paths: [sampleFile.path]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(cubit.state.isTransferring, isTrue);

    cubit.cancelSending();
    expect(cubit.state.isTransferring, isFalse);

    final f2 = cubit.sendToPeer(lanPeer, paths: [sampleFile.path]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(cubit.state.isTransferring, isTrue);

    // Now release the stale first send's error AFTER second transfer is active
    firstGate.completeError(
      const TransferSendException('Transfer Cancelled', TransferPhase.cancelled),
    );
    await f1;
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Second transfer must STILL be marked active (never clobbered by stale token)
    expect(cubit.state.isTransferring, isTrue);

    secondGate.complete();
    await f2;
    expect(cubit.state.isTransferring, isFalse);
  });

  test('direct hostReady resolves via matching requestId even if BLE RPA rotated', () async {
    final sampleFile = File('${tempDir.path}/rpa.txt');
    await sampleFile.writeAsString('rpa-ok');

    final remoteFp = List.filled(64, '7').join();
    fakeBridge.gattResponse = {'ok': true, 'fp': remoteFp};
    fakeBridge.hostToReturn = null;
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: true,
      canHostDirect5g: false,
      localPlatform: PeerPlatform.windows,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'WinSender');

    final blePeer = UnifiedPeer(
      peerId: '9988776655443322',
      name: 'AndroidRx',
      platform: PeerPlatform.android,
      bleAddress: 'AA:BB:CC:00:11:22',
      fingerprintPrefix: remoteFp.substring(0, 16),
      caps: const PeerCapabilities(
        direct5gHostCapable: true,
        directClientCapable: true,
        tlsSupported: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenBle: DateTime.now(),
    );

    final sendFuture = cubit.sendToPeer(blePeer, paths: [sampleFile.path]);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final reqId =
        (fakeBridge.gattExchanges.first['payload'] as Map<String, dynamic>)['requestId']
            as String;
    fakeBridge.controller.add(
      DirectGattLinkRequestEvent(
        requestId: reqId,
        peerId: 'rotated-different-peer-or-rpa',
        peerName: 'AndroidRx',
        action: 'hostReady',
        ssid: 'DIRECT-DQ-RPA',
        psk: 'pass1234',
        hostIp: '192.168.49.1',
        port: 62004,
        peerFingerprint: remoteFp,
      ),
    );

    await sendFuture;
    expect(fakeSender.lastTargetIp, '192.168.49.1');
    expect(fakeSender.lastUseTls, isTrue);
    expect(fakeBridge.stopDirectCalled, isTrue);
  });

  test('DirectGattLinkRequestEvent preserves optional sourceBleAddress from native event', () {
    final evt = DirectNativeBridge.parseEvent({
      'type': 'gattLinkRequest',
      'requestId': 'req-1',
      'peerId': 'peer-1',
      'peerName': 'WinSender',
      'action': 'startHost',
      'port': 62004,
      'sourceBleAddress': 'AA:BB:CC:11:22:33',
    });
    expect(evt, isA<DirectGattLinkRequestEvent>());
    final req = evt! as DirectGattLinkRequestEvent;
    expect(req.sourceBleAddress, 'AA:BB:CC:11:22:33');
    expect(req.action, 'startHost');
  });

  test('incoming startHostAndWait uses sourceBleAddress fallback and stops direct GO when transfer finishes', () async {
    fakeBridge.gattResponse = {'ok': true};
    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'AndroidRx');

    // Note: sender was NOT previously in peerRegistry, so only sourceBleAddress is known.
    fakeBridge.controller.add(
      const DirectGattLinkRequestEvent(
        requestId: 'req-host-1',
        peerId: 'unseen-win-peer',
        peerName: 'WinSender',
        action: 'startHostAndWait',
        port: 62004,
        sourceBleAddress: 'DD:EE:FF:00:11:22',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(fakeBridge.gattExchanges, hasLength(1));
    expect(fakeBridge.gattExchanges.first['bleAddress'], 'DD:EE:FF:00:11:22');
    expect(
      (fakeBridge.gattExchanges.first['payload'] as Map<String, dynamic>)['action'],
      'hostReady',
    );
    expect(fakeBridge.stopDirectCalled, isFalse);

    // Completing the incoming transfer tears down the hosted Direct GO group.
    fakeReceiver.capturedOnDone?.call();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(fakeBridge.stopDirectCalled, isTrue);
  });

  test('incoming startHostAndWait stops direct GO immediately when hostReady GATT reply fails', () async {
    fakeBridge.gattResponse = null;
    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'AndroidRx');

    fakeBridge.controller.add(
      const DirectGattLinkRequestEvent(
        requestId: 'req-host-fail',
        peerId: 'unseen-win-peer',
        peerName: 'WinSender',
        action: 'startHostAndWait',
        port: 62004,
        sourceBleAddress: '11:22:33:44:55:66',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(fakeBridge.stopDirectCalled, isTrue);
  });

  test('always-on receiver completing Direct transfer tears down hosted GO without stopping receiver', () async {
    fakeBridge.gattResponse = {'ok': true};
    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'AndroidRx');

    fakeBridge.controller.add(
      const DirectGattLinkRequestEvent(
        requestId: 'req-host-keepalive',
        peerId: 'win-sender-peer',
        peerName: 'WinSender',
        action: 'startHostAndWait',
        port: 62004,
        sourceBleAddress: 'AA:11:22:33:44:55',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(cubit.state.isReceiving, isTrue);
    expect(fakeBridge.stopDirectCalled, isFalse);

    // Simulate incoming transfer becoming active and finishing while server keeps listening
    fakeReceiver.capturedOnUpdate?.call(
      TransferModel(
        status: 'Receiving...',
        fileName: 'clip.mp4',
        totalSize: 1.0,
        transferred: 0.5,
        progress: 0.5,
        phase: TransferPhase.receiving,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(cubit.state.isReceivingActive, isTrue);

    fakeReceiver.capturedOnUpdate?.call(
      TransferModel(
        status: 'Transfer Complete',
        fileName: 'clip.mp4',
        totalSize: 1.0,
        transferred: 1.0,
        progress: 1.0,
        phase: TransferPhase.done,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(fakeBridge.stopDirectCalled, isTrue);
    expect(cubit.state.isReceiving, isTrue);
    expect(cubit.state.isReceivingActive, isFalse);
  });

  test('unsolicited joinHost is ignored while another transfer is active', () async {
    final sampleFile = File('${tempDir.path}/busy_send.txt');
    await sampleFile.writeAsString('busy-send');
    final sendGate = Completer<void>();
    fakeSender.onSend = (_) => sendGate.future;

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'LocalPhone');

    final peer = UnifiedPeer(
      peerId: 'lan-busy-peer',
      name: 'PeerLAN',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.50',
      caps: const PeerCapabilities(
        tlsSupported: true,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    final f = cubit.sendToPeer(peer, paths: [sampleFile.path]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(cubit.state.isTransferring, isTrue);

    fakeBridge.controller.add(
      const DirectGattLinkRequestEvent(
        requestId: 'req-unsolicited',
        peerId: 'rogue-peer',
        peerName: 'Rogue',
        action: 'joinHost',
        ssid: 'DIRECT-DQ-ROGUE',
        psk: 'pass1234',
        hostIp: '192.168.49.1',
        port: 62004,
        useReverseConnect: true,
        reverseToken: 'rogue-tok',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(fakeReceiver.reverseCalls, isEmpty);

    sendGate.complete();
    await f;
  });

  test('cancelSending during direct hostReady wait aborts direct session and skips SenderController.sendData', () async {
    final sampleFile = File('${tempDir.path}/cancel_direct.txt');
    await sampleFile.writeAsString('cancel-me');

    final remoteFp = List.filled(64, '5').join();
    fakeBridge.gattResponse = {'ok': true, 'fp': remoteFp};
    fakeBridge.hostToReturn = null;
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: true,
      canHostDirect5g: false,
      localPlatform: PeerPlatform.windows,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'WinSender');

    final blePeer = UnifiedPeer(
      peerId: '1122334455667788',
      name: 'AndroidRx',
      platform: PeerPlatform.android,
      bleAddress: 'AA:BB:CC:00:11:99',
      fingerprintPrefix: remoteFp.substring(0, 16),
      caps: const PeerCapabilities(
        direct5gHostCapable: true,
        directClientCapable: true,
        tlsSupported: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenBle: DateTime.now(),
    );

    final sendFuture = cubit.sendToPeer(blePeer, paths: [sampleFile.path]);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(fakeBridge.gattExchanges, hasLength(1));
    cubit.cancelSending();
    await sendFuture;
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(cubit.state.isTransferring, isFalse);
    expect(fakeBridge.stopDirectCalled, isTrue);
    expect(fakeSender.callCount, 0);
  });

  test('direct hostReady ignores wrong requestId and wrong peerFingerprint before accepting genuine reply', () async {
    final sampleFile = File('${tempDir.path}/hostready_sec.txt');
    await sampleFile.writeAsString('hostready-sec-ok');

    final remoteFp = List.filled(64, '7').join();
    final spoofFp = List.filled(64, 'e').join();
    fakeBridge.gattResponse = {'ok': true, 'fp': remoteFp};
    fakeBridge.hostToReturn = null;
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: true,
      canHostDirect5g: false,
      localPlatform: PeerPlatform.windows,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'WinSender');

    final blePeer = UnifiedPeer(
      peerId: '9988776655443322',
      name: 'AndroidRx',
      platform: PeerPlatform.android,
      bleAddress: 'AA:BB:CC:00:11:22',
      fingerprintPrefix: remoteFp.substring(0, 16),
      caps: const PeerCapabilities(
        direct5gHostCapable: true,
        directClientCapable: true,
        tlsSupported: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenBle: DateTime.now(),
    );

    final sendFuture = cubit.sendToPeer(blePeer, paths: [sampleFile.path]);
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final reqId =
        (fakeBridge.gattExchanges.first['payload'] as Map<String, dynamic>)['requestId']
            as String;
    expect(reqId.length, greaterThanOrEqualTo(32));

    // 1. Matching peerId but wrong requestId -> ignored
    fakeBridge.controller.add(
      DirectGattLinkRequestEvent(
        requestId: 'spoof-req-id',
        peerId: '9988776655443322',
        peerName: 'AndroidRx',
        action: 'hostReady',
        ssid: 'DIRECT-SPOOF-1',
        psk: 'pass1234',
        hostIp: '192.168.49.99',
        port: 62004,
        peerFingerprint: remoteFp,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(fakeSender.callCount, 0);

    // 2. Matching requestId but mismatched peerFingerprint -> ignored
    fakeBridge.controller.add(
      DirectGattLinkRequestEvent(
        requestId: reqId,
        peerId: '9988776655443322',
        peerName: 'AndroidRx',
        action: 'hostReady',
        ssid: 'DIRECT-SPOOF-2',
        psk: 'pass1234',
        hostIp: '192.168.49.99',
        port: 62004,
        peerFingerprint: spoofFp,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(fakeSender.callCount, 0);

    // 3. Genuine matching requestId & matching peerFingerprint -> accepted
    fakeBridge.controller.add(
      DirectGattLinkRequestEvent(
        requestId: reqId,
        peerId: '9988776655443322',
        peerName: 'AndroidRx',
        action: 'hostReady',
        ssid: 'DIRECT-DQ-VALID',
        psk: 'pass1234',
        hostIp: '192.168.49.1',
        port: 62004,
        peerFingerprint: remoteFp,
      ),
    );

    await sendFuture;
    expect(fakeSender.callCount, 1);
    expect(fakeSender.lastTargetIp, '192.168.49.1');
    expect(fakeSender.lastExpectedFingerprint, remoteFp);
  });

  test('LAN-triggered Direct 5GHz sends Windows -> Android via Windows 5GHz Mobile Hotspot with zero Bluetooth', () async {
    final sampleFile = File('${tempDir.path}/lan_direct_win.txt');
    await sampleFile.writeAsString('win-to-android-5g');

    final remoteFp = List.filled(64, '8').join();
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-WIN5G',
      psk: 'Pass5G1234',
      hostIp: '192.168.137.1',
      frequencyMhz: 5200,
    );

    final controlCalls = <Map<String, dynamic>>[];
    final cubit = buildCubit(
      directControlSender: ({
        required host,
        required port,
        required localIdentity,
        required localDeviceName,
        required localPort,
        required action,
        expectedPeerFingerprint,
        onVerifyPeerFingerprint,
        ssid,
        psk,
        hostIp,
        reverseConnect = false,
        frequencyMhz,
        reverseToken,
        connectTimeout = const Duration(seconds: 4),
        responseTimeout = const Duration(seconds: 22),
      }) async {
        controlCalls.add({
          'host': host,
          'port': port,
          'action': action,
          'reverseConnect': reverseConnect,
        });
        if (action == 'joinHost') {
          fakeBridge.hostClientsToReturn = const ['192.168.137.42'];
        }
        return <String, dynamic>{'ok': true};
      },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'WinLaptop');
    expect(fakeBridge.bleDiscoveryStarted, isFalse);

    final androidLanPeer = UnifiedPeer(
      peerId: 'aaaa1111bbbb2222',
      name: 'Pixel 9 Pro',
      platform: PeerPlatform.android,
      lanIp: '192.168.1.45',
      certFingerprint: remoteFp,
      caps: const PeerCapabilities(
        direct5gHostCapable: true,
        directClientCapable: true,
        tlsSupported: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenLan: DateTime.now(),
    );

    await cubit.sendToPeer(androidLanPeer, paths: [sampleFile.path]);

    expect(controlCalls, hasLength(1));
    expect(controlCalls.first['host'], '192.168.1.45');
    expect(controlCalls.first['action'], 'joinHost');
    expect(controlCalls.first['reverseConnect'], isFalse);
    expect(fakeBridge.gattExchanges, isEmpty);
    expect(fakeSender.lastTargetIp, '192.168.137.42');
    expect(fakeSender.lastUseTls, isTrue);
    expect(fakeSender.lastParallelStreams, 4);
    expect(fakeSender.lastObservedDirectFrequency, 5200);
    // Regression check: _activeDirectFrequencyMhz must be cleared in finally
    // after the Direct transfer completes so subsequent Router LAN transfers
    // never inherit stale Direct link state.
    expect(fakeSender.lastDirectFrequencyProvider?.call(), isNull);
    expect(cubit.state.model.routeLabel, 'Direct 5GHz Wi-Fi');
    expect(fakeBridge.stopDirectCalled, isTrue);
  });

  test('LAN-triggered Direct 5GHz sends Windows -> Android via Android Host when Windows lacks 5GHz host', () async {
    final sampleFile = File('${tempDir.path}/lan_direct_win_fallback.txt');
    await sampleFile.writeAsString('win-no5g-to-android-5g');

    final remoteFp = List.filled(64, '8').join();
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: false,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.clientToReturn = const DirectClientConnection(
      localIp: '192.168.43.18',
      gatewayIp: '192.168.43.1',
      frequencyMhz: 5200,
    );

    final controlCalls = <Map<String, dynamic>>[];
    final cubit = buildCubit(
      directControlSender: ({
        required host,
        required port,
        required localIdentity,
        required localDeviceName,
        required localPort,
        required action,
        expectedPeerFingerprint,
        onVerifyPeerFingerprint,
        ssid,
        psk,
        hostIp,
        reverseConnect = false,
        frequencyMhz,
        reverseToken,
        connectTimeout = const Duration(seconds: 4),
        responseTimeout = const Duration(seconds: 22),
      }) async {
        controlCalls.add({
          'host': host,
          'port': port,
          'action': action,
          'reverseConnect': reverseConnect,
        });
        return <String, dynamic>{
          'ok': true,
          'ssid': 'DIRECT-DQ-ANDROID5G',
          'psk': 'Pass5G1234',
          'hostIp': '192.168.43.1',
          'port': 62004,
          'frequencyMhz': 0,
        };
      },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'WinLaptop');

    final androidLanPeer = UnifiedPeer(
      peerId: 'aaaa1111bbbb2222',
      name: 'Pixel 9 Pro',
      platform: PeerPlatform.android,
      lanIp: '192.168.1.45',
      certFingerprint: remoteFp,
      caps: const PeerCapabilities(
        direct5gHostCapable: true,
        directClientCapable: true,
        tlsSupported: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenLan: DateTime.now(),
    );

    await cubit.sendToPeer(androidLanPeer, paths: [sampleFile.path]);

    expect(controlCalls, hasLength(1));
    expect(controlCalls.first['host'], '192.168.1.45');
    expect(controlCalls.first['action'], 'startHostAndWait');
    expect(controlCalls.first['reverseConnect'], isFalse);
    expect(fakeSender.lastTargetIp, '192.168.43.1');
    expect(fakeSender.lastObservedDirectFrequency, 5200);
    expect(cubit.state.model.routeLabel, 'Direct 5GHz Wi-Fi');
    expect(fakeBridge.stopDirectCalled, isTrue);
  });

  test('LAN-triggered Direct 5GHz sends Android -> Windows Reverse-Connect with zero Bluetooth', () async {
    final sampleFile = File('${tempDir.path}/lan_direct_and.txt');
    await sampleFile.writeAsString('android-to-win-5g');

    final remoteFp = List.filled(64, '9').join();
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.android,
    );

    final controlCalls = <Map<String, dynamic>>[];
    final cubit = buildCubit(
      directControlSender: ({
        required host,
        required port,
        required localIdentity,
        required localDeviceName,
        required localPort,
        required action,
        expectedPeerFingerprint,
        onVerifyPeerFingerprint,
        ssid,
        psk,
        hostIp,
        reverseConnect = false,
        frequencyMhz,
        reverseToken,
        connectTimeout = const Duration(seconds: 4),
        responseTimeout = const Duration(seconds: 15),
      }) async {
        controlCalls.add({
          'action': action,
          'ssid': ssid,
          'hostIp': hostIp,
          'reverseConnect': reverseConnect,
          'localPort': localPort,
        });
        return <String, dynamic>{'ok': true};
      },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'Pixel 9');

    final winLanPeer = UnifiedPeer(
      peerId: 'cccc3333dddd4444',
      name: 'Surface Pro',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.88',
      certFingerprint: remoteFp,
      caps: const PeerCapabilities(
        directClientCapable: true,
        tlsSupported: true,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    await cubit.sendToPeer(winLanPeer, paths: [sampleFile.path]);

    expect(controlCalls, hasLength(1));
    expect(controlCalls.first['action'], 'joinHost');
    expect(controlCalls.first['ssid'], 'DIRECT-DQ-TEST');
    expect(controlCalls.first['reverseConnect'], isTrue);
    expect(controlCalls.first['localPort'], 45678);
    expect(fakeSender.lastListenReverse, isTrue);
    expect(cubit.state.model.routeLabel, 'Direct 5GHz Wi-Fi');
  });

  test(
    'LAN-triggered Direct 5GHz prefers Windows 5GHz Mobile Hotspot over Android Host when Windows canHostDirect5g is true',
    () async {
      final sampleFile = File('${tempDir.path}/win_host_preferred.txt');
      await sampleFile.writeAsString('win-5g-first-payload');

      final remoteFp = List.filled(64, '5').join();
      fakeBridge.capabilities = const LocalRadioCapabilities(
        hasWifi: true,
        hasBle: false,
        canHostDirect5g: true,
        wifiHardwarePresent: true,
        wifiEnabled: true,
        localPlatform: PeerPlatform.android,
      );
      fakeBridge.clientToReturn = const DirectClientConnection(
        localIp: '192.168.137.48',
        gatewayIp: '192.168.137.1',
        frequencyMhz: 5180,
      );

      final controlCalls = <Map<String, dynamic>>[];
      final cubit = buildCubit(
        directControlSender: ({
          required host,
          required port,
          required localIdentity,
          required localDeviceName,
          required localPort,
          required action,
          expectedPeerFingerprint,
          onVerifyPeerFingerprint,
          ssid,
          psk,
          hostIp,
          reverseConnect = false,
          frequencyMhz,
          reverseToken,
          connectTimeout = const Duration(seconds: 4),
          responseTimeout = const Duration(seconds: 15),
        }) async {
          controlCalls.add({
            'action': action,
            'reverseConnect': reverseConnect,
            'localPort': localPort,
          });
          return <String, dynamic>{
            'ok': true,
            'ssid': 'DIRECT-DQ-WIN5G',
            'psk': 'WinPass5G123',
            'hostIp': '192.168.137.1',
            'port': 62004,
            'frequencyMhz': 0,
            'fp': remoteFp,
          };
        },
      );
      addTearDown(cubit.close);
      await cubit.initializeFabric(deviceName: 'OnePlus 13R');

      final winPeerBoth5g = UnifiedPeer(
        peerId: 'aaaa1111bbbb2222',
        name: 'Omar-PC',
        platform: PeerPlatform.windows,
        lanIp: '192.168.1.99',
        certFingerprint: remoteFp,
        caps: const PeerCapabilities(
          direct5gHostCapable: true,
          directClientCapable: true,
          tlsSupported: true,
          multiStreamSupported: true,
          platform: PeerPlatform.windows,
        ),
        lastSeenLan: DateTime.now(),
      );

      await cubit.sendToPeer(winPeerBoth5g, paths: [sampleFile.path]);

      expect(fakeBridge.startDirectHostCalls, 0);
      expect(fakeBridge.connectClientCalls, 1);
      expect(controlCalls.length, 1);
      expect(controlCalls.first['action'], 'startHostAndWait');
      expect(controlCalls.first['reverseConnect'], isTrue);
      expect(controlCalls.first['localPort'], 45678);
      expect(fakeSender.callCount, 1);
      expect(fakeSender.lastListenReverse, isTrue);
      expect(cubit.state.model.routeLabel, 'Direct 5GHz Wi-Fi');
    },
  );

  test(
    'LAN-triggered Direct 5GHz falls back to Windows Host when Android lacks 5GHz host and upgrades routeLabel on peer frequency',
    () async {
      final sampleFile = File('${tempDir.path}/win_host_fallback.txt');
      await sampleFile.writeAsString('win-fallback-payload');

      final remoteFp = List.filled(64, '6').join();
      fakeBridge.capabilities = const LocalRadioCapabilities(
        hasWifi: true,
        hasBle: false,
        canHostDirect5g: true,
        wifiHardwarePresent: true,
        wifiEnabled: true,
        localPlatform: PeerPlatform.windows,
      );
      fakeBridge.hostToReturn = const DirectHostInfo(
        ssid: 'DIRECT-WIN-HOST',
        psk: 'WinPass99',
        hostIp: '192.168.137.1',
        frequencyMhz: 0,
      );

      final controlCalls = <Map<String, dynamic>>[];
      final txCubit = buildCubit(
        directControlSender: ({
          required host,
          required port,
          required localIdentity,
          required localDeviceName,
          required localPort,
          required action,
          expectedPeerFingerprint,
          onVerifyPeerFingerprint,
          ssid,
          psk,
          hostIp,
          reverseConnect = false,
          frequencyMhz,
          reverseToken,
          connectTimeout = const Duration(seconds: 4),
          responseTimeout = const Duration(seconds: 15),
        }) async {
          controlCalls.add({
            'action': action,
            'reverseConnect': reverseConnect,
            'frequencyMhz': frequencyMhz,
          });
          if (action == 'joinHost') {
            fakeBridge.hostClientsToReturn = const ['192.168.137.77'];
          }
          return <String, dynamic>{'ok': true, 'fp': remoteFp};
        },
      );
      addTearDown(txCubit.close);
      await txCubit.initializeFabric(deviceName: 'Omar-PC');

      final androidClientOnly = UnifiedPeer(
        peerId: 'cccc4444dddd5555',
        name: 'LegacyAndroid',
        platform: PeerPlatform.android,
        lanIp: '192.168.1.77',
        certFingerprint: remoteFp,
        caps: const PeerCapabilities(
          direct5gHostCapable: false,
          directClientCapable: true,
          tlsSupported: true,
          multiStreamSupported: true,
          platform: PeerPlatform.android,
        ),
        lastSeenLan: DateTime.now(),
      );

      await txCubit.sendToPeer(androidClientOnly, paths: [sampleFile.path]);

      expect(controlCalls.length, 1);
      expect(controlCalls.first['action'], 'joinHost');
      expect(controlCalls.first['reverseConnect'], isFalse);
      expect(fakeSender.callCount, 1);
      expect(fakeSender.lastTargetIp, '192.168.137.77');
      expect(txCubit.state.model.routeLabel, 'Direct Wi-Fi');

      // Receiver side starts with host freq 0 ('Direct Wi-Fi') and upgrades to
      // 'Direct 5GHz Wi-Fi' once peer metadata reports measured RF frequency.
      txCubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
      await txCubit.startReceiver();
      final controlResp = await fakeReceiver.capturedDirectControl!(
        const DirectControlRequest(
          requestId: 'req-freq-upgrade-1',
          senderIp: '192.168.137.55',
          senderPeerId: '1122334455667788',
          senderDeviceName: 'OnePlus 13R',
          action: 'startHostAndWait',
          isIdentityVerified: true,
        ),
      );
      expect(controlResp['ok'], isTrue);

      fakeReceiver.capturedOnUpdate?.call(
        TransferModel(
          status: 'Receiving...',
          fileName: 'clip.mp4',
          totalSize: 1.0,
          transferred: 0.1,
          progress: 0.1,
          phase: TransferPhase.receiving,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(txCubit.state.model.routeLabel, 'Direct Wi-Fi');

      fakeReceiver.capturedOnPeerReportedFrequency?.call(5200);
      fakeReceiver.capturedOnUpdate?.call(
        TransferModel(
          status: 'Receiving...',
          fileName: 'clip.mp4',
          totalSize: 1.0,
          transferred: 0.4,
          progress: 0.4,
          phase: TransferPhase.receiving,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(txCubit.state.model.routeLabel, 'Direct 5GHz Wi-Fi');

      // Completion triggers async history logging + hosted Direct teardown;
      // routeLabel must remain 'Direct 5GHz Wi-Fi' on the finished card.
      fakeReceiver.capturedOnUpdate?.call(
        TransferModel(
          status: 'Transfer Complete',
          fileName: 'clip.mp4',
          totalSize: 1.0,
          transferred: 1.0,
          progress: 1.0,
          phase: TransferPhase.done,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(txCubit.state.model.routeLabel, 'Direct 5GHz Wi-Fi');
    },
  );

  test('pre-bytes Direct P2P failure falls back transparently to Router LAN, while cert mismatch never falls back', () async {
    final sampleFile = File('${tempDir.path}/fallback_direct.txt');
    await sampleFile.writeAsString('fallback-payload');

    final remoteFp = List.filled(64, '4').join();
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: false,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.clientToReturn = null; // Simulate WlanConnect failure

    final controlActions = <String>[];
    final cubit = buildCubit(
      directControlSender: ({
        required host,
        required port,
        required localIdentity,
        required localDeviceName,
        required localPort,
        required action,
        expectedPeerFingerprint,
        onVerifyPeerFingerprint,
        ssid,
        psk,
        hostIp,
        reverseConnect = false,
        frequencyMhz,
        reverseToken,
        connectTimeout = const Duration(seconds: 4),
        responseTimeout = const Duration(seconds: 15),
      }) async {
        controlActions.add(action);
        return <String, dynamic>{
          'ok': true,
          'ssid': 'DIRECT-DQ-FAIL',
          'psk': 'SecretPass',
          'hostIp': '192.168.49.1',
          'port': 62004,
        };
      },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'WinBox');

    final peer = UnifiedPeer(
      peerId: '2222333344445555',
      name: 'AndroidRx',
      platform: PeerPlatform.android,
      lanIp: '192.168.1.91',
      certFingerprint: remoteFp,
      caps: const PeerCapabilities(
        direct5gHostCapable: true,
        directClientCapable: true,
        tlsSupported: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenLan: DateTime.now(),
    );

    await cubit.sendToPeer(peer, paths: [sampleFile.path]);

    expect(controlActions, ['startHostAndWait', 'teardown']);
    expect(fakeSender.callCount, 1);
    expect(fakeSender.lastTargetIp, '192.168.1.91');
    expect(cubit.state.model.routeLabel, 'Wi-Fi Network');

    // Now verify MITM / HandshakeException from Direct control (even when Windows hosts) does NOT fall back to LAN!
    fakeSender.callCount = 0;
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    final securityCubit = buildCubit(
      directControlSender: ({
        required host,
        required port,
        required localIdentity,
        required localDeviceName,
        required localPort,
        required action,
        expectedPeerFingerprint,
        onVerifyPeerFingerprint,
        ssid,
        psk,
        hostIp,
        reverseConnect = false,
        frequencyMhz,
        reverseToken,
        connectTimeout = const Duration(seconds: 4),
        responseTimeout = const Duration(seconds: 15),
      }) async {
        throw const HandshakeException('Peer certificate fingerprint mismatch');
      },
    );
    addTearDown(securityCubit.close);
    await securityCubit.initializeFabric(deviceName: 'WinBox2');

    await securityCubit.sendToPeer(peer, paths: [sampleFile.path]);
    expect(fakeSender.callCount, 0);
    expect(securityCubit.state.model.phase, TransferPhase.failed);
  });

  test(
    'SenderController.failReverseSetup preserves non-cancelled failed phase and HandshakeException semantics',
    () async {
      final sampleFile = File('${tempDir.path}/fail_reverse_setup.txt');
      await sampleFile.writeAsString('reverse-setup-payload');

      final sender = SenderController();
      await expectLater(
        () => sender.sendData(
          paths: [sampleFile.path],
          targetIp: '0.0.0.0',
          targetDeviceName: 'Omar-PC',
          senderDeviceName: 'OnePlus 13R',
          port: 0,
          useTls: true,
          listenForReverseReceiver: true,
          reverseAuthToken: 'tok-fail-1',
          reverseConnectTimeout: const Duration(seconds: 5),
          onReverseListening: (_) {
            scheduleMicrotask(() {
              sender.failReverseSetup(
                'Direct 5GHz credentials were not returned by Omar-PC. (hostStartFailed)',
              );
            });
          },
          onUpdate: (_) {},
        ),
        throwsA(
          isA<TransferSendException>()
              .having((e) => e.phase, 'phase', TransferPhase.failed)
              .having((e) => e.message, 'message', contains('hostStartFailed')),
        ),
      );

      final secSender = SenderController();
      await expectLater(
        () => secSender.sendData(
          paths: [sampleFile.path],
          targetIp: '0.0.0.0',
          targetDeviceName: 'Omar-PC',
          senderDeviceName: 'OnePlus 13R',
          port: 0,
          useTls: true,
          listenForReverseReceiver: true,
          reverseAuthToken: 'tok-fail-2',
          reverseConnectTimeout: const Duration(seconds: 5),
          onReverseListening: (_) {
            scheduleMicrotask(() {
              secSender.failReverseSetup(
                const HandshakeException('Peer certificate mismatch'),
              );
            });
          },
          onUpdate: (_) {},
        ),
        throwsA(
          isA<TransferSendException>()
              .having((e) => e.phase, 'phase', TransferPhase.failed)
              .having((e) => e.message, 'message', contains('Security Alert')),
        ),
      );
    },
  );

  test(
    'reverse-connect pre-bytes Direct control failure falls back to Router LAN instead of Transfer Cancelled, while fingerprintMismatch aborts',
    () async {
      final sampleFile = File('${tempDir.path}/reverse_control_fallback.txt');
      await sampleFile.writeAsString('reverse-fallback-payload');

      final remoteFp = List.filled(64, '7').join();
      fakeBridge.capabilities = const LocalRadioCapabilities(
        hasWifi: true,
        hasBle: false,
        canHostDirect5g: false,
        wifiHardwarePresent: true,
        wifiEnabled: true,
        localPlatform: PeerPlatform.android,
      );

      final controlActions = <String>[];
      var returnedError = 'hostStartFailed';
      final cubit = buildCubit(
        directControlSender: ({
          required host,
          required port,
          required localIdentity,
          required localDeviceName,
          required localPort,
          required action,
          expectedPeerFingerprint,
          onVerifyPeerFingerprint,
          ssid,
          psk,
          hostIp,
          reverseConnect = false,
          frequencyMhz,
          reverseToken,
          connectTimeout = const Duration(seconds: 4),
          responseTimeout = const Duration(seconds: 15),
        }) async {
          controlActions.add(action);
          return <String, dynamic>{
            'ok': false,
            'error': returnedError,
          };
        },
      );
      addTearDown(cubit.close);
      await cubit.initializeFabric(deviceName: 'OnePlus 13R');

      late Completer<Object> reverseErrCompleter;
      fakeSender.triggerReverseListeningOnCustomSend = true;
      fakeSender.onFailReverseSetup = (err) {
        if (!reverseErrCompleter.isCompleted) {
          reverseErrCompleter.complete(err);
        }
      };
      fakeSender.onSendWithUpdate = (idx, onUpdate) async {
        if (idx == 1) {
          reverseErrCompleter = Completer<Object>();
          final err = await reverseErrCompleter.future.timeout(
            const Duration(seconds: 3),
          );
          final msg = 'Error: $err';
          onUpdate(TransferModel(status: msg, phase: TransferPhase.failed));
          throw TransferSendException(msg, TransferPhase.failed);
        }
        onUpdate(
          TransferModel(
            status: 'Transfer Complete',
            progress: 1.0,
            phase: TransferPhase.done,
          ),
        );
      };

      final winPeer = UnifiedPeer(
        peerId: '777788889999aaaa',
        name: 'Omar-PC',
        platform: PeerPlatform.windows,
        lanIp: '192.168.1.99',
        certFingerprint: remoteFp,
        caps: const PeerCapabilities(
          direct5gHostCapable: true,
          directClientCapable: true,
          tlsSupported: true,
          multiStreamSupported: true,
          platform: PeerPlatform.windows,
        ),
        lastSeenLan: DateTime.now(),
      );

      await cubit.sendToPeer(winPeer, paths: [sampleFile.path]);

      expect(fakeSender.cancelCount, 0);
      expect(
        fakeSender.lastReverseSetupError.toString(),
        contains('hostStartFailed'),
      );
      expect(fakeSender.callCount, 2);
      expect(fakeSender.lastTargetIp, '192.168.1.99');
      expect(cubit.state.model.phase, TransferPhase.done);
      expect(cubit.state.model.routeLabel, 'Wi-Fi Network');

      // Now verify error='fingerprintMismatch' from Direct control aborts without
      // Router LAN fallback.
      fakeSender.callCount = 0;
      returnedError = 'fingerprintMismatch';
      fakeSender.onSendWithUpdate = (idx, onUpdate) async {
        reverseErrCompleter = Completer<Object>();
        final err = await reverseErrCompleter.future.timeout(
          const Duration(seconds: 3),
        );
        final msg = 'Error: $err';
        onUpdate(TransferModel(status: msg, phase: TransferPhase.failed));
        throw TransferSendException(msg, TransferPhase.failed);
      };

      await cubit.sendToPeer(winPeer, paths: [sampleFile.path]);

      expect(fakeSender.callCount, 1);
      expect(cubit.state.model.phase, TransferPhase.failed);
      expect(cubit.state.model.status, contains('fingerprintMismatch'));
    },
  );

  test('DirectRadioStateEvent enabling BLE auto-starts BLE discovery and updates capabilities', () async {
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.android,
      bluetoothHardwarePresent: true,
      bluetoothEnabled: false,
      missingBlePermission: true,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'Pixel 9');

    expect(fakeBridge.bleDiscoveryStarted, isFalse);
    expect(cubit.state.localRadioCapabilities?.missingBlePermission, isTrue);

    fakeBridge.controller.add(
      const DirectRadioStateEvent(
        hasWifi: true,
        hasBle: true,
        bleAdvertising: true,
        bleScanning: true,
        canHostDirect5g: true,
        wifiHardwarePresent: true,
        bluetoothHardwarePresent: true,
        wifiEnabled: true,
        bluetoothEnabled: true,
        missingWifiPermission: false,
        missingBlePermission: false,
        locationServiceEnabled: true,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(cubit.state.localRadioCapabilities?.hasBle, isTrue);
    expect(cubit.state.localRadioCapabilities?.missingBlePermission, isFalse);
    expect(fakeBridge.bleDiscoveryStarted, isTrue);
  });

  test('incoming LAN DirectControlRequest starts Direct host synchronously and rejects unverified requests', () async {
    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'AndroidHost');
    await cubit.startReceiver();

    final handler = fakeReceiver.capturedDirectControl!;
    final unverified = await handler(
      const DirectControlRequest(
        requestId: 'r-bad',
        senderIp: '192.168.1.33',
        senderPeerId: '1122334455667788',
        senderDeviceName: 'Spoof',
        action: 'startHostAndWait',
        isIdentityVerified: false,
      ),
    );
    expect(unverified['ok'], isFalse);
    expect(unverified['error'], 'unverifiedSender');

    final valid = await handler(
      const DirectControlRequest(
        requestId: 'r-ok',
        senderIp: '192.168.1.44',
        senderPeerId: '1122334455667788',
        senderDeviceName: 'WinTx',
        action: 'startHostAndWait',
        isIdentityVerified: true,
      ),
    );
    expect(valid['ok'], isTrue);
    expect(valid['ssid'], 'DIRECT-DQ-TEST');
    expect(valid['hostIp'], '192.168.49.1');
    expect(fakeBridge.stopDirectCalled, isFalse);

    fakeReceiver.capturedOnDone?.call();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(fakeBridge.stopDirectCalled, isTrue);
  });

  test('passes deterministic stableTag to startDirectHost and sets honest Direct routeLabel from frequencyMhz', () async {
    final sampleFile = File('${tempDir.path}/honest_freq.txt');
    await sampleFile.writeAsString('freq-check');

    final winPeer = UnifiedPeer(
      peerId: 'win-peer-aabbccdd',
      name: 'WinPeer',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.77',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: false,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-112233',
      psk: 'secret1234',
      hostIp: '192.168.49.1',
      frequencyMhz: 2437,
    );

    final cubit = buildCubit(
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 22),
      }) async =>
          <String, dynamic>{'ok': true},
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'Pixel9Host');
    await cubit.sendToPeer(winPeer, paths: [sampleFile.path]);

    expect(
      fakeBridge.lastStableTag,
      equals(deriveStableDirectSsidTag(cubit.state.localPeerId)),
    );
    expect(fakeBridge.lastStableTag, isNotNull);
    expect(cubit.state.model.routeLabel, 'Direct 2.4GHz Wi-Fi');

    // Unknown/unreported frequency (0) must honestly label Direct Wi-Fi instead of 5GHz.
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-112233',
      psk: 'secret1234',
      hostIp: '192.168.49.1',
      frequencyMhz: 0,
    );
    await cubit.sendToPeer(winPeer, paths: [sampleFile.path]);
    expect(cubit.state.model.routeLabel, 'Direct Wi-Fi');
  });

  test('uses client-measured frequencyMhz when host SoftAP reports 0', () async {
    final sampleFile = File('${tempDir.path}/softap_freq.txt');
    await sampleFile.writeAsString('softap-5g-payload');

    final remoteFp = List.filled(64, 'c').join();
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: false,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.clientToReturn = const DirectClientConnection(
      localIp: '192.168.43.15',
      gatewayIp: '192.168.43.1',
      frequencyMhz: 5745,
    );

    final cubit = buildCubit(
      directControlSender: ({
        required host,
        required port,
        required localIdentity,
        required localDeviceName,
        required localPort,
        required action,
        expectedPeerFingerprint,
        onVerifyPeerFingerprint,
        ssid,
        psk,
        hostIp,
        reverseConnect = false,
        frequencyMhz,
        reverseToken,
        connectTimeout = const Duration(seconds: 4),
        responseTimeout = const Duration(seconds: 22),
      }) async =>
          <String, dynamic>{
            'ok': true,
            'ssid': 'LOHS-5G-HOTSPOT',
            'psk': 'HotspotPass99',
            'hostIp': '192.168.43.1',
            'port': 62004,
            'frequencyMhz': 0,
          },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'WinClient');

    final androidPeer = UnifiedPeer(
      peerId: '9988776655443322',
      name: 'OnePlus 13R',
      platform: PeerPlatform.android,
      lanIp: '192.168.1.50',
      certFingerprint: remoteFp,
      caps: const PeerCapabilities(
        direct5gHostCapable: true,
        directClientCapable: true,
        tlsSupported: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenLan: DateTime.now(),
    );

    await cubit.sendToPeer(androidPeer, paths: [sampleFile.path]);

    expect(fakeSender.lastTargetIp, '192.168.43.1');
    expect(cubit.state.model.routeLabel, 'Direct 5GHz Wi-Fi');
  });

  test('acquires transfer power lock and pauses discovery broadcasts during transfer, restoring on error', () async {
    final sampleFile = File('${tempDir.path}/power_lock.txt');
    await sampleFile.writeAsString('lock-payload');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: false,
      wifiHardwarePresent: true,
      wifiEnabled: true,
      localPlatform: PeerPlatform.android,
    );

    final peer = UnifiedPeer(
      peerId: 'lan-only-peer',
      name: 'LanPeer',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.99',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: false,
        directClientCapable: false,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    final observedInFlightLock = <bool>[];
    final observedInFlightPause = <bool>[];
    fakeSender.onSend = (_) async {
      observedInFlightLock.add(fakeBridge.powerLockCalls.last);
      observedInFlightPause.add(discovery.isBroadcastPaused);
      throw 'Simulated socket drop';
    };

    final cubit = buildCubit();
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'PixelSender');
    await cubit.sendToPeer(peer, paths: [sampleFile.path]);

    expect(observedInFlightLock, equals([true]));
    expect(observedInFlightPause, equals([true]));
    expect(fakeBridge.powerLockCalls, equals([true, false]));
    expect(discovery.isBroadcastPaused, isFalse);
  });

  test('stops immediately without Router LAN fallback when Windows receiver rejects Direct transfer', () async {
    final sampleFile = File('${tempDir.path}/declined.txt');
    await sampleFile.writeAsString('decline-payload');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      wifiHardwarePresent: true,
      wifiEnabled: true,
      localPlatform: PeerPlatform.android,
    );

    final windowsPeer = UnifiedPeer(
      peerId: 'win-peer-reject',
      name: 'Omar-PC',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.40',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: false,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    fakeSender.onSendWithUpdate = (idx, onUpdate) async {
      onUpdate(
        TransferModel(
          status: 'Waiting for Omar-PC to accept...',
          phase: TransferPhase.waitingAuth,
        ),
      );
      final rejected = TransferModel(
        status: 'Transfer rejected by Omar-PC.',
        phase: TransferPhase.cancelled,
      );
      onUpdate(rejected);
      throw TransferSendException(rejected.status, TransferPhase.cancelled);
    };

    final cubit = buildCubit(
      directControlSender: ({
        required host,
        required port,
        required localIdentity,
        required localDeviceName,
        required localPort,
        required action,
        expectedPeerFingerprint,
        onVerifyPeerFingerprint,
        ssid,
        psk,
        hostIp,
        reverseConnect = false,
        frequencyMhz,
        reverseToken,
        connectTimeout = const Duration(seconds: 4),
        responseTimeout = const Duration(seconds: 22),
      }) async =>
          <String, dynamic>{'ok': true, 'fp': 'a' * 64},
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'PixelTx');
    await cubit.sendToPeer(windowsPeer, paths: [sampleFile.path]);

    expect(fakeSender.callCount, 1);
    expect(cubit.state.isTransferring, isFalse);
    expect(cubit.state.model.phase, TransferPhase.cancelled);
    expect(cubit.state.model.status, contains('Transfer rejected by Omar-PC'));
    expect(fakeBridge.stopDirectCalled, isTrue);
  });

  test('falls back to Router LAN if pre-metadata reverse link drops before peer responds', () async {
    final sampleFile = File('${tempDir.path}/fallback_ok.txt');
    await sampleFile.writeAsString('fallback-payload');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      wifiHardwarePresent: true,
      wifiEnabled: true,
      localPlatform: PeerPlatform.android,
    );

    final windowsPeer = UnifiedPeer(
      peerId: 'win-peer-fallback',
      name: 'Omar-PC',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.40',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: false,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    fakeSender.onSendWithUpdate = (idx, onUpdate) async {
      if (idx == 1) {
        onUpdate(
          TransferModel(
            status: 'Waiting for direct reverse link...',
            phase: TransferPhase.waitingAuth,
          ),
        );
        throw 'Direct reverse link timed out';
      }
      onUpdate(
        TransferModel(
          status: 'Transfer Complete',
          progress: 1.0,
          phase: TransferPhase.done,
        ),
      );
    };

    final cubit = buildCubit(
      directControlSender: ({
        required host,
        required port,
        required localIdentity,
        required localDeviceName,
        required localPort,
        required action,
        expectedPeerFingerprint,
        onVerifyPeerFingerprint,
        ssid,
        psk,
        hostIp,
        reverseConnect = false,
        frequencyMhz,
        reverseToken,
        connectTimeout = const Duration(seconds: 4),
        responseTimeout = const Duration(seconds: 22),
      }) async =>
          <String, dynamic>{'ok': true, 'fp': 'a' * 64},
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'PixelTx');
    await cubit.sendToPeer(windowsPeer, paths: [sampleFile.path]);

    expect(fakeSender.callCount, 2);
    expect(cubit.state.isTransferring, isFalse);
    expect(cubit.state.model.phase, TransferPhase.done);
  });

  test('cancelReceiving awaits waitForPendingRejection before tearing down hosted Direct Wi-Fi session', () async {
    final eventLog = <String>[];
    final rejectionGate = Completer<void>();
    fakeBridge.sharedEventOrderLog = eventLog;
    fakeReceiver.sharedEventOrderLog = eventLog;
    fakeReceiver.onWaitForPendingRejection = () => rejectionGate.future;

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'Omar-PC');
    await cubit.startReceiver();

    final handler = fakeReceiver.capturedDirectControl!;
    final controlResp = await handler(
      const DirectControlRequest(
        requestId: 'req-cancel-order-1',
        senderIp: '192.168.1.45',
        senderPeerId: '1122334455667788',
        senderDeviceName: 'OnePlus 13R',
        action: 'startHostAndWait',
        isIdentityVerified: true,
      ),
    );
    expect(controlResp['ok'], isTrue);

    cubit.cancelReceiving(reason: 'Cancelled by Omar-PC');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(fakeReceiver.cancelActiveCalled, isTrue);
    expect(fakeReceiver.cancelActiveReason, 'Cancelled by Omar-PC');
    expect(
      eventLog,
      containsAllInOrder(['cancelActiveTransfer', 'waitForPendingRejection_start']),
    );
    expect(fakeBridge.stopDirectCalled, isFalse);

    rejectionGate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(
      eventLog,
      containsAllInOrder([
        'cancelActiveTransfer',
        'waitForPendingRejection_start',
        'waitForPendingRejection_end',
        'stopDirectSession',
      ]),
    );
    expect(fakeBridge.stopDirectCalled, isTrue);
  });

  test('startReceiver onListening propagates fallback transfer port to BLE beacon and direct host response', () async {
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: true,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'Omar-PC');
    await cubit.startReceiver();

    expect(fakeReceiver.capturedOnListening, isNotNull);
    fakeReceiver.capturedOnListening!(42604);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(fakeBridge.lastBeaconPayload, isNotNull);
    final decodedBeacon = BleBeaconCodec.decode(fakeBridge.lastBeaconPayload!);
    expect(decodedBeacon?.transferPort, 42604);

    final controlResp = await fakeReceiver.capturedDirectControl!(
      const DirectControlRequest(
        requestId: 'req-fallback-port-1',
        senderIp: '192.168.137.45',
        senderPeerId: '1122334455667788',
        senderDeviceName: 'OnePlus 13R',
        action: 'startHostAndWait',
        isIdentityVerified: true,
      ),
    );
    expect(controlResp['ok'], isTrue);
    expect(controlResp['port'], 42604);
  });

  test('passes allow24GhzFallback=false and flips immediately to peer 5GHz host when local startDirectHost returns null', () async {
    final sampleFile = File('${tempDir.path}/flip_5g.bin');
    await sampleFile.writeAsString('flip-to-peer-5g-host');

    final androidPeer = UnifiedPeer(
      peerId: 'android-peer-5ghost-01',
      name: 'OnePlus CPH2647',
      platform: PeerPlatform.android,
      lanIp: '192.168.1.90',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: true,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenLan: DateTime.now(),
    );

    // Local Windows reports 5GHz capable initially, then startDirectHost fails 5GHz check.
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.hostToReturn = null;
    fakeBridge.clientToReturn = const DirectClientConnection(
      localIp: '192.168.43.189',
      gatewayIp: '192.168.43.1',
      frequencyMhz: 5200,
    );

    final controlActions = <String>[];
    final cubit = buildCubit(
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 22),
      }) async {
        controlActions.add(action);
        return <String, dynamic>{
          'ok': true,
          'ssid': 'DIRECT-DQ-440FFD',
          'psk': 'secret5ghz',
          'hostIp': '192.168.43.1',
          'port': 62004,
          'frequencyMhz': 5200,
        };
      },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'Omar-PC');
    await cubit.sendToPeer(androidPeer, paths: [sampleFile.path]);

    expect(fakeBridge.startDirectHostCalls, 1);
    expect(fakeBridge.lastAllow24GhzFallback, isFalse);
    expect(controlActions, equals(['startHostAndWait']));
    expect(cubit.state.model.routeLabel, 'Direct 5GHz Wi-Fi');
    expect(cubit.state.model.phase, TransferPhase.done);

    // Subsequent transfer skips local startDirectHost immediately.
    await cubit.sendToPeer(androidPeer, paths: [sampleFile.path]);
    expect(fakeBridge.startDirectHostCalls, 1);
    expect(controlActions, equals(['startHostAndWait', 'startHostAndWait']));
  });

  test('preserves Transfer Complete card when background startReceiver resets receiver phase to idle', () async {
    final sampleFile = File('${tempDir.path}/done_preserve.txt');
    await sampleFile.writeAsString('preserve-complete-card');

    final winPeer = UnifiedPeer(
      peerId: 'win-peer-complete-1',
      name: 'Omar-PC',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.91',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: true,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: false,
      localPlatform: PeerPlatform.android,
    );
    fakeBridge.clientToReturn = const DirectClientConnection(
      localIp: '192.168.137.189',
      gatewayIp: '192.168.137.1',
      frequencyMhz: 5200,
    );

    final cubit = buildCubit(
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 22),
      }) async =>
          <String, dynamic>{
            'ok': true,
            'ssid': 'DIRECT-DQ-440FFD',
            'psk': 'secret5ghz',
            'hostIp': '192.168.137.1',
            'port': 62004,
            'frequencyMhz': 5200,
          },
    );
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'OnePlus CPH2647');
    await cubit.startReceiver();
    await cubit.sendToPeer(winPeer, paths: [sampleFile.path]);

    expect(cubit.state.showProgressView, isTrue);
    expect(cubit.state.model.phase, TransferPhase.done);

    // Simulate Wi-Fi reconnect causing background startReceiver() idle emission.
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Ready & Waiting as OnePlus CPH2647',
        phase: TransferPhase.idle,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(cubit.state.showProgressView, isTrue);
    expect(cubit.state.model.phase, TransferPhase.done);
    expect(cubit.state.model.status, 'Transfer Complete');
  });

  test('serializes receiver onDone behind pending TransferPhase.done update (no red flash after completion)', () async {
    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'WinReceiver');
    await cubit.startReceiver();

    final emitted = <TransferState>[];
    final sub = cubit.stream.listen(emitted.add);
    addTearDown(sub.cancel);

    fakeReceiver.lastReceivedMetadata = <String, dynamic>{
      'files': [
        {'path': 'photo.jpg', 'size': 2 * 1024 * 1024},
      ],
    };

    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Receiving from Pixel...',
        fileName: 'photo.jpg',
        progress: 0.5,
        totalSize: 2.0,
        transferred: 1.0,
        phase: TransferPhase.receiving,
      ),
    );
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Finishing up...',
        fileName: 'photo.jpg',
        progress: 1.0,
        totalSize: 2.0,
        transferred: 2.0,
        phase: TransferPhase.finalizing,
      ),
    );
    // Simulate ReceiverController emitting done immediately followed by onDone
    // while _handleReceiverModelUpdate is still awaiting HistoryService persistence.
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Transfer Complete!',
        fileName: 'photo.jpg',
        progress: 1.0,
        totalSize: 2.0,
        transferred: 2.0,
        phase: TransferPhase.done,
      ),
    );
    fakeReceiver.capturedOnDone?.call();

    await Future<void>.delayed(const Duration(milliseconds: 80));

    final hadTornFinalizingState = emitted.any(
      (s) => s.model.phase == TransferPhase.finalizing && !s.isReceivingActive,
    );
    expect(
      hadTornFinalizingState,
      isFalse,
      reason: 'isReceivingActive must never flip false before TransferPhase.done lands',
    );
    expect(cubit.state.model.phase, TransferPhase.done);
    expect(cubit.state.isReceivingActive, isFalse);
    expect(cubit.state.showProgressView, isTrue);
  });

  test('resets stale failed model immediately when starting a new send (no error flash before sending)', () async {
    final sampleFile = File('${tempDir.path}/retry_clean.txt');
    await sampleFile.writeAsString('clean-start');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: false,
      localPlatform: PeerPlatform.android,
    );
    final lanPeer = UnifiedPeer(
      peerId: 'lan-retry-peer',
      name: 'LanPC',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.88',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: false,
        directClientCapable: false,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'PixelTx');

    // First send fails and leaves TransferPhase.failed on screen.
    fakeSender.onSendWithUpdate = (idx, onUpdate) async {
      onUpdate(
        TransferModel(
          status: 'Connection lost during transfer',
          phase: TransferPhase.failed,
        ),
      );
      throw const TransferSendException(
        'Connection lost during transfer',
        TransferPhase.failed,
      );
    };
    await cubit.sendToPeer(lanPeer, paths: [sampleFile.path]);
    expect(cubit.state.model.phase, TransferPhase.failed);

    // Second send pauses briefly before first sender callback: UI must NEVER
    // flash the previous failed model after isTransferring turns true.
    final secondRunStates = <TransferState>[];
    final sub = cubit.stream.listen(secondRunStates.add);
    addTearDown(sub.cancel);

    fakeSender.onSendWithUpdate = (idx, onUpdate) async {
      await Future<void>.delayed(const Duration(milliseconds: 25));
      onUpdate(
        TransferModel(
          status: 'Transfer Complete!',
          progress: 1.0,
          phase: TransferPhase.done,
        ),
      );
    };

    await cubit.sendToPeer(lanPeer, paths: [sampleFile.path]);

    final firstActiveState = secondRunStates.firstWhere(
      (s) => s.isTransferring && s.showProgressView,
    );
    expect(firstActiveState.model.phase, TransferPhase.analyzing);
    expect(
      secondRunStates.any(
        (s) => s.isTransferring && s.model.phase == TransferPhase.failed,
      ),
      isFalse,
    );
    expect(cubit.state.model.phase, TransferPhase.done);
  });

  test('startReceiver during active send does not clobber isTransferring', () async {
    final sampleFile = File('${tempDir.path}/concurrent_rx.txt');
    await sampleFile.writeAsString('keep-sending');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: false,
      localPlatform: PeerPlatform.android,
    );
    final lanPeer = UnifiedPeer(
      peerId: 'lan-concurrent-peer',
      name: 'LanPC',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.92',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: false,
        directClientCapable: false,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'PixelTx');

    final sendStarted = Completer<void>();
    final releaseSend = Completer<void>();
    fakeSender.onSendWithUpdate = (idx, onUpdate) async {
      onUpdate(
        TransferModel(
          status: 'Sending...',
          progress: 0.4,
          phase: TransferPhase.sending,
        ),
      );
      if (!sendStarted.isCompleted) sendStarted.complete();
      await releaseSend.future;
      onUpdate(
        TransferModel(
          status: 'Transfer Complete!',
          progress: 1.0,
          phase: TransferPhase.done,
        ),
      );
    };

    final sendFuture = cubit.sendToPeer(lanPeer, paths: [sampleFile.path]);
    await sendStarted.future;

    await cubit.startReceiver();
    expect(cubit.state.isTransferring, isTrue);
    expect(cubit.state.isReceiving, isTrue);

    releaseSend.complete();
    await sendFuture;
    expect(cubit.state.model.phase, TransferPhase.done);
  });

  test('incoming LAN joinHost failure suppresses error snackbar and keeps receiver running', () async {
    fakeBridge.clientToReturn = null;
    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'WinRx');
    await cubit.startReceiver();

    final errors = <String>[];
    final sub = cubit.stream.listen((s) {
      if (s.errorMessage != null) errors.add(s.errorMessage!);
    });
    addTearDown(sub.cancel);

    final handler = fakeReceiver.capturedDirectControl!;
    final resp = await handler(
      const DirectControlRequest(
        requestId: 'req-join-fail',
        senderIp: '192.168.1.50',
        senderPeerId: 'android-tx-peer',
        senderDeviceName: 'Pixel 9',
        action: 'joinHost',
        ssid: 'DIRECT-DQ-PIXEL',
        psk: 'secretpass',
        hostIp: '192.168.49.1',
        port: 45678,
        useReverseConnect: true,
        isIdentityVerified: true,
      ),
    );
    expect(resp['ok'], isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(
      errors,
      isEmpty,
      reason: 'LAN-originated joinHost failure must not flash an error snackbar before LAN fallback arrives',
    );
    expect(cubit.state.isReceiving, isTrue);
    expect(cubit.state.isDirectLinkConnecting, isFalse);
  });

  test('Direct to LAN fallback succeeds without null error even if PeerRegistry drops lanIp mid-switch', () async {
    final sampleFile = File('${tempDir.path}/fallback_drop_lan.txt');
    await sampleFile.writeAsString('fallback-payload');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: false,
      localPlatform: PeerPlatform.android,
    );
    fakeBridge.clientToReturn = null;

    final winPeer = UnifiedPeer(
      peerId: 'win-peer-drop-lan',
      name: 'Omar-PC',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.99',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: true,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    final cubit = buildCubit(
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 22),
      }) async =>
          <String, dynamic>{
            'ok': true,
            'ssid': 'DIRECT-DQ-WIN',
            'psk': 'winpass123',
            'hostIp': '192.168.137.1',
            'port': 62004,
            'frequencyMhz': 5200,
          },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'OnePlus');

    final errors = <String>[];
    final failedFlashes = <TransferPhase>[];
    final sub = cubit.stream.listen((s) {
      if (s.errorMessage != null) errors.add(s.errorMessage!);
      if (s.model.phase == TransferPhase.failed) {
        failedFlashes.add(s.model.phase);
      }
    });
    addTearDown(sub.cancel);

    await cubit.sendToPeer(winPeer, paths: [sampleFile.path]);

    expect(fakeSender.lastTargetIp, '192.168.1.99');
    expect(cubit.state.model.phase, TransferPhase.done);
    expect(errors, isEmpty);
    expect(failedFlashes, isEmpty);
  });

  test('Android to Windows fallback from peer-host direct5gUnsupported flips cleanly to local Android 5GHz host without BLE stall or error flash', () async {
    final sampleFile = File('${tempDir.path}/flip_local_host.txt');
    await sampleFile.writeAsString('local-host-flip');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: true,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.android,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-AND5G',
      psk: 'and5gsecret',
      hostIp: '192.168.49.1',
      frequencyMhz: 5200,
    );

    // Bind a real loopback port so _probeLanHealthy succeeds when both LAN & BLE
    // are present, exercising lanTriggeredDirectP2p -> LAN explicit refusal -> skip BLE retry.
    final probeServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(probeServer.close);

    final winPeer = UnifiedPeer(
      peerId: 'win-peer-no5g-flip',
      name: 'Omar-Laptop',
      platform: PeerPlatform.windows,
      lanIp: '127.0.0.1',
      bleAddress: 'AA:BB:CC:DD:EE:73',
      port: probeServer.port,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: true,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
      lastSeenBle: DateTime.now(),
    );

    final actions = <String>[];
    final reverseFlags = <bool>[];
    final cubit = buildCubit(
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 22),
      }) async {
        actions.add(action);
        reverseFlags.add(reverseConnect);
        if (action == 'startHostAndWait') {
          return <String, dynamic>{
            'ok': false,
            'error': 'direct5gUnsupported',
          };
        }
        return <String, dynamic>{'ok': true};
      },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'Pixel 9 Pro');

    final reverseSetupFailed = Completer<Object>();
    fakeSender.triggerReverseListeningOnCustomSend = true;
    fakeSender.onFailReverseSetup = (err) {
      if (!reverseSetupFailed.isCompleted) reverseSetupFailed.complete(err);
    };
    fakeSender.onSendWithUpdate = (idx, onUpdate) async {
      if (idx == 1) {
        final err = await reverseSetupFailed.future.timeout(
          const Duration(seconds: 2),
        );
        onUpdate(
          TransferModel(
            status: err.toString(),
            phase: TransferPhase.failed,
          ),
        );
        throw TransferSendException(err.toString(), TransferPhase.failed);
      }
      onUpdate(
        TransferModel(
          status: 'Transfer Complete!',
          progress: 1.0,
          phase: TransferPhase.done,
        ),
      );
    };

    final errors = <String>[];
    final phases = <TransferPhase>[];
    final sub = cubit.stream.listen((s) {
      if (s.errorMessage != null) errors.add(s.errorMessage!);
      phases.add(s.model.phase);
    });
    addTearDown(sub.cancel);

    await cubit.sendToPeer(winPeer, paths: [sampleFile.path]);

    expect(actions, equals(['startHostAndWait', 'joinHost']));
    expect(reverseFlags, equals([true, true]));
    expect(fakeBridge.gattExchanges, isEmpty);
    expect(fakeBridge.startDirectHostCalls, 1);
    expect(cubit.state.model.phase, TransferPhase.done);
    expect(phases, isNot(contains(TransferPhase.failed)));
    expect(errors, isEmpty);
  });

  test('incoming joinHost failure sends fast joinFailed signal over LAN and shows clean connecting status', () async {
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.android,
    );
    fakeBridge.clientToReturn = null;

    final senderFp = List.filled(64, 'a').join();
    final sentControls = <Map<String, dynamic>>[];
    final joinFailedSent = Completer<void>();

    final cubit = buildCubit(
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 15),
      }) async {
        sentControls.add({
          'host': host,
          'port': port,
          'action': action,
          'expectedPeerFingerprint': expectedPeerFingerprint,
        });
        if (action == 'joinFailed' && !joinFailedSent.isCompleted) {
          joinFailedSent.complete();
        }
        return <String, dynamic>{'ok': true};
      },
    );
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'Pixel 9');
    await cubit.startReceiver();

    final seenStatuses = <String>[];
    final sub = cubit.stream.listen((s) {
      if (s.directLinkStatus != null) seenStatuses.add(s.directLinkStatus!);
    });
    addTearDown(sub.cancel);

    final resp = await fakeReceiver.capturedDirectControl!(
      DirectControlRequest(
        requestId: 'req-join-android-prompt',
        senderIp: '192.168.1.50',
        senderPeerId: 'win-sender-peer',
        senderDeviceName: 'Omar-PC',
        senderFingerprint: senderFp,
        action: 'joinHost',
        ssid: 'DIRECT-DQ-WIN',
        psk: 'secretpass',
        hostIp: '192.168.137.1',
        port: 45678,
        useReverseConnect: true,
        isIdentityVerified: true,
      ),
    );
    expect(resp['ok'], isTrue);
    await joinFailedSent.future.timeout(const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(
      seenStatuses.any(
        (s) => s.contains('Connecting directly to Omar-PC'),
      ),
      isTrue,
    );
    expect(sentControls, hasLength(1));
    expect(sentControls.first['host'], '192.168.1.50');
    expect(sentControls.first['action'], 'joinFailed');
    expect(sentControls.first['expectedPeerFingerprint'], senderFp);
    expect(cubit.state.isDirectLinkConnecting, isFalse);
  });

  test('sender receiving verified joinFailed aborts reverse wait immediately and falls back to Router LAN cleanly', () async {
    final sampleFile = File('${tempDir.path}/fast_join_fail.txt');
    await sampleFile.writeAsString('fast-fallback-payload');

    final peerFp = List.filled(64, 'b').join();
    final wrongFp = List.filled(64, 'c').join();

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.android,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-PIXEL',
      psk: 'pixel5gpass',
      hostIp: '192.168.49.1',
      frequencyMhz: 5200,
    );

    final winPeer = UnifiedPeer(
      peerId: 'win-peer-fastfail',
      name: 'Omar-PC',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.80',
      port: 62004,
      certFingerprint: peerFp,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: false,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    final controlActions = <String>[];
    final joinHostSent = Completer<void>();

    final cubit = buildCubit(
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 15),
      }) async {
        controlActions.add(action);
        if (action == 'joinHost' && !joinHostSent.isCompleted) {
          joinHostSent.complete();
        }
        return <String, dynamic>{'ok': true};
      },
    );
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'Pixel 9');
    await cubit.startReceiver();

    // Attempt 1 (reverse Direct) waits until failReverseSetup fires; attempt 2 (LAN) succeeds.
    final reverseWait = Completer<void>();
    fakeSender.triggerReverseListeningOnCustomSend = true;
    fakeSender.onFailReverseSetup = (err) {
      if (!reverseWait.isCompleted) reverseWait.completeError(err);
    };
    fakeSender.onSendWithUpdate = (idx, onUpdate) async {
      if (idx == 1) {
        await reverseWait.future;
        return;
      }
      onUpdate(
        TransferModel(
          status: 'Transfer Complete!',
          progress: 1.0,
          phase: TransferPhase.done,
        ),
      );
    };

    final errors = <String>[];
    final failedFlashes = <TransferPhase>[];
    final sub = cubit.stream.listen((s) {
      if (s.errorMessage != null) errors.add(s.errorMessage!);
      if (s.model.phase == TransferPhase.failed) {
        failedFlashes.add(s.model.phase);
      }
    });
    addTearDown(sub.cancel);

    final sendFuture = cubit.sendToPeer(winPeer, paths: [sampleFile.path]);
    await joinHostSent.future.timeout(const Duration(seconds: 2));

    final handler = fakeReceiver.capturedDirectControl!;
    // Unrelated peer must be ignored.
    final unrelatedResp = await handler(
      DirectControlRequest(
        requestId: 'req-unrelated',
        senderIp: '192.168.1.99',
        senderPeerId: 'other-peer-id',
        senderDeviceName: 'Stranger',
        senderFingerprint: wrongFp,
        action: 'joinFailed',
        isIdentityVerified: true,
      ),
    );
    expect(unrelatedResp['ok'], isFalse);
    expect(reverseWait.isCompleted, isFalse);

    // Mismatched fingerprint claiming active peerId must be ignored.
    final spoofFpResp = await handler(
      DirectControlRequest(
        requestId: 'req-wrong-fp',
        senderIp: '192.168.1.80',
        senderPeerId: winPeer.peerId,
        senderDeviceName: 'Omar-PC',
        senderFingerprint: wrongFp,
        action: 'joinFailed',
        isIdentityVerified: true,
      ),
    );
    expect(spoofFpResp['ok'], isFalse);
    expect(reverseWait.isCompleted, isFalse);

    // Valid verified joinFailed from active peer immediately aborts reverse wait.
    final validResp = await handler(
      DirectControlRequest(
        requestId: 'req-valid-fail',
        senderIp: '192.168.1.80',
        senderPeerId: winPeer.peerId,
        senderDeviceName: 'Omar-PC',
        senderFingerprint: peerFp,
        action: 'joinFailed',
        isIdentityVerified: true,
      ),
    );
    expect(validResp['ok'], isTrue);

    await sendFuture.timeout(const Duration(seconds: 3));
    expect(fakeSender.callCount, 2);
    expect(fakeSender.lastTargetIp, '192.168.1.80');
    expect(controlActions, equals(['joinHost']));
    expect(cubit.state.model.phase, TransferPhase.done);
    expect(errors, isEmpty);
    expect(failedFlashes, isEmpty);
  });

  test('received empty folder transfer is recorded cleanly in Transfer History', () async {
    HistoryService.directoryProvider = () async => tempDir;
    addTearDown(() => HistoryService.directoryProvider = null);

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'WinRxHistory');
    await cubit.startReceiver();

    fakeReceiver.lastReceivedMetadata = <String, dynamic>{
      'files': const <Map<String, dynamic>>[],
      'emptyDirs': const <String>['EmptyArchive/sub'],
    };

    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Receiving...',
        fileName: 'EmptyArchive',
        totalSize: 0.0,
        transferred: 0.0,
        progress: 0.0,
        phase: TransferPhase.receiving,
      ),
    );
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Transfer Complete!',
        fileName: 'EmptyArchive',
        totalSize: 0.0,
        transferred: 0.0,
        progress: 1.0,
        phase: TransferPhase.done,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));

    final entries = await HistoryService.loadHistory();
    expect(entries, isNotEmpty);
    expect(entries.first.fileName, 'EmptyArchive');
    expect(entries.first.direction, 'receive');
    expect(entries.first.status, 'success');
    expect(entries.first.fileSizeMB, 0.0);
  });

  test('dismissProgress preserves selectedPaths on incoming completion and clears on outgoing dismissal', () async {
    final sampleFile = File('${tempDir.path}/keep_selection.txt');
    await sampleFile.writeAsString('queued-outgoing');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: false,
      localPlatform: PeerPlatform.windows,
    );
    final lanPeer = UnifiedPeer(
      peerId: 'lan-peer-dismiss',
      name: 'LanPeer',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.95',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: false,
        directClientCapable: false,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'WinBox');
    await cubit.startReceiver();

    await cubit.addSelectedPaths([sampleFile.path], showLoading: false);
    expect(cubit.state.selectedPaths, equals([sampleFile.path]));

    // 1. Incoming receive completes -> dismissProgress must NOT wipe outgoing selection.
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Receiving...',
        fileName: 'incoming.png',
        totalSize: 1.0,
        transferred: 0.5,
        progress: 0.5,
        phase: TransferPhase.receiving,
      ),
    );
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Transfer Complete!',
        fileName: 'incoming.png',
        totalSize: 1.0,
        transferred: 1.0,
        progress: 1.0,
        phase: TransferPhase.done,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(cubit.state.isLastTransferIncoming, isTrue);

    cubit.dismissProgress();
    expect(cubit.state.showProgressView, isFalse);
    expect(cubit.state.selectedPaths, equals([sampleFile.path]));

    // 2. Outgoing send succeeds -> dismissProgress clears outgoing state cleanly.
    fakeSender.onSendWithUpdate = (idx, onUpdate) async {
      onUpdate(
        TransferModel(
          status: 'Transfer Complete!',
          progress: 1.0,
          phase: TransferPhase.done,
        ),
      );
    };
    await cubit.sendToPeer(lanPeer);
    expect(cubit.state.isLastTransferIncoming, isFalse);
    expect(cubit.state.model.phase, TransferPhase.done);

    cubit.dismissProgress();
    expect(cubit.state.showProgressView, isFalse);
    expect(cubit.state.selectedPaths, isEmpty);
  });

  test('multi-client Windows Mobile Hotspot picks newly joined peer IP instead of pre-existing client', () async {
    final sampleFile = File('${tempDir.path}/multi_client_hotspot.txt');
    await sampleFile.writeAsString('multi-client-ok');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'MyLaptopHotspot',
      psk: 'hotspotpass123',
      hostIp: '192.168.137.1',
      frequencyMhz: 5200,
    );
    // An unrelated tablet is already connected before our peer joins.
    fakeBridge.hostClientsToReturn = const ['192.168.137.10'];

    final androidPeer = UnifiedPeer(
      peerId: 'android-peer-multiclient',
      name: 'Galaxy S25',
      platform: PeerPlatform.android,
      lanIp: '192.168.1.74',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: false,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenLan: DateTime.now(),
    );

    final cubit = buildCubit(
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 15),
      }) async {
        // Simulate our Android peer joining the hotspot right after receiving joinHost.
        fakeBridge.hostClientsToReturn = const [
          '192.168.137.10',
          '192.168.137.55',
        ];
        return <String, dynamic>{'ok': true};
      },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'Omar-Laptop');

    await cubit.sendToPeer(androidPeer, paths: [sampleFile.path]);

    expect(fakeSender.lastTargetIp, '192.168.137.55');
    expect(cubit.state.model.phase, TransferPhase.done);
  });

  test('removeSelectedPath cleans up both selectedPaths and selectedPathsIsDir', () async {
    final subDir = Directory('${tempDir.path}/FolderA')..createSync();
    final sampleFile = File('${tempDir.path}/fileA.txt')..writeAsStringSync('a');

    final cubit = buildCubit();
    addTearDown(cubit.close);

    await cubit.addSelectedPaths(
      [subDir.path, sampleFile.path],
      showLoading: false,
    );
    expect(cubit.state.selectedPathsIsDir[subDir.path], isTrue);
    expect(cubit.state.selectedPathsIsDir[sampleFile.path], isFalse);

    cubit.removeSelectedPath(subDir.path);
    expect(cubit.state.selectedPaths, equals([sampleFile.path]));
    expect(cubit.state.selectedPathsIsDir.containsKey(subDir.path), isFalse);
    expect(cubit.state.selectedPathsIsDir[sampleFile.path], isFalse);
  });

  test('same-OS Android->Android local-host to peer-host fallback sends reverseConnect=false (not stale plan.useReverseConnect)', () async {
    final sampleFile = File('${tempDir.path}/same_os_flip1.txt')..writeAsStringSync('flip1');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.android,
    );
    // Local 5GHz host fails -> must flip to peer host with reverseConnect=false.
    fakeBridge.hostToReturn = null;
    fakeBridge.clientToReturn = const DirectClientConnection(
      localIp: '192.168.49.2',
      gatewayIp: '192.168.49.1',
      frequencyMhz: 5200,
    );

    // Choose peerId > localPeerId (zzzz...) so SmartLinkEvaluator starts with
    // shouldLocalHostDirectGroup = true AND plan.useReverseConnect = true.
    final androidPeer = UnifiedPeer(
      peerId: 'zzzzzzzzzzzzzzzz',
      name: 'OtherAndroid',
      platform: PeerPlatform.android,
      lanIp: '192.168.1.90',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: true,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenLan: DateTime.now(),
    );

    bool? observedStartHostReverseConnect;
    final cubit = buildCubit(
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 22),
      }) async {
        if (action == 'startHostAndWait') {
          observedStartHostReverseConnect = reverseConnect;
          return <String, dynamic>{
            'ok': true,
            'ssid': 'DIRECT-DQ-OTHER',
            'psk': 'pass12345',
            'hostIp': '192.168.49.1',
            'port': 62004,
            'frequencyMhz': 5200,
          };
        }
        return <String, dynamic>{'ok': true};
      },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'LocalAndroid');

    await cubit.sendToPeer(androidPeer, paths: [sampleFile.path]);

    expect(observedStartHostReverseConnect, isFalse);
    expect(fakeSender.lastListenReverse, isFalse);
    expect(cubit.state.model.phase, TransferPhase.done);
  });

  test('same-OS Android->Android peer-host to local-host fallback enables reverseConnect=true instead of hanging on empty hostClients', () async {
    final sampleFile = File('${tempDir.path}/same_os_flip2.txt')..writeAsStringSync('flip2');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.android,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-LOCAL',
      psk: 'local5gpass',
      hostIp: '192.168.49.1',
      frequencyMhz: 5200,
    );
    // Android always returns [] from getDirectHostClients().
    fakeBridge.hostClientsToReturn = const [];

    // Choose peerId < localPeerId (0000...) so SmartLinkEvaluator starts with
    // shouldLocalHostDirectGroup = false AND plan.useReverseConnect = false.
    final androidPeer = UnifiedPeer(
      peerId: '0000000000000001',
      name: 'PeerAndroid',
      platform: PeerPlatform.android,
      lanIp: '192.168.1.91',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: true,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenLan: DateTime.now(),
    );

    bool? observedJoinHostReverse;
    final cubit = buildCubit(
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 22),
      }) async {
        if (action == 'startHostAndWait') {
          return <String, dynamic>{'ok': false, 'error': 'direct5gUnsupported'};
        }
        if (action == 'joinHost') {
          observedJoinHostReverse = reverseConnect;
        }
        return <String, dynamic>{'ok': true};
      },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'LocalAndroid');
    fakeSender.triggerReverseListeningOnCustomSend = true;

    await cubit.sendToPeer(androidPeer, paths: [sampleFile.path]);

    expect(fakeSender.lastListenReverse, isTrue);
    expect(observedJoinHostReverse, isTrue);
    expect(cubit.state.model.phase, TransferPhase.done);
  });

  test('BLE startHostAndWait honors allow24GhzFallback=!senderCanHost5g and sends hostFailed when 5GHz host fails', () async {
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: true,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.hostToReturn = null;
    fakeBridge.gattResponse = {'ok': true};

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'WinHost');
    await cubit.startReceiver();

    // Register sender peer advertising 5GHz host capability over BLE.
    registry.upsertBleBeacon(
      const BleBeaconPayload(
        caps: PeerCapabilities(
          tlsSupported: true,
          direct5gHostCapable: true,
          directClientCapable: true,
          multiStreamSupported: true,
          platform: PeerPlatform.android,
        ),
        peerId: 'abcd1234abcd1234',
        fingerprintPrefix: '1111222233334444',
        transferPort: 62004,
        sessionNonce: 1,
      ),
      bleAddress: 'AA:BB:CC:DD:EE:01',
      deviceName: 'Pixel5G',
    );

    fakeBridge.controller.add(
      const DirectGattLinkRequestEvent(
        requestId: 'ble-req-5g',
        peerId: 'abcd1234abcd1234',
        peerName: 'Pixel5G',
        action: 'startHostAndWait',
        sourceBleAddress: 'AA:BB:CC:DD:EE:01',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(fakeBridge.lastAllow24GhzFallback, isFalse);
    expect(
      fakeBridge.gattExchanges.any(
        (m) =>
            (m['payload'] as Map)['action'] == 'hostFailed' &&
            (m['payload'] as Map)['error'] == 'direct5gUnsupported',
      ),
      isTrue,
    );
  });

  test('single pre-existing hotspot client is NOT short-circuited before real peer joins', () async {
    final sampleFile = File('${tempDir.path}/hotspot_wait_new.txt')..writeAsStringSync('wait-new');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'MyWinHotspot',
      psk: 'hotspotpass',
      hostIp: '192.168.137.1',
      frequencyMhz: 5200,
    );
    // 1 unrelated tablet already connected before transfer begins.
    fakeBridge.hostClientsToReturn = const ['192.168.137.10'];

    final androidPeer = UnifiedPeer(
      peerId: 'android-peer-wait-new',
      name: 'Pixel',
      platform: PeerPlatform.android,
      lanIp: '192.168.1.92',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: false,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenLan: DateTime.now(),
    );

    final cubit = buildCubit(
      hostedClientProber: (ip, port, {expectedFingerprint, expectedFingerprintPrefix}) async =>
          false,
      existingClientProbeGrace: const Duration(seconds: 5),
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 15),
      }) async {
        // Real peer joins 350ms AFTER joinHost — previously tick 0 immediately
        // returned pre-existing 192.168.137.10!
        Future<void>.delayed(const Duration(milliseconds: 350), () {
          fakeBridge.hostClientsToReturn = const [
            '192.168.137.10',
            '192.168.137.88',
          ];
        });
        return <String, dynamic>{'ok': true};
      },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'WinHost');

    await cubit.sendToPeer(androidPeer, paths: [sampleFile.path]);

    expect(fakeSender.lastTargetIp, '192.168.137.88');
    expect(cubit.state.model.phase, TransferPhase.done);
  });

  test('Direct control rejects unauthorized LAN teardown and unsigned untrusted BLE EvilAP joinHost on Windows', () async {
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: true,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-HOST',
      psk: 'pass12345',
      hostIp: '192.168.137.1',
      frequencyMhz: 5200,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'WinVictim');
    await cubit.startReceiver();

    final ownerFp = List.filled(64, 'a').join();
    final attackerFp = List.filled(64, 'f').join();
    final handler = fakeReceiver.capturedDirectControl!;

    // 1. Unsigned untrusted BLE joinHost from an unseen peer (even spoofing
    // DIRECT-DQ-EVIL1 with reverseConnect=true) MUST be blocked on Windows
    // and immediately report joinFailed when sourceBleAddress is known.
    fakeBridge.gattResponse = {'ok': true};
    fakeBridge.controller.add(
      DirectGattLinkRequestEvent(
        requestId: 'evil-req',
        peerId: 'ble-attacker',
        peerName: 'EvilPhone',
        action: 'joinHost',
        ssid: 'DIRECT-DQ-EVIL1',
        psk: '12345678',
        useReverseConnect: true,
        reverseToken: 'tok-evil',
        peerFingerprint: attackerFp,
        sourceBleAddress: 'DE:AD:BE:EF:00:01',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(fakeBridge.connectClientCalls, 0);
    expect(
      fakeBridge.gattExchanges.any(
        (m) =>
            (m['payload'] as Map)['action'] == 'joinFailed' &&
            (m['payload'] as Map)['targetRequestId'] == 'evil-req',
      ),
      isTrue,
    );

    // 1b. Legitimate Android 16 5GHz LOHS (`AndroidShare_8421`) from a peer
    // discovered on the local BLE radar with matching fingerprintPrefix +
    // reverseConnect + reverseToken IS allowed on Windows.
    final legitFp = '1122334455667788${List.filled(48, 'b').join()}';
    registry.upsertBleBeacon(
      const BleBeaconPayload(
        caps: PeerCapabilities(
          tlsSupported: true,
          direct5gHostCapable: true,
          directClientCapable: true,
          multiStreamSupported: true,
          platform: PeerPlatform.android,
        ),
        peerId: 'a16peer000000001',
        fingerprintPrefix: '1122334455667788',
        transferPort: 62004,
        sessionNonce: 2,
      ),
      bleAddress: 'AA:BB:CC:DD:EE:16',
      deviceName: 'PixelAndroid16',
    );
    fakeBridge.controller.add(
      DirectGattLinkRequestEvent(
        requestId: 'a16-req',
        peerId: 'a16peer000000001',
        peerName: 'PixelAndroid16',
        action: 'joinHost',
        ssid: 'AndroidShare_8421',
        psk: 'lohspass1234',
        hostIp: '192.168.179.1',
        port: 45123,
        useReverseConnect: true,
        reverseToken: 'tok-a16',
        peerFingerprint: legitFp,
        sourceBleAddress: 'AA:BB:CC:DD:EE:16',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(fakeBridge.connectClientCalls, 1);
    expect(fakeReceiver.reverseCalls, hasLength(1));

    // 2. Owner starts a hosted Direct session.
    final startResp = await handler(
      DirectControlRequest(
        requestId: 'req-owner',
        senderIp: '192.168.1.50',
        senderPeerId: 'owner-peer',
        senderDeviceName: 'OwnerPhone',
        senderFingerprint: ownerFp,
        action: 'startHostAndWait',
        isIdentityVerified: true,
      ),
    );
    expect(startResp['ok'], isTrue);
    fakeBridge.stopDirectCalled = false;

    // 3. Different peer attempting LAN teardown MUST be rejected.
    final badTeardown = await handler(
      DirectControlRequest(
        requestId: 'req-dos',
        senderIp: '192.168.1.99',
        senderPeerId: 'attacker-peer',
        senderDeviceName: 'Attacker',
        senderFingerprint: attackerFp,
        action: 'teardown',
        isIdentityVerified: true,
      ),
    );
    expect(badTeardown['ok'], isFalse);
    expect(badTeardown['error'], 'unauthorizedTeardown');
    expect(fakeBridge.stopDirectCalled, isFalse);

    // 4. Legitimate owner teardown succeeds cleanly.
    final okTeardown = await handler(
      DirectControlRequest(
        requestId: 'req-owner-end',
        senderIp: '192.168.1.50',
        senderPeerId: 'owner-peer',
        senderDeviceName: 'OwnerPhone',
        senderFingerprint: ownerFp,
        action: 'teardown',
        isIdentityVerified: true,
      ),
    );
    expect(okTeardown['ok'], isTrue);
    expect(fakeBridge.stopDirectCalled, isTrue);
  });

  test('external files after completed send auto-dismiss progress without losing selection, cancelReceiving clears isReceivingActive, and retryLastSend resends', () async {
    final file1 = File('${tempDir.path}/first_out.txt')..writeAsStringSync('1');
    final file2 = File('${tempDir.path}/shared_after.txt')..writeAsStringSync('2');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: false,
      localPlatform: PeerPlatform.windows,
    );
    final peer = UnifiedPeer(
      peerId: 'lan-peer-ux',
      name: 'PeerUX',
      platform: PeerPlatform.windows,
      lanIp: '192.168.1.70',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: false,
        directClientCapable: false,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenLan: DateTime.now(),
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'WinBox');
    await cubit.startReceiver();

    // 1. Outgoing send fails -> canRetryLastSend becomes true -> retryLastSend succeeds.
    fakeSender.onSendWithUpdate = (idx, onUpdate) async {
      if (idx == 1) {
        onUpdate(
          TransferModel(
            status: 'Connection lost',
            phase: TransferPhase.failed,
          ),
        );
        throw const TransferSendException('Connection lost', TransferPhase.failed);
      }
      onUpdate(
        TransferModel(
          status: 'Transfer Complete!',
          progress: 1.0,
          phase: TransferPhase.done,
        ),
      );
    };
    await cubit.sendToPeer(peer, paths: [file1.path]);
    expect(cubit.state.canRetryLastSend, isTrue);
    expect(cubit.state.showProgressView, isTrue);

    await cubit.retryLastSend();
    expect(fakeSender.callCount, 2);
    expect(cubit.state.model.phase, TransferPhase.done);
    expect(cubit.state.canRetryLastSend, isFalse);

    // 2. While sitting on completed send (showProgressView=true), sharing a new file
    // auto-dismisses the completed progress screen and preserves the newly shared file.
    await cubit.addExternalFiles([file2.path]);
    expect(cubit.state.showProgressView, isFalse);
    expect(cubit.state.selectedPaths, equals([file2.path]));

    // Calling dismissProgress afterward must NEVER wipe newly queued selectedPaths.
    cubit.dismissProgress();
    expect(cubit.state.selectedPaths, equals([file2.path]));

    // 3. Active receive blocks sendToPeer, and cancelReceiving clears isReceivingActive synchronously.
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Receiving...',
        fileName: 'in.bin',
        totalSize: 5.0,
        transferred: 1.0,
        progress: 0.2,
        phase: TransferPhase.receiving,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(cubit.state.isReceivingActive, isTrue);

    final callsBeforeBlockedSend = fakeSender.callCount;
    await cubit.sendToPeer(peer, paths: [file2.path]);
    expect(fakeSender.callCount, callsBeforeBlockedSend);

    cubit.cancelReceiving();
    expect(cubit.state.isReceivingActive, isFalse);
    expect(cubit.state.model.phase, TransferPhase.cancelled);

    // Terminal cancelled update from receiver must still log cancelled receive
    // into HistoryService even though cancelReceiving() cleared isReceivingActive.
    final beforeHistoryCount = (await HistoryService.loadHistory()).length;
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Transfer Cancelled',
        fileName: 'in.bin',
        totalSize: 5.0,
        transferred: 1.0,
        progress: 0.2,
        phase: TransferPhase.cancelled,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    final historyAfterCancel = await HistoryService.loadHistory();
    expect(historyAfterCancel.length, greaterThan(beforeHistoryCount));
    expect(historyAfterCancel.first.direction, 'receive');
    expect(historyAfterCancel.first.status, 'cancelled');
    expect(historyAfterCancel.first.fileName, 'in.bin');
  });

  test('auth request flags older same-name trusted key and resolveAuth can replace it cleanly', () async {
    final olderFp = '04ae269d98e8${'a' * 52}';
    final newerFp = '4ea9e07e1829${'b' * 52}';
    final otherFp = '999988887777${'c' * 52}';

    await trustedService.trustDevice(
      peerId: '04ae269d98e80001',
      displayName: 'OnePlus CPH2647',
      certFingerprint: olderFp,
      platform: 'android',
    );
    await trustedService.trustDevice(
      peerId: '9999888877776666',
      displayName: 'Studio Desktop',
      certFingerprint: otherFp,
      platform: 'windows',
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'WinBox');
    await cubit.startReceiver();

    final authHandler = fakeReceiver.capturedAuthV2!;
    final authFuture = authHandler(
      TransferAuthRequest(
        senderIp: '192.168.1.44',
        senderDeviceName: 'OnePlus CPH2647',
        fileCount: 1,
        totalSizeMB: 3.5,
        senderPeerId: '4ea9e07e18290002',
        senderFingerprint: newerFp,
        isTls: true,
        isIdentityVerified: true,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final req = cubit.state.authRequest;
    expect(req, isNotNull);
    expect(req!.senderPeerId, '4ea9e07e18290002');
    expect(req.isTls, isTrue);
    expect(req.isTrustedPeer, isFalse);
    expect(req.isFingerprintMismatch, isFalse);
    expect(req.hasSameNameTrustedPeer, isTrue);

    await cubit.resolveAuth(
      true,
      trustPeer: true,
      replaceSameNamePeers: true,
    );
    expect(await authFuture, isTrue);

    final ids = cubit.state.trustedDevices.map((d) => d.peerId).toSet();
    expect(ids, equals({'4ea9e07e18290002', '9999888877776666'}));
  });

  test('waits for pending final ACK before stopping hosted Direct session on TransferPhase.done', () async {
    final eventLog = <String>[];
    final finalAckGate = Completer<void>();
    fakeBridge.sharedEventOrderLog = eventLog;
    fakeReceiver.sharedEventOrderLog = eventLog;
    fakeReceiver.onWaitForPendingFinalAck = () => finalAckGate.future;

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.android,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'OnePlus CPH2647');
    await cubit.startReceiver();

    final handler = fakeReceiver.capturedDirectControl!;
    final controlResp = await handler(
      const DirectControlRequest(
        requestId: 'req-done-order-1',
        senderIp: '192.168.1.50',
        senderPeerId: 'win-sender-peer-1',
        senderDeviceName: 'Omar-PC',
        action: 'startHostAndWait',
        isIdentityVerified: true,
      ),
    );
    expect(controlResp['ok'], isTrue);

    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Receiving...',
        fileName: 'app.apk',
        totalSize: 21.9,
        transferred: 10.0,
        progress: 0.45,
        phase: TransferPhase.receiving,
      ),
    );
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Transfer Complete!',
        fileName: 'app.apk',
        totalSize: 21.9,
        transferred: 21.9,
        progress: 1.0,
        avgSpeed: '63.61',
        totalTime: '0.3',
        phase: TransferPhase.done,
      ),
    );
    fakeReceiver.capturedOnDone?.call();

    await Future<void>.delayed(const Duration(milliseconds: 40));

    // UI transitions to TransferPhase.done immediately, while hosted Direct AP
    // stays up until Sender receives "s":"d" and closes controlSocket.
    expect(cubit.state.model.phase, TransferPhase.done);
    expect(cubit.state.isReceivingActive, isFalse);
    expect(cubit.state.showProgressView, isTrue);
    expect(fakeBridge.stopDirectCalled, isFalse);

    finalAckGate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(
      eventLog,
      containsAllInOrder([
        'waitForPendingFinalAck_start',
        'waitForPendingFinalAck_end',
        'stopDirectSession',
      ]),
    );
    expect(fakeBridge.stopDirectCalled, isTrue);
  });

  test('stale pending final ACK never tears down a newly started hosted Direct session', () async {
    final firstAckGate = Completer<void>();
    var ackCall = 0;
    fakeReceiver.onWaitForPendingFinalAck = () {
      ackCall++;
      if (ackCall == 1) return firstAckGate.future;
      return Future<void>.value();
    };

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.android,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'OnePlus CPH2647');
    await cubit.startReceiver();

    final handler = fakeReceiver.capturedDirectControl!;
    expect(
      (await handler(
        const DirectControlRequest(
          requestId: 'req-epoch-1',
          senderIp: '192.168.1.50',
          senderPeerId: 'win-sender-peer-1',
          senderDeviceName: 'Omar-PC',
          action: 'startHostAndWait',
          isIdentityVerified: true,
        ),
      ))['ok'],
      isTrue,
    );

    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Receiving...',
        fileName: 'a.apk',
        totalSize: 5.0,
        transferred: 2.0,
        progress: 0.4,
        phase: TransferPhase.receiving,
      ),
    );
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Transfer Complete!',
        fileName: 'a.apk',
        totalSize: 5.0,
        transferred: 5.0,
        progress: 1.0,
        phase: TransferPhase.done,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(fakeBridge.stopDirectCalled, isFalse);

    // Explicit teardown for session 1 and immediate start of session 2.
    expect(
      (await handler(
        const DirectControlRequest(
          requestId: 'req-teardown-1',
          senderIp: '192.168.1.50',
          senderPeerId: 'win-sender-peer-1',
          senderDeviceName: 'Omar-PC',
          action: 'teardown',
          isIdentityVerified: true,
        ),
      ))['ok'],
      isTrue,
    );
    fakeBridge.stopDirectCalled = false;

    expect(
      (await handler(
        const DirectControlRequest(
          requestId: 'req-epoch-2',
          senderIp: '192.168.1.50',
          senderPeerId: 'win-sender-peer-1',
          senderDeviceName: 'Omar-PC',
          action: 'startHostAndWait',
          isIdentityVerified: true,
        ),
      ))['ok'],
      isTrue,
    );

    // Old ACK waiter resolving late must NOT stop session 2!
    firstAckGate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(fakeBridge.stopDirectCalled, isFalse);
  });

  test('cancelReceiving drops late finalizing frames while receiver is cancelled', () async {
    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'PhoneRx');
    await cubit.startReceiver();

    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Receiving files...',
        fileName: 'First-term',
        totalSize: 2560.0,
        transferred: 1380.0,
        progress: 0.54,
        phase: TransferPhase.receiving,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(cubit.state.isReceivingActive, isTrue);

    fakeReceiver.fakeIsActiveTransferCancelled = true;
    cubit.cancelReceiving();
    expect(cubit.state.isReceivingActive, isFalse);
    expect(cubit.state.model.phase, TransferPhase.cancelled);

    // A stale "Finishing up..." frame arriving after cancelReceiving() must be
    // dropped and must NOT flip isReceivingActive back to true.
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Finishing up...',
        fileName: 'First-term',
        totalSize: 2560.0,
        transferred: 1380.0,
        progress: 1.0,
        phase: TransferPhase.finalizing,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(cubit.state.isReceivingActive, isFalse);
    expect(cubit.state.model.phase, TransferPhase.cancelled);
    expect(cubit.state.model.status, isNot(contains('Finishing up')));
  });

  test('startHostAndWait honors explicit senderCanHost5g even when sender is absent from PeerRegistry', () async {
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.android,
    );
    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'OnePlus');
    await cubit.startReceiver();

    final handler = fakeReceiver.capturedDirectControl!;
    // Note: 'unknown-win-peer' is NOT registered in PeerRegistry yet.
    final resp = await handler(
      const DirectControlRequest(
        requestId: 'req-5g-hint-1',
        senderIp: '192.168.1.50',
        senderPeerId: 'unknown-win-peer',
        senderDeviceName: 'Omar-PC',
        action: 'startHostAndWait',
        senderCanHost5g: true,
        isIdentityVerified: true,
      ),
    );
    expect(resp['ok'], isTrue);
    expect(fakeBridge.lastPrefer5Ghz, isTrue);
    expect(fakeBridge.lastAllow24GhzFallback, isFalse);
  });

  test('CRITICAL Refutation: cancelSending during pending startDirectHost does not corrupt canHostDirect5g, fail over to peer, or transmit cancelled files', () async {
    final sampleFile = File('${tempDir.path}/cancel_during_host.txt');
    await sampleFile.writeAsString('never-send-after-cancel');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    final hostGate = Completer<DirectHostInfo?>();
    fakeBridge.onStartDirectHost = () => hostGate.future;

    final controlCalls = <String>[];
    final cubit = buildCubit(
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 22),
      }) async {
        controlCalls.add(action);
        if (action == 'joinHost') {
          fakeBridge.hostClientsToReturn = const ['192.168.137.88'];
        }
        return <String, dynamic>{
          'ok': true,
          'ssid': 'AndroidShare_ROGUE',
          'psk': 'secret1234',
          'hostIp': '192.168.43.1',
          'port': 62004,
        };
      },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'Omar-PC');

    final androidPeer = UnifiedPeer(
      peerId: 'android-peer-cancel-host',
      name: 'OnePlus',
      platform: PeerPlatform.android,
      lanIp: '192.168.1.60',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: true,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenLan: DateTime.now(),
    );

    final sendFuture = cubit.sendToPeer(androidPeer, paths: [sampleFile.path]);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(fakeBridge.startDirectHostCalls, 1);

    // User cancels while Windows Mobile Hotspot is still starting.
    cubit.cancelSending();
    // Native stop_session aborts start_host and returns null.
    hostGate.complete(null);
    await sendFuture;
    await Future<void>.delayed(const Duration(milliseconds: 40));

    // Must NOT have called startHostAndWait, connectDirectClient, or sendData!
    expect(controlCalls, isEmpty);
    expect(fakeBridge.connectClientCalls, 0);
    expect(fakeSender.callCount, 0);
    expect(cubit.state.isTransferring, isFalse);
    expect(cubit.state.isDirectLinkConnecting, isFalse);

    // Subsequent send must still treat Windows as 5GHz host capable (not corrupted!).
    fakeBridge.onStartDirectHost = null;
    fakeBridge.hostClientsToReturn = const <String>[];
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-WIN5G',
      psk: 'secret123456',
      hostIp: '192.168.137.1',
      frequencyMhz: 5200,
    );
    await cubit.sendToPeer(androidPeer, paths: [sampleFile.path]);
    expect(fakeBridge.startDirectHostCalls, 2);
    expect(controlCalls, equals(['joinHost']));
  });

  test('HIGH Refutation: local 5GHz host failure falling back to peer BLE startHostAndWait sends senderCanHost5g=false (not stale true)', () async {
    final sampleFile = File('${tempDir.path}/stale_5g_ble.txt');
    await sampleFile.writeAsString('ble-fallback-24g');

    final remoteFp = List.filled(64, 'a').join();
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: true,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.hostToReturn = null;
    fakeBridge.gattResponse = {'ok': true, 'fp': remoteFp};
    fakeBridge.clientToReturn = const DirectClientConnection(
      localIp: '192.168.43.19',
      gatewayIp: '192.168.43.1',
      frequencyMhz: 5180,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'Omar-PC');

    final bleAndroidPeer = UnifiedPeer(
      peerId: 'android-ble-stale5g',
      name: 'OnePlus',
      platform: PeerPlatform.android,
      bleAddress: 'AA:BB:CC:11:22:33',
      fingerprintPrefix: remoteFp.substring(0, 16),
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: true,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenBle: DateTime.now(),
    );

    final sendFuture = cubit.sendToPeer(bleAndroidPeer, paths: [sampleFile.path]);
    await Future<void>.delayed(const Duration(milliseconds: 40));

    expect(fakeBridge.gattExchanges, hasLength(1));
    final payload =
        fakeBridge.gattExchanges.first['payload'] as Map<String, dynamic>;
    expect(payload['action'], 'startHostAndWait');
    // Crucial: local 5GHz host already failed -> must advertise false!
    expect(payload['senderCanHost5g'], isFalse);

    fakeBridge.controller.add(
      DirectGattLinkRequestEvent(
        requestId: payload['requestId'] as String,
        peerId: bleAndroidPeer.peerId,
        peerName: bleAndroidPeer.name,
        peerFingerprint: remoteFp,
        action: 'hostReady',
        ssid: 'AndroidShare_5G',
        psk: 'pass1234',
        hostIp: '192.168.43.1',
        port: 62004,
        frequencyMhz: 5180,
      ),
    );
    await sendFuture;
    expect(fakeSender.callCount, 1);
  });

  test('HIGH Refutation: overlapping receive during final-ACK linger does not permanently lock _scheduledHostedStopEpoch', () async {
    final firstAckGate = Completer<void>();
    int ackWaitCalls = 0;
    fakeReceiver.onWaitForPendingFinalAck = () async {
      ackWaitCalls++;
      if (ackWaitCalls == 1) {
        await firstAckGate.future;
      }
    };
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.android,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'PhoneRx');
    await cubit.startReceiver();

    final handler = fakeReceiver.capturedDirectControl!;
    expect(
      (await handler(
        const DirectControlRequest(
          requestId: 'req-overlap-1',
          senderIp: '192.168.1.50',
          senderPeerId: 'win-sender-overlap',
          senderDeviceName: 'Omar-PC',
          action: 'startHostAndWait',
          isIdentityVerified: true,
        ),
      ))['ok'],
      isTrue,
    );

    // Transfer 1 runs and finishes -> enters final-ACK linger.
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Receiving...',
        fileName: 't1.bin',
        totalSize: 5.0,
        transferred: 2.0,
        progress: 0.4,
        phase: TransferPhase.receiving,
      ),
    );
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Transfer Complete!',
        fileName: 't1.bin',
        totalSize: 5.0,
        transferred: 5.0,
        progress: 1.0,
        phase: TransferPhase.done,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));

    // Transfer 2 starts on the same epoch while Transfer 1's ACK linger is still open.
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Receiving...',
        fileName: 't2.bin',
        totalSize: 5.0,
        transferred: 1.0,
        progress: 0.2,
        phase: TransferPhase.receiving,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(cubit.state.isReceivingActive, isTrue);

    // Transfer 1's linger completes while Transfer 2 is active -> must NOT stop AP yet.
    firstAckGate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(fakeBridge.stopDirectCalled, isFalse);

    // Transfer 2 finishes -> MUST now tear down hosted Direct AP (not permanently locked!).
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Transfer Complete!',
        fileName: 't2.bin',
        totalSize: 5.0,
        transferred: 5.0,
        progress: 1.0,
        phase: TransferPhase.done,
      ),
    );
    for (int i = 0; i < 40 && !fakeBridge.stopDirectCalled; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(fakeBridge.stopDirectCalled, isTrue);
  });

  test('HIGH Refutation: AuthDialog decline on Windows->Android joinHost tears down Direct Wi-Fi immediately instead of staying busy', () async {
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.android,
    );
    fakeBridge.clientToReturn = const DirectClientConnection(
      localIp: '192.168.137.50',
      gatewayIp: '192.168.137.1',
      frequencyMhz: 5200,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'PhoneRx');
    await cubit.startReceiver();

    // Windows hosts 5GHz and sends joinHost (useReverseConnect: false) to Android.
    final handler = fakeReceiver.capturedDirectControl!;
    expect(
      (await handler(
        const DirectControlRequest(
          requestId: 'req-join-decline',
          senderIp: '192.168.1.50',
          senderPeerId: 'win-sender-decline',
          senderDeviceName: 'Omar-PC',
          action: 'joinHost',
          ssid: 'DIRECT-DQ-WIN5G',
          psk: 'secret1234',
          hostIp: '192.168.137.1',
          useReverseConnect: false,
          isIdentityVerified: true,
        ),
      ))['ok'],
      isTrue,
    );
    await Future<void>.delayed(const Duration(milliseconds: 40));

    // AuthDialog opens, user taps Decline, Receiver emits "Transfer Rejected".
    final authFuture = fakeReceiver.capturedAuthV2!(
      const TransferAuthRequest(
        senderIp: '192.168.137.1',
        senderDeviceName: 'Omar-PC',
        fileCount: 1,
        totalSizeMB: 10.0,
        senderPeerId: 'win-sender-decline',
        isTls: true,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(cubit.state.authRequest, isNotNull);

    await cubit.resolveAuth(false);
    expect(await authFuture, isFalse);
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Transfer Rejected',
        phase: TransferPhase.idle,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // Android must immediately release WifiNetworkSpecifier instead of staying busy for 35s!
    expect(fakeBridge.stopDirectCalled, isTrue);
  });

  test('HIGH Refutation: stale _waitForHostedClientAndReverseAccept from session 1 never tears down session 2 hotspot', () async {
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.hostClientsToReturn = const <String>[];

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'Omar-PC');
    await cubit.startReceiver();

    final handler = fakeReceiver.capturedDirectControl!;
    // Session 1 starts reverse-connect hosted Direct session (spawns _waitForHostedClientAndReverseAccept).
    expect(
      (await handler(
        const DirectControlRequest(
          requestId: 'req-rev-s1',
          senderIp: '192.168.1.60',
          senderPeerId: 'android-s1',
          senderDeviceName: 'Phone1',
          action: 'startHostAndWait',
          port: 45678,
          useReverseConnect: true,
          isIdentityVerified: true,
        ),
      ))['ok'],
      isTrue,
    );

    // Teardown session 1 and immediately start session 2 within the 250ms poll sleep.
    expect(
      (await handler(
        const DirectControlRequest(
          requestId: 'req-rev-td1',
          senderIp: '192.168.1.60',
          senderPeerId: 'android-s1',
          senderDeviceName: 'Phone1',
          action: 'teardown',
          isIdentityVerified: true,
        ),
      ))['ok'],
      isTrue,
    );
    fakeBridge.stopDirectCalled = false;

    expect(
      (await handler(
        const DirectControlRequest(
          requestId: 'req-rev-s2',
          senderIp: '192.168.1.61',
          senderPeerId: 'android-s2',
          senderDeviceName: 'Phone2',
          action: 'startHostAndWait',
          port: 45679,
          useReverseConnect: false,
          isIdentityVerified: true,
        ),
      ))['ok'],
      isTrue,
    );

    // Wait >350ms so session 1's 250ms polling loop wakes up and sees epoch mismatch.
    await Future<void>.delayed(const Duration(milliseconds: 380));
    expect(fakeBridge.stopDirectCalled, isFalse);
  });

  test('CRITICAL R2 Refutation: cancelSending during Direct-to-LAN fallback teardown does NOT fall through to sendViaLan', () async {
    final sampleFile = File('${tempDir.path}/no_lan_after_cancel.txt');
    await sampleFile.writeAsString('must-not-transmit');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-WIN5G',
      psk: 'secret123456',
      hostIp: '192.168.137.1',
      frequencyMhz: 5200,
    );
    // Client joins, then direct send fails pre-bytes so catch block runs teardown -> LAN fallback.
    fakeBridge.hostClientsToReturn = const <String>[];
    final teardownGate = Completer<Map<String, dynamic>>();
    final controlActions = <String>[];
    fakeSender.onSend = (_) async {
      throw const SocketException('Direct connect failed before response');
    };

    final cubit = buildCubit(
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 22),
      }) async {
        controlActions.add(action);
        if (action == 'joinHost') {
          fakeBridge.hostClientsToReturn = const ['192.168.137.88'];
          return <String, dynamic>{'ok': true, 'requestId': 'req-td-cancel'};
        }
        if (action == 'teardown') {
          return teardownGate.future;
        }
        return <String, dynamic>{'ok': true};
      },
    );
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'Omar-PC');

    final probeServer = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(probeServer.close);

    final peer = UnifiedPeer(
      peerId: 'android-cancel-fallback',
      name: 'OnePlus',
      platform: PeerPlatform.android,
      lanIp: '127.0.0.1',
      port: probeServer.port,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: true,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenLan: DateTime.now(),
    );

    final sendFuture = cubit.sendToPeer(peer, paths: [sampleFile.path]);
    // Wait until Direct send failed and fallback entered teardown signal.
    for (int i = 0; i < 40 && !controlActions.contains('teardown'); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(controlActions, contains('teardown'));
    expect(fakeSender.callCount, 1);

    // User cancels while teardown signal is in flight.
    cubit.cancelSending();
    teardownGate.complete(<String, dynamic>{'ok': true});
    await sendFuture;
    await Future<void>.delayed(const Duration(milliseconds: 40));

    // Must NOT have started a 2nd sendViaLan() call!
    expect(fakeSender.callCount, 1);
    expect(cubit.state.isTransferring, isFalse);
    expect(cubit.state.model.phase, TransferPhase.cancelled);
  });

  test('HIGH R2 Refutation: isPrivateDirectLinkForPeer isolates Router LAN peers from active hosted Direct subnet', () async {
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-OEM',
      psk: 'secret123456',
      hostIp: '192.168.151.1',
      frequencyMhz: 5200,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'Omar-PC');
    await cubit.startReceiver();

    final isDirectForPeer = fakeReceiver.capturedIsPrivateDirectLinkForPeer!;
    final handler = fakeReceiver.capturedDirectControl!;
    final resp = await handler(
      const DirectControlRequest(
        requestId: 'req-subnet',
        senderIp: '192.168.1.50',
        senderPeerId: 'android-sub',
        senderDeviceName: 'OnePlus',
        action: 'startHostAndWait',
        port: 62004,
        useReverseConnect: false,
        isIdentityVerified: true,
      ),
    );
    expect(resp['ok'], isTrue);

    // Router LAN IP must NEVER be treated as private Direct link even while AP is hosted.
    expect(isDirectForPeer('192.168.1.55'), isFalse);
    // Custom OEM Direct AP client IP on the hosted /24 subnet IS recognized.
    expect(isDirectForPeer('192.168.151.44'), isTrue);
  });

  test('MEDIUM R2 Refutation: declining AuthDialog while prior completion screen is visible still tears down hosted Direct AP', () async {
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.android,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-DECLINE',
      psk: 'secret123456',
      hostIp: '192.168.49.1',
      frequencyMhz: 5180,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'OnePlus');
    await cubit.startReceiver();

    // Transfer 1 completes and user leaves the completion screen open.
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Receiving files...',
        fileName: 'first.bin',
        totalSize: 1.0,
        transferred: 0.5,
        progress: 0.5,
        phase: TransferPhase.receiving,
      ),
    );
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Transfer Complete!',
        fileName: 'first.bin',
        totalSize: 1.0,
        transferred: 1.0,
        progress: 1.0,
        phase: TransferPhase.done,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(cubit.state.showProgressView, isTrue);
    expect(cubit.state.model.phase, TransferPhase.done);

    // Now a hosted Direct session opens and incoming AuthDialog is declined.
    final handler = fakeReceiver.capturedDirectControl!;
    expect(
      (await handler(
        const DirectControlRequest(
          requestId: 'req-decline-vis',
          senderIp: '192.168.1.90',
          senderPeerId: 'win-peer-decline',
          senderDeviceName: 'Omar-PC',
          action: 'startHostAndWait',
          port: 62004,
          useReverseConnect: false,
          isIdentityVerified: true,
        ),
      ))['ok'],
      isTrue,
    );
    fakeBridge.stopDirectCalled = false;

    final authFuture = fakeReceiver.capturedAuthV2!(
      const TransferAuthRequest(
        senderIp: '192.168.49.10',
        senderDeviceName: 'Omar-PC',
        fileCount: 1,
        totalSizeMB: 5.0,
        isIdentityVerified: true,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    cubit.resolveAuth(false);
    expect(await authFuture, isFalse);

    // ReceiverController emits Transfer Rejected with phase idle (preserveVisibleOutcome == true).
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Transfer Rejected',
        phase: TransferPhase.idle,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 60));

    // Must have torn down the hosted Direct AP instead of stranding it for 90s!
    expect(fakeBridge.stopDirectCalled, isTrue);
    expect(cubit.state.showProgressView, isTrue);
    expect(cubit.state.model.phase, TransferPhase.done);
  });

  test('MEDIUM R2 Refutation: offline BLE 2.4GHz-only Android falls back to local Android host when Windows returns directHostFailed', () async {
    final sampleFile = File('${tempDir.path}/ble_24g_fallback.txt');
    await sampleFile.writeAsString('android-24g-fallback');

    final remoteFp = List.filled(64, 'c').join();
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: true,
      canHostDirect5g: false,
      localPlatform: PeerPlatform.android,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-AND24',
      psk: 'secret123456',
      hostIp: '192.168.49.1',
      frequencyMhz: 2437,
    );
    fakeBridge.gattResponse = {'ok': true, 'fp': remoteFp};
    final firstReverseGate = Completer<void>();
    fakeSender.triggerReverseListeningOnCustomSend = true;
    fakeSender.onFailReverseSetup = (err) {
      if (!firstReverseGate.isCompleted) {
        firstReverseGate.completeError(err);
      }
    };
    fakeSender.onSendWithUpdate = (idx, onUpdate) async {
      if (idx == 1) {
        await firstReverseGate.future;
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      onUpdate(
        TransferModel(
          status: 'Transfer Complete',
          progress: 1.0,
          phase: TransferPhase.done,
        ),
      );
    };

    final cubit = buildCubit();
    addTearDown(cubit.close);
    await cubit.initializeFabric(deviceName: 'Phone24G');

    final winBlePeer = UnifiedPeer(
      peerId: 'win-ble-host-fail',
      name: 'Omar-PC',
      platform: PeerPlatform.windows,
      bleAddress: '11:22:33:44:55:66',
      fingerprintPrefix: remoteFp.substring(0, 16),
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: true,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.windows,
      ),
      lastSeenBle: DateTime.now(),
    );

    final sendFuture = cubit.sendToPeer(winBlePeer, paths: [sampleFile.path]);
    for (int i = 0; i < 30 && fakeBridge.gattExchanges.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(fakeBridge.gattExchanges, hasLength(1));
    final firstPayload =
        fakeBridge.gattExchanges.first['payload'] as Map<String, dynamic>;
    expect(firstPayload['action'], 'startHostAndWait');

    // Windows fails to start its hotspot (offline/disabled) and replies hostFailed: directHostFailed.
    fakeBridge.controller.add(
      DirectGattLinkRequestEvent(
        requestId: firstPayload['requestId'] as String,
        peerId: winBlePeer.peerId,
        peerName: winBlePeer.name,
        peerFingerprint: remoteFp,
        action: 'hostFailed',
        error: 'directHostFailed',
      ),
    );
    await sendFuture;

    // 2.4GHz-only Android must flip to hosting locally and signal joinHost over BLE!
    expect(fakeBridge.startDirectHostCalls, 1);
    expect(
      fakeBridge.gattExchanges.any(
        (e) => (e['payload'] as Map<String, dynamic>)['action'] == 'joinHost',
      ),
      isTrue,
    );
  });

  test('HIGH R3 Refutation: cancelSending does NOT tear down active hosted Direct AP while AuthDialog is open', () async {
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-AUTH',
      psk: 'secret123456',
      hostIp: '192.168.137.1',
      frequencyMhz: 5200,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'Omar-PC');
    await cubit.startReceiver();

    final handler = fakeReceiver.capturedDirectControl!;
    expect(
      (await handler(
        const DirectControlRequest(
          requestId: 'req-auth-live',
          senderIp: '192.168.1.50',
          senderPeerId: 'android-auth',
          senderDeviceName: 'OnePlus',
          action: 'startHostAndWait',
          port: 62004,
          useReverseConnect: false,
          isIdentityVerified: true,
        ),
      ))['ok'],
      isTrue,
    );
    fakeBridge.stopDirectCalled = false;

    // Incoming transfer opens AuthDialog on the hosted AP.
    final authFuture = fakeReceiver.capturedAuthV2!(
      const TransferAuthRequest(
        senderIp: '192.168.137.55',
        senderDeviceName: 'OnePlus',
        fileCount: 1,
        totalSizeMB: 10.0,
        isIdentityVerified: true,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(cubit.state.authRequest, isNotNull);

    // cancelSending() must NOT call stopDirectSession() while hosted AP has an open AuthDialog!
    cubit.cancelSending();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(fakeBridge.stopDirectCalled, isFalse);

    cubit.resolveAuth(false);
    expect(await authFuture, isFalse);
  });

  test('MEDIUM R3 Refutation: Router LAN receive completion during unrelated hosted AP neither stamps Direct badge nor tears down hosted AP', () async {
    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-HOST-A',
      psk: 'secret123456',
      hostIp: '192.168.137.1',
      frequencyMhz: 5200,
    );

    final cubit = buildCubit();
    addTearDown(cubit.close);
    cubit.setReceiveFolder(tempDir.path, saveToPrefs: false);
    await cubit.initializeFabric(deviceName: 'Omar-PC');
    await cubit.startReceiver();

    // Peer A requests hosted Direct AP.
    final handler = fakeReceiver.capturedDirectControl!;
    expect(
      (await handler(
        const DirectControlRequest(
          requestId: 'req-host-a',
          senderIp: '192.168.1.50',
          senderPeerId: 'peer-a',
          senderDeviceName: 'PhoneA',
          action: 'startHostAndWait',
          port: 62004,
          useReverseConnect: false,
          isIdentityVerified: true,
        ),
      ))['ok'],
      isTrue,
    );
    fakeBridge.stopDirectCalled = false;

    // Peer B completes a Router LAN receive (activeTransferIsPrivateDirect == false).
    fakeReceiver.fakeActiveTransferIsPrivateDirect = false;
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Receiving files...',
        fileName: 'lan_doc.pdf',
        totalSize: 2.0,
        transferred: 1.0,
        progress: 0.5,
        phase: TransferPhase.receiving,
      ),
    );
    fakeReceiver.capturedOnUpdate!(
      TransferModel(
        status: 'Transfer Complete!',
        fileName: 'lan_doc.pdf',
        totalSize: 2.0,
        transferred: 2.0,
        progress: 1.0,
        phase: TransferPhase.done,
      ),
    );
    // Simulate _handleTransferSession finally resetting _activeTransferIsPrivateDirect to null
    // synchronously right after calling onUpdate(done), before _receiverUpdateChain drains.
    fakeReceiver.fakeActiveTransferIsPrivateDirect = null;
    await Future<void>.delayed(const Duration(milliseconds: 80));

    // Must NOT stamp Direct badge onto Peer B's LAN transfer and must NOT stop Peer A's AP!
    expect(cubit.state.model.phase, TransferPhase.done);
    expect(cubit.state.model.routeLabel, isNull);
    expect(fakeBridge.stopDirectCalled, isFalse);
  });

  test('Direct link connecting status clears immediately on accept/sending and never lingers after receiver cancel + dismiss while hotspot teardown is still pending', () async {
    final sampleFile = File('${tempDir.path}/clean_status_flow.txt');
    await sampleFile.writeAsString('clean-status-payload');

    fakeBridge.capabilities = const LocalRadioCapabilities(
      hasWifi: true,
      hasBle: false,
      canHostDirect5g: true,
      localPlatform: PeerPlatform.windows,
    );
    fakeBridge.hostToReturn = const DirectHostInfo(
      ssid: 'DIRECT-DQ-WIN5G',
      psk: 'secret123456',
      hostIp: '192.168.137.1',
      frequencyMhz: 5200,
    );
    fakeBridge.hostClientsToReturn = const <String>[];
    final stopGate = Completer<void>();
    fakeBridge.onStopDirectSession = () => stopGate.future;

    bool sawClearedOnAccept = false;
    final statusTrace = <String>[];
    fakeSender.onSendWithUpdate = (_, onUpdate) async {
      onUpdate(
        TransferModel(
          status: 'Waiting for OnePlus to accept...',
          fileName: 'clean_status_flow.txt',
          phase: TransferPhase.waitingAuth,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      onUpdate(
        TransferModel(
          status: 'Transfer cancelled by OnePlus',
          fileName: 'clean_status_flow.txt',
          phase: TransferPhase.cancelled,
        ),
      );
      throw const TransferSendException(
        'Transfer cancelled by OnePlus',
        TransferPhase.cancelled,
      );
    };

    final cubit = buildCubit(
      directControlSender: ({
        required String host,
        required int port,
        required DeviceIdentity localIdentity,
        required String localDeviceName,
        required int localPort,
        required String action,
        String? ssid,
        String? psk,
        String? hostIp,
        int? frequencyMhz,
        bool reverseConnect = false,
        String? reverseToken,
        String? expectedPeerFingerprint,
        Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
        Duration connectTimeout = const Duration(seconds: 4),
        Duration responseTimeout = const Duration(seconds: 22),
      }) async {
        if (action == 'joinHost') {
          fakeBridge.hostClientsToReturn = const ['192.168.137.88'];
          return <String, dynamic>{'ok': true, 'requestId': 'req-clean-ux'};
        }
        return <String, dynamic>{'ok': true};
      },
    );
    addTearDown(() {
      if (!stopGate.isCompleted) stopGate.complete();
      return cubit.close();
    });
    await cubit.initializeFabric(deviceName: 'Omar-PC');

    final sub = cubit.stream.listen((s) {
      if (s.directLinkStatus != null) {
        statusTrace.add(s.directLinkStatus!);
      }
      if (s.model.status.contains(' to accept') &&
          !s.isDirectLinkConnecting &&
          s.directLinkStatus == null) {
        sawClearedOnAccept = true;
      }
    });
    addTearDown(sub.cancel);

    final peer = UnifiedPeer(
      peerId: 'android-clean-ux',
      name: 'OnePlus',
      platform: PeerPlatform.android,
      lanIp: '192.168.1.88',
      port: 62004,
      caps: const PeerCapabilities(
        tlsSupported: true,
        direct5gHostCapable: true,
        directClientCapable: true,
        multiStreamSupported: true,
        platform: PeerPlatform.android,
      ),
      lastSeenLan: DateTime.now(),
    );

    final sendFuture = cubit.sendToPeer(peer, paths: [sampleFile.path]);
    // Wait until catch emits cancelled and finally enters stopDirectSession (blocked on stopGate).
    for (int i = 0; i < 60 && !fakeBridge.stopDirectCalled; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(fakeBridge.stopDirectCalled, isTrue);

    // Must never show repetitive "Wi-Fi prompt" wording.
    expect(statusTrace.any((s) => s.contains('Wi-Fi prompt')), isFalse);
    expect(sawClearedOnAccept, isTrue);

    // Even BEFORE stopDirectSession finishes, banner MUST already be cleared and stay cleared on Dismiss!
    expect(cubit.state.isTransferring, isFalse);
    expect(cubit.state.isDirectLinkConnecting, isFalse);
    expect(cubit.state.directLinkStatus, isNull);
    cubit.dismissProgress();
    expect(cubit.state.showProgressView, isFalse);
    expect(cubit.state.isDirectLinkConnecting, isFalse);
    expect(cubit.state.directLinkStatus, isNull);

    stopGate.complete();
    await sendFuture;
  });
}
