import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daphq/core/app_colors.dart';
import 'package:daphq/platform/desktop_window_helper.dart';
import 'package:daphq/core/utils/picked_directory_resolver.dart';
import 'package:daphq/cubits/transfer_cubit.dart';
import 'package:daphq/cubits/transfer_state.dart';
import 'package:daphq/fabric/direct_native_bridge.dart';
import 'package:daphq/fabric/peer_models.dart';
import 'package:daphq/fabric/smart_link_evaluator.dart';
import 'package:daphq/models/discovery_model.dart';
import 'package:daphq/models/transfer_model.dart';
import 'package:daphq/security/trusted_devices_service.dart';
import 'package:daphq/services/history_service.dart';
import 'package:daphq/views/widgets/common/animated_background.dart';
import 'package:daphq/views/widgets/common/animated_press_button.dart';
import 'package:daphq/views/widgets/common/custom_snackbar.dart';
import 'package:daphq/views/widgets/common/daphq_card.dart';
import 'package:daphq/views/widgets/dashboard/orbital_radar.dart';
import 'package:daphq/views/widgets/dashboard/unified_dashboard.dart';
import 'package:daphq/views/widgets/dialogs/auth_dialog.dart';
import 'package:daphq/views/widgets/dialogs/history_dialog.dart';
import 'package:daphq/views/widgets/dialogs/info_dialog.dart';
import 'package:daphq/views/widgets/dialogs/trusted_devices_dialog.dart';
import 'package:daphq/views/widgets/dialogs/update_dialog.dart';
import 'package:daphq/views/widgets/home/discovery_status_banner.dart';
import 'package:daphq/views/widgets/transfer/device_transfer_menu.dart';
import 'package:daphq/views/widgets/transfer/transfer_progress_view.dart';
import 'package:daphq/services/discovery_service.dart';

class _FakeTransferCubit extends Cubit<TransferState> implements TransferCubit {
  bool dismissed = false;
  bool cancelledSending = false;
  bool cancelledReceiving = false;
  bool startedReceiver = false;
  bool retriedLastSend = false;
  int sendToPeerCalls = 0;
  int refreshCapabilitiesCalls = 0;
  final List<String> revokedPeerIds = [];
  bool? lastAuthAccept;
  bool lastAuthTrust = false;

  _FakeTransferCubit(super.initialState);

  void pushState(TransferState next) => emit(next);

  @override
  void dismissProgress() {
    dismissed = true;
  }

  @override
  void cancelSending({String? reason}) {
    cancelledSending = true;
  }

  @override
  void cancelReceiving({String? reason}) {
    cancelledReceiving = true;
  }

  @override
  Future<void> startReceiver() async {
    startedReceiver = true;
  }

  @override
  Future<void> retryLastSend() async {
    retriedLastSend = true;
  }

  @override
  Future<void> sendToPeer(UnifiedPeer peer, {List<String>? paths}) async {
    sendToPeerCalls++;
  }

  @override
  Future<void> refreshCapabilities({bool restartBleIfNeeded = true}) async {
    refreshCapabilitiesCalls++;
  }

  @override
  Future<void> revokeTrustedDevice(String peerId) async {
    revokedPeerIds.add(peerId);
    emit(
      state.copyWith(
        trustedDevices: state.trustedDevices
            .where((d) => d.peerId != peerId)
            .toList(),
      ),
    );
  }

  @override
  Future<void> revokeTrustedDevices(Iterable<String> peerIds) async {
    final ids = peerIds.toSet();
    revokedPeerIds.addAll(ids);
    emit(
      state.copyWith(
        trustedDevices: state.trustedDevices
            .where((d) => !ids.contains(d.peerId))
            .toList(),
      ),
    );
  }

  @override
  Future<void> resolveAuth(
    bool accept, {
    bool trustPeer = false,
    bool replaceSameNamePeers = false,
  }) async {
    lastAuthAccept = accept;
    lastAuthTrust = trustPeer;
  }

  @override
  LinkPlan planForPeer(UnifiedPeer peer) {
    final localCaps =
        state.localRadioCapabilities ??
        LocalRadioCapabilities.fallbackForPlatform(
          DirectNativeBridge.currentPlatform(),
        );
    return const SmartLinkEvaluator().planTransfer(
      peer: peer,
      localCaps: localCaps,
      localPeerId: state.localPeerId ?? '',
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _StubDiscoveryService extends DiscoveryService {
  @override
  final ServiceStatus status;
  @override
  final Stream<ServiceStatus> statusStream;

  _StubDiscoveryService({
    required this.status,
    required Stream<ServiceStatus> stream,
  }) : statusStream = stream,
       super(enableConnectivityListener: false);
}

Widget _wrapWithApp({
  required TransferCubit cubit,
  required Widget child,
  Size designSize = const Size(360, 690),
}) {
  return ScreenUtilInit(
    key: UniqueKey(),
    designSize: designSize,
    minTextAdapt: true,
    splitScreenMode: true,
    rebuildFactor: RebuildFactors.always,
    builder: (context, _) {
      return BlocProvider<TransferCubit>.value(
        value: cubit,
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: Padding(padding: const EdgeInsets.all(16), child: child),
            ),
          ),
        ),
      );
    },
  );
}

void main() {
  group('DiscoveryModel equality & hashing', () {
    test('equals only when both ip and name match', () {
      final a = DiscoveryModel(
        ip: '192.168.1.20',
        name: 'Laptop',
        lastSeen: DateTime(2026, 1, 1),
      );
      final sameDeviceUpdatedTime = DiscoveryModel(
        ip: '192.168.1.20',
        name: 'Laptop',
        lastSeen: DateTime(2026, 1, 2),
      );
      final renamedDeviceSameIp = DiscoveryModel(
        ip: '192.168.1.20',
        name: 'Workstation',
        lastSeen: DateTime(2026, 1, 2),
      );
      final otherIpSameName = DiscoveryModel(
        ip: '192.168.1.21',
        name: 'Laptop',
        lastSeen: DateTime(2026, 1, 1),
      );

      expect(a, equals(sameDeviceUpdatedTime));
      expect(a.hashCode, equals(sameDeviceUpdatedTime.hashCode));
      expect(a, isNot(equals(renamedDeviceSameIp)));
      expect(a, isNot(equals(otherIpSameName)));
    });
  });

  group('TransferModel & TransferState phase handling', () {
    test('defaults to TransferPhase.idle and preserves phase updates', () {
      final model = TransferModel();
      expect(model.phase, TransferPhase.idle);

      model.phase = TransferPhase.finalizing;
      model.status = 'Finalizing...';
      expect(model.phase, TransferPhase.finalizing);
      expect(model.status, 'Finalizing...');
    });

    test('AuthRequest formats MB and GB accurately', () {
      final mb = AuthRequest(
        senderIp: '10.0.0.2',
        senderName: 'Phone',
        fileCount: 3,
        totalSizeMB: 42.5,
      );
      final gb = AuthRequest(
        senderIp: '10.0.0.2',
        senderName: 'Phone',
        fileCount: 3,
        totalSizeMB: 2048.0,
      );

      expect(mb.formattedSize, '42.5 MB');
      expect(gb.formattedSize, '2.00 GB');
    });
  });

  group('UI widgets zero double.infinity & TransferPhase rendering', () {
    testWidgets('DaphqCard renders cleanly on mobile and desktop viewports', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final cubit = _FakeTransferCubit(TransferState(model: TransferModel()));
      addTearDown(cubit.close);

      await tester.pumpWidget(
        _wrapWithApp(
          cubit: cubit,
          child: const Column(
            children: [
              DaphqCard(isDesktop: true, child: Text('Desktop Card')),
              SizedBox(height: 12),
              DaphqCard(isDesktop: false, child: Text('Mobile Card')),
            ],
          ),
        ),
      );
      await tester.pump();

      expect(find.text('Desktop Card'), findsOneWidget);
      expect(find.text('Mobile Card'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'TransferProgressView drives colors and actions from TransferPhase on mobile & desktop',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(412, 915));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final cubit = _FakeTransferCubit(
          TransferState(
            showProgressView: true,
            isTransferring: true,
            model: TransferModel(
              phase: TransferPhase.analyzing,
              status: 'Scanning files...',
              analyzeCount: 42,
            ),
          ),
        );
        addTearDown(cubit.close);

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: const TransferProgressView(isDesktop: false),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('Scanning files...'), findsOneWidget);
        expect(find.text('42 files'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Transition to TransferPhase.finalizing — still active, primary color, no Done yet.
        cubit.pushState(
          TransferState(
            showProgressView: true,
            isReceivingActive: true,
            model: TransferModel(
              phase: TransferPhase.finalizing,
              status: 'Finalizing...',
              progress: 1.0,
              totalSize: 10.0,
              transferred: 10.0,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));

        final finalizingText = tester.widget<Text>(find.text('Finalizing...'));
        expect(finalizingText.style?.color, AppColors.primary);
        expect(find.text('Done'), findsNothing);
        expect(find.text('Dismiss'), findsNothing);
        expect(tester.takeException(), isNull);

        // Transition to TransferPhase.failed even with a custom message lacking keywords.
        cubit.pushState(
          TransferState(
            showProgressView: true,
            isTransferring: false,
            isReceivingActive: false,
            model: TransferModel(
              phase: TransferPhase.failed,
              status: 'Peer closed socket prematurely',
            ),
          ),
        );
        await tester.pumpAndSettle();

        final failedText = tester.widget<Text>(
          find.text('Peer closed socket prematurely'),
        );
        expect(failedText.style?.color, AppColors.danger);
        expect(find.text('Dismiss'), findsOneWidget);

        cubit.pushState(
          TransferState(
            showProgressView: true,
            isTransferring: false,
            isReceivingActive: false,
            model: TransferModel(
              phase: TransferPhase.failed,
              status: 'Connection lost',
              progress: 0.4,
              totalSize: 10.0,
              fileName: 'video.mp4',
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Transfer Failed'), findsOneWidget);
        expect(find.text('Transfer Cancelled'), findsNothing);

        // Transition to TransferPhase.done on desktop viewport and verify Done action.
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: const TransferProgressView(isDesktop: true),
          ),
        );
        cubit.pushState(
          TransferState(
            showProgressView: true,
            isTransferring: false,
            isReceivingActive: false,
            model: TransferModel(
              phase: TransferPhase.done,
              status: 'Transfer Complete',
              progress: 1.0,
              totalSize: 10.0,
              transferred: 10.0,
              avgSpeed: '25.0',
              totalTime: '0.4',
            ),
          ),
        );
        await tester.pumpAndSettle();

        final doneText = tester.widget<Text>(
          find.text('Transfer Complete').first,
        );
        expect(doneText.style?.color, AppColors.success);
        expect(find.text('Done'), findsOneWidget);

        await tester.tap(find.text('Done'));
        await tester.pump();
        expect(cubit.dismissed, isTrue);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'TransferProgressView shows routeLabel and suppresses router warning on Direct 5GHz Wi-Fi',
      (tester) async {
        tester.view.physicalSize = const Size(360, 690);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final cubit = _FakeTransferCubit(
          TransferState(
            showProgressView: true,
            isTransferring: true,
            model: TransferModel(
              phase: TransferPhase.sending,
              status: 'Sending via Direct 5GHz...',
              routeLabel: 'Direct 5GHz Wi-Fi',
              progress: 0.2,
              totalSize: 100.0,
              transferred: 20.0,
              speed: 0.5,
            ),
          ),
        );
        addTearDown(cubit.close);

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: const TransferProgressView(isDesktop: false),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('Direct 5GHz Wi-Fi'), findsOneWidget);

        // Pump 7 slow updates while on Direct 5GHz Wi-Fi — router tip stays hidden.
        for (int i = 1; i <= 7; i++) {
          cubit.pushState(
            TransferState(
              showProgressView: true,
              isTransferring: true,
              model: TransferModel(
                phase: TransferPhase.sending,
                status: 'Sending via Direct 5GHz...',
                routeLabel: 'Direct 5GHz Wi-Fi',
                progress: 0.2 + i * 0.01,
                totalSize: 100.0,
                transferred: 20.0 + i,
                speed: 0.5,
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(
          find.text('Slow speed? Get 10x faster speed now!'),
          findsNothing,
        );
        expect(tester.takeException(), isNull);

        // Switch to Router LAN fallback with slow speed — tip banner appears.
        for (int i = 1; i <= 7; i++) {
          cubit.pushState(
            TransferState(
              showProgressView: true,
              isTransferring: true,
              model: TransferModel(
                phase: TransferPhase.sending,
                status: 'Sending via Router LAN...',
                routeLabel: 'Router LAN • Direct 5GHz fallback',
                progress: 0.3 + i * 0.01,
                totalSize: 100.0,
                transferred: 30.0 + i,
                speed: 0.5,
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(
          find.text('Router LAN • Direct 5GHz fallback'),
          findsOneWidget,
        );
        expect(
          find.text('Slow speed? Get 10x faster speed now!'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Zero-Router Fabric & Security UI', () {
    testWidgets(
      'AuthDialog shows TLS badge and Trust toggle without SAS PIN, and warns on MITM mismatch',
      (tester) async {
        tester.view.physicalSize = const Size(360, 690);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final cubit = _FakeTransferCubit(TransferState(model: TransferModel()));
        addTearDown(cubit.close);

        bool? decision;
        bool trustSelected = false;

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: Builder(
              builder: (context) => Column(
                children: [
                  ElevatedButton(
                    onPressed: () async {
                      trustSelected = false;
                      decision = await showAuthDialog(
                        context: context,
                        senderIp: '192.168.1.44',
                        senderName: 'Pixel 9 Pro',
                        fileCount: 2,
                        formattedSize: '12.4 MB',
                        isTls: true,
                        canTrustPeer: true,
                        onTrustChanged: (val) => trustSelected = val,
                      );
                    },
                    child: const Text('Open Normal Auth'),
                  ),
                  ElevatedButton(
                    onPressed: () async {
                      await showAuthDialog(
                        context: context,
                        senderIp: '192.168.1.44',
                        senderName: 'Unknown Host',
                        fileCount: 1,
                        formattedSize: '1.0 MB',
                        isTls: true,
                        isFingerprintMismatch: true,
                        canTrustPeer: true,
                      );
                    },
                    child: const Text('Open Mismatch Auth'),
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();

        // 1. Normal TLS prompt without SAS PIN + Trust checkbox (mobile 360x690)
        await tester.tap(find.text('Open Normal Auth'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('TLS 1.3 Encrypted'), findsOneWidget);
        expect(find.byIcon(Icons.pin_rounded), findsNothing);
        expect(find.text('Verify PIN: '), findsNothing);
        expect(
          find.text('Trust this device for future auto-accept'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);

        await tester.ensureVisible(
          find.text('Trust this device for future auto-accept'),
        );
        await tester.tap(find.text('Trust this device for future auto-accept'));
        await tester.pump();
        expect(trustSelected, isTrue);

        await tester.ensureVisible(find.text('Accept'));
        await tester.tap(find.text('Accept'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(decision, isTrue);

        // 2. MITM fingerprint mismatch prompt on desktop viewport (1280x800)
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        await tester.pump();
        await tester.tap(find.text('Open Mismatch Auth'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(
          find.textContaining('Device key changed since last trusted session'),
          findsOneWidget,
        );
        expect(
          find.text('Trust this device for future auto-accept'),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'TrustedDevicesDialog displays devices and triggers revokeTrustedDevice',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final cubit = _FakeTransferCubit(
          TransferState(
            model: TransferModel(),
            trustedDevices: const [
              TrustedDevice(
                peerId: 'aaaa1111bbbb2222',
                certFingerprint:
                    '1111222233334444555566667777888899990000aaaabbbbccccddddeeeeffff',
                displayName: 'Studio Desktop',
                platform: 'windows',
                trustedAt: 100,
                lastSeen: 100,
              ),
            ],
          ),
        );
        addTearDown(cubit.close);

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: const TrustedDevicesDialog(isDesktop: true),
          ),
        );
        await tester.pump();

        expect(find.text('Studio Desktop'), findsOneWidget);
        expect(find.text('Revoke'), findsOneWidget);

        await tester.tap(find.text('Revoke'));
        await tester.pump();

        expect(cubit.revokedPeerIds, ['aaaa1111bbbb2222']);
        expect(find.text('No trusted devices yet'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'TrustedDevicesDialog highlights live Active now vs Older key duplicate and supports one-tap duplicate cleanup',
      (tester) async {
        tester.view.physicalSize = const Size(360, 690);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final nowMs = DateTime.now().millisecondsSinceEpoch;
        final olderFp = '04ae269d98e8${'a' * 52}';
        final activeFp = '4ea9e07e1829${'b' * 52}';

        final cubit = _FakeTransferCubit(
          TransferState(
            model: TransferModel(),
            trustedDevices: [
              TrustedDevice(
                peerId: '04ae269d98e80001',
                certFingerprint: olderFp,
                displayName: 'OnePlus CPH2647',
                platform: 'android',
                trustedAt: nowMs - 86400000 * 3,
                lastSeen: nowMs - 86400000,
              ),
              TrustedDevice(
                peerId: '4ea9e07e18290002',
                certFingerprint: activeFp,
                displayName: 'OnePlus CPH2647',
                platform: 'android',
                trustedAt: nowMs - 60000,
                lastSeen: nowMs,
              ),
            ],
            unifiedPeers: [
              UnifiedPeer(
                peerId: '4ea9e07e18290002',
                name: 'OnePlus CPH2647',
                platform: PeerPlatform.android,
                certFingerprint: activeFp,
                lanIp: '192.168.1.30',
                isTrusted: true,
                lastSeenLan: DateTime.now(),
              ),
            ],
          ),
        );
        addTearDown(cubit.close);

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: const TrustedDevicesDialog(isDesktop: false),
          ),
        );
        await tester.pump();

        expect(find.text('Active now'), findsOneWidget);
        expect(find.text('Older key'), findsOneWidget);
        expect(find.text('Remove older'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tester.tap(find.text('Remove older'));
        await tester.pump();

        expect(cubit.revokedPeerIds, ['04ae269d98e80001']);
        expect(find.text('Older key'), findsNothing);
        expect(find.text('Active now'), findsOneWidget);
      },
    );

    testWidgets(
      'AuthDialog shows older-key notice and replace toggle when trusting a same-name device',
      (tester) async {
        tester.view.physicalSize = const Size(360, 690);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final cubit = _FakeTransferCubit(TransferState(model: TransferModel()));
        addTearDown(cubit.close);
        bool trustVal = false;
        bool replaceVal = false;

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () async {
                  await showAuthDialog(
                    context: context,
                    senderIp: '192.168.1.44',
                    senderName: 'OnePlus CPH2647',
                    fileCount: 1,
                    formattedSize: '4.2 MB',
                    isTls: true,
                    canTrustPeer: true,
                    hasSameNameTrustedPeer: true,
                    onTrustChanged: (v) => trustVal = v,
                    onReplaceSameNameChanged: (v) => replaceVal = v,
                  );
                },
                child: const Text('Prompt'),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Prompt'));
        await tester.pump(const Duration(milliseconds: 250));

        expect(
          find.text('An older key for "OnePlus CPH2647" is already trusted'),
          findsOneWidget,
        );
        expect(
          find.text('Replace older "OnePlus CPH2647" key'),
          findsNothing,
        );

        await tester.ensureVisible(
          find.text('Trust this device for future auto-accept'),
        );
        await tester.tap(find.text('Trust this device for future auto-accept'));
        await tester.pump();

        expect(trustVal, isTrue);
        expect(replaceVal, isTrue);
        expect(
          find.text('Replace older "OnePlus CPH2647" key'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'OrbitalRadar shows BLE, 5G+LAN, and Trusted badge cleanly without overflow',
      (tester) async {
        tester.view.physicalSize = const Size(360, 690);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        const blePeer = UnifiedPeer(
          peerId: '0123456789abcdef',
          name: 'Phone BLE',
          platform: PeerPlatform.android,
          bleAddress: 'AA:BB:CC:DD:EE:01',
          isTrusted: true,
        );
        const dualPeer = UnifiedPeer(
          peerId: 'fedcba9876543210',
          name: 'Workstation',
          platform: PeerPlatform.windows,
          lanIp: '192.168.1.50',
          bleAddress: 'AA:BB:CC:DD:EE:02',
          isTrusted: false,
        );

        final cubit = _FakeTransferCubit(
          TransferState(
            model: TransferModel(),
            isReceiving: true,
            unifiedPeers: const [blePeer, dualPeer],
            discoveredDevices: [
              blePeer.toDiscoveryModel(),
              dualPeer.toDiscoveryModel(),
            ],
          ),
        );
        addTearDown(cubit.close);

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: const OrbitalRadar(isDesktop: false, size: 320),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('Phone BLE'), findsOneWidget);
        expect(find.text('Workstation'), findsOneWidget);
        expect(find.text('LAN'), findsNothing);
        expect(find.text('BLE'), findsNothing);
        expect(find.text('5G+LAN'), findsNothing);
        expect(find.byIcon(Icons.verified_user_rounded), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'UnifiedDashboard removes mode toggles, QR Pair, MANUAL IP, and passive Direct 5GHz badge, keeping Trusted and Radio Readiness without overflow',
      (tester) async {
        final cubit = _FakeTransferCubit(
          TransferState(
            model: TransferModel(),
            isReceiving: true,
            deviceName: 'Test-PC',
            localRadioCapabilities: const LocalRadioCapabilities(
              hasWifi: true,
              hasBle: false,
              canHostDirect5g: true,
              localPlatform: PeerPlatform.windows,
              wifiHardwarePresent: true,
              bluetoothHardwarePresent: false,
              wifiEnabled: true,
              bluetoothEnabled: false,
            ),
          ),
        );
        addTearDown(cubit.close);

        // Mobile viewport (360x690)
        await tester.binding.setSurfaceSize(const Size(360, 690));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: const UnifiedDashboard(isDesktop: false),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));

        // Legacy mode toggle, QR Pair, MANUAL IP, and passive Direct 5GHz badge are hidden.
        expect(find.text('Smart Auto'), findsNothing);
        expect(find.text('5GHz Turbo'), findsNothing);
        expect(find.text('LAN'), findsNothing);
        expect(find.text('QR Pair'), findsNothing);
        expect(find.text('MANUAL IP'), findsNothing);
        expect(find.byKey(const ValueKey('advanced_mode_card')), findsNothing);
        expect(find.text('Direct 5GHz Ready'), findsNothing);
        expect(find.text('Direct 5GHz Auto'), findsNothing);
        expect(find.text('Trusted (0)'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Ethernet-only desktop (no Wi-Fi hardware — no false Wi-Fi/BT alarm or Direct pill).
        cubit.pushState(
          cubit.state.copyWith(
            localRadioCapabilities: const LocalRadioCapabilities(
              hasWifi: false,
              hasBle: false,
              canHostDirect5g: false,
              localPlatform: PeerPlatform.windows,
              wifiHardwarePresent: false,
              bluetoothHardwarePresent: false,
              wifiEnabled: false,
              bluetoothEnabled: false,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Ethernet PC • LAN Ready'), findsNothing);
        expect(find.text('Direct 5GHz Ready'), findsNothing);

        // Wi-Fi OFF prompt.
        cubit.pushState(
          cubit.state.copyWith(
            localRadioCapabilities: const LocalRadioCapabilities(
              hasWifi: false,
              hasBle: false,
              canHostDirect5g: false,
              localPlatform: PeerPlatform.windows,
              wifiHardwarePresent: true,
              bluetoothHardwarePresent: true,
              wifiEnabled: false,
              bluetoothEnabled: false,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Turn On Wi-Fi'), findsOneWidget);

        // Missing Android Nearby Wi-Fi permission prompt.
        cubit.pushState(
          cubit.state.copyWith(
            localRadioCapabilities: const LocalRadioCapabilities(
              hasWifi: false,
              hasBle: true,
              canHostDirect5g: false,
              localPlatform: PeerPlatform.android,
              wifiHardwarePresent: true,
              bluetoothHardwarePresent: true,
              wifiEnabled: true,
              bluetoothEnabled: true,
              missingWifiPermission: true,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Grant Wi-Fi Permission'), findsOneWidget);

        // Android <=12 OS Location OFF prompt.
        cubit.pushState(
          cubit.state.copyWith(
            localRadioCapabilities: const LocalRadioCapabilities(
              hasWifi: false,
              hasBle: true,
              canHostDirect5g: false,
              localPlatform: PeerPlatform.android,
              wifiHardwarePresent: true,
              bluetoothHardwarePresent: true,
              wifiEnabled: true,
              bluetoothEnabled: true,
              missingWifiPermission: false,
              locationServiceEnabled: false,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Turn On Location'), findsOneWidget);

        // Desktop viewport (1280x800) with radios ready: only Trusted chip remains.
        cubit.pushState(
          cubit.state.copyWith(
            localRadioCapabilities: const LocalRadioCapabilities(
              hasWifi: true,
              hasBle: true,
              canHostDirect5g: true,
              localPlatform: PeerPlatform.windows,
              wifiHardwarePresent: true,
              bluetoothHardwarePresent: true,
              wifiEnabled: true,
              bluetoothEnabled: true,
            ),
          ),
        );
        await tester.binding.setSurfaceSize(const Size(1280, 800));
        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: const UnifiedDashboard(isDesktop: true),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Direct 5GHz Ready'), findsNothing);
        expect(find.text('Trusted (0)'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'DeviceTransferMenu renders 1-line and 2-line filenames without RenderFlex overflow on desktop & mobile',
      (tester) async {
        const longPath =
            r'C:\Users\Omar\Documents\Very_Long_Project_Archive_2026_11_13_Final_Build_Release_Candidate_With_Extra_Metadata.tar.gz';
        const shortPath = r'C:\Users\Omar\Desktop\clip.mp4';
        const folderPath = r'C:\Users\Omar\Documents\MediaBundle';

        final cubit = _FakeTransferCubit(
          TransferState(
            model: TransferModel(),
            selectedPaths: const [shortPath, longPath, folderPath],
            selectedPathsIsDir: const {folderPath: true},
          ),
        );
        addTearDown(cubit.close);

        // Windows desktop viewport (1100x700) — reproduces the reported 8px overflow regression
        await tester.binding.setSurfaceSize(const Size(1100, 700));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => DeviceTransferMenu.show(
                  context,
                  '192.168.1.55',
                  'Windows-Workstation',
                  true,
                ),
                child: const Text('Open Menu'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open Menu'));
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('clip.mp4'), findsOneWidget);
        expect(find.text('MediaBundle'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Tight desktop viewport (720x420)
        await tester.binding.setSurfaceSize(const Size(720, 420));
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);

        // Mobile bottom sheet viewport (360x690)
        await tester.binding.setSurfaceSize(const Size(360, 690));
        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => DeviceTransferMenu.show(
                  context,
                  '192.168.1.55',
                  'Pixel 9',
                  false,
                ),
                child: const Text('Open Sheet'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open Sheet'));
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('clip.mp4'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'HistoryDialog renders multi-line entries without overflow on desktop & mobile',
      (tester) async {
        final tempDir = await tester.runAsync(
          () => Directory.systemTemp.createTemp('daphq_hist_ui_test_'),
        );
        HistoryService.directoryProvider = () async => tempDir!;
        addTearDown(() async {
          HistoryService.directoryProvider = null;
          await tester.runAsync(() async {
            try {
              await tempDir?.delete(recursive: true);
            } catch (_) {}
          });
        });

        await tester.runAsync(
          () => HistoryService.addEntries([
            HistoryEntryInput(
              fileName:
                  'Very_Long_History_Filename_2026_With_Many_Words_And_Extensions_Final_Archive_Backup.zip',
              fileSizeMB: 2048.5,
              direction: 'send',
              status: 'success',
              localPath: r'C:\Users\Omar\Desktop\backup.zip',
            ),
            HistoryEntryInput(
              fileName: 'failed_transfer_with_error_message_details.tar',
              fileSizeMB: 55.2,
              direction: 'receive',
              status: 'failed',
            ),
          ]),
        );

        final cubit = _FakeTransferCubit(TransferState(model: TransferModel()));
        addTearDown(cubit.close);

        // Windows desktop (1100x700)
        tester.view.physicalSize = const Size(1100, 700);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            designSize: const Size(1100, 700),
            child: const HistoryDialog(isDesktop: true),
          ),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)),
        );
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('Transfer History'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Mobile viewport (360x690)
        tester.view.physicalSize = const Size(360, 690);
        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            designSize: const Size(360, 690),
            child: const HistoryDialog(isDesktop: false),
          ),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 80)),
        );
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('Transfer History'), findsOneWidget);
        expect(
          find.textContaining('Very_Long_History_Filename_2026'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'HistoryDialog handles 300 entries with rapid scrollbar jump and tight 1.5x mobile scale cleanly',
      (tester) async {
        final tempDir = await tester.runAsync(
          () => Directory.systemTemp.createTemp('daphq_hist_perf_test_'),
        );
        HistoryService.directoryProvider = () async => tempDir!;
        addTearDown(() async {
          HistoryService.directoryProvider = null;
          await tester.runAsync(() async {
            try {
              await tempDir?.delete(recursive: true);
            } catch (_) {}
          });
        });

        final entries = List<HistoryEntryInput>.generate(
          300,
          (i) => HistoryEntryInput(
            fileName: i.isEven
                ? 'short_$i.jpg'
                : 'Very_Long_History_Filename_${i}_Archive_Backup_2026.zip',
            fileSizeMB: (i + 1) * 1.5,
            direction: i.isEven ? 'send' : 'receive',
            status: i % 10 == 0
                ? 'failed'
                : (i % 7 == 0 ? 'cancelled' : 'success'),
            localPath: i % 10 == 0 ? null : r'C:\Users\Omar\Desktop\file.zip',
          ),
        );
        await tester.runAsync(() => HistoryService.addEntries(entries));

        final cubit = _FakeTransferCubit(TransferState(model: TransferModel()));
        addTearDown(cubit.close);

        Future<void> waitForHistoryLoaded() async {
          for (int attempt = 0;
              attempt < 20 &&
                  find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
              attempt++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await tester.pump();
          }
          expect(find.byType(CircularProgressIndicator), findsNothing);
        }

        // Windows desktop: verify clean default Windows Scrollbar + instant uniform O(1) jump to tail
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = const Size(1100, 700);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          _wrapWithApp(cubit: cubit, child: const HistoryDialog(isDesktop: true)),
        );
        await waitForHistoryLoaded();
        await tester.pump();

        final historyScrollbarFinder = find.descendant(
          of: find.byType(HistoryDialog),
          matching: find.byType(Scrollbar),
        );
        expect(historyScrollbarFinder, findsOneWidget);
        expect(find.text('short_0.jpg'), findsOneWidget);

        final scrollableState = tester.state<ScrollableState>(
          find.descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          ),
        );
        final initialMax = scrollableState.position.maxScrollExtent;
        expect(initialMax, greaterThan(10000));

        // Wake the default floating desktop scrollbar thumb via initial scroll, then drag it down
        scrollableState.position.jumpTo(120);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        final scrollbarBox = tester.getRect(historyScrollbarFinder);
        await tester.dragFrom(
          Offset(scrollbarBox.right - 6, scrollbarBox.top + 20),
          Offset(0, scrollbarBox.height - 40),
        );
        await tester.pump();
        expect(scrollableState.position.pixels, greaterThan(1000));

        // Jump rapidly straight to the very bottom (simulating fast thumb yank)
        scrollableState.position.jumpTo(initialMax);
        await tester.pump();

        expect(
          find.text('Very_Long_History_Filename_299_Archive_Backup_2026.zip'),
          findsOneWidget,
        );
        // With prototypeItem uniform extent, maxScrollExtent must stay exact (no drift!)
        expect(scrollableState.position.maxScrollExtent, closeTo(initialMax, 0.01));
        expect(tester.takeException(), isNull);

        // Tight mobile viewport truly rendered at 1.5x accessibility textScale
        debugDefaultTargetPlatformOverride = null;
        tester.view.physicalSize = const Size(320, 540);
        tester.platformDispatcher.textScaleFactorTestValue = 1.5;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            designSize: const Size(320, 540),
            child: const HistoryDialog(isDesktop: false),
          ),
        );
        await waitForHistoryLoaded();
        expect(find.text('short_0.jpg'), findsOneWidget);

        final mobileScrollable = tester.state<ScrollableState>(
          find.descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          ),
        );
        final mobileMax = mobileScrollable.position.maxScrollExtent;
        mobileScrollable.position.jumpTo(mobileMax);
        await tester.pump();
        expect(
          find.text('Very_Long_History_Filename_299_Archive_Backup_2026.zip'),
          findsOneWidget,
        );
        expect(mobileScrollable.position.maxScrollExtent, closeTo(mobileMax, 0.01));
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'InfoDialog renders cleanly on small mobile and desktop viewports without overflow',
      (tester) async {
        final cubit = _FakeTransferCubit(TransferState(model: TransferModel()));
        addTearDown(cubit.close);

        for (final size in const [
          Size(320, 540),
          Size(360, 690),
          Size(1100, 700),
        ]) {
          await tester.binding.setSurfaceSize(size);
          await tester.pumpWidget(
            _wrapWithApp(cubit: cubit, child: const InfoDialog()),
          );
          await tester.pump(const Duration(milliseconds: 50));
          expect(find.text('Discover Nearby Devices'), findsOneWidget);
          expect(find.text('Pick & Send Anything'), findsOneWidget);
          expect(find.text('Accept Once — or Trust Forever'), findsOneWidget);
          expect(find.textContaining('Pro Tip:'), findsNothing);
          expect(
            tester.takeException(),
            isNull,
            reason: 'InfoDialog overflowed at $size',
          );
        }
        await tester.binding.setSurfaceSize(null);
      },
    );

    testWidgets(
      'TransferProgressView shows directLinkStatus during Direct setup and defers to peer accept prompt',
      (tester) async {
        tester.view.physicalSize = const Size(360, 690);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final cubit = _FakeTransferCubit(
          TransferState(
            showProgressView: true,
            isTransferring: true,
            isDirectLinkConnecting: true,
            directLinkStatus: 'Switching to Wi-Fi network...',
            model: TransferModel(
              status: 'Connecting...',
              phase: TransferPhase.waitingAuth,
            ),
          ),
        );
        addTearDown(cubit.close);

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: const TransferProgressView(isDesktop: false),
          ),
        );
        await tester.pump();

        expect(find.text('Switching to Wi-Fi network...'), findsOneWidget);
        expect(find.text('Connecting...'), findsNothing);

        // analyzeCount == 0 during Direct setup must NOT flash "Analyzing Files...".
        cubit.pushState(
          TransferState(
            showProgressView: true,
            isTransferring: true,
            isDirectLinkConnecting: true,
            directLinkStatus: 'Connecting directly to Omar-PC...',
            model: TransferModel(
              status: 'Analyzing Files...',
              analyzeCount: 0,
              phase: TransferPhase.analyzing,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Connecting directly to Omar-PC...'), findsOneWidget);
        expect(find.text('Analyzing Files...'), findsNothing);

        // Real multi-file folder scan (analyzeCount > 0) shows live scan count.
        cubit.pushState(
          TransferState(
            showProgressView: true,
            isTransferring: true,
            isDirectLinkConnecting: true,
            directLinkStatus: 'Connecting directly to Omar-PC...',
            model: TransferModel(
              status: 'Analyzing...',
              analyzeCount: 150,
              phase: TransferPhase.analyzing,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Analyzing...'), findsOneWidget);

        // Once the receiver accept prompt arrives, show the peer accept status.
        cubit.pushState(
          TransferState(
            showProgressView: true,
            isTransferring: true,
            isDirectLinkConnecting: true,
            directLinkStatus: 'Connecting directly to Omar-PC...',
            model: TransferModel(
              status: 'Waiting for Omar-PC to accept...',
              phase: TransferPhase.waitingAuth,
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(find.text('Waiting for Omar-PC to accept...'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'CustomSnackBar handles rapid show and same-frame hide cleanly without leaking timers',
      (tester) async {
        tester.view.physicalSize = const Size(360, 690);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final cubit = _FakeTransferCubit(TransferState(model: TransferModel()));
        addTearDown(cubit.close);

        late BuildContext capturedContext;
        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: Builder(
              builder: (ctx) {
                capturedContext = ctx;
                return const SizedBox.shrink();
              },
            ),
          ),
        );
        await tester.pump();

        // Same-frame show -> hide must not throw or leave a lingering overlay.
        CustomSnackBar.show(
          capturedContext,
          message: 'Transient notice',
          duration: const Duration(milliseconds: 200),
        );
        CustomSnackBar.hide();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('Transient notice'), findsNothing);

        // Subsequent show displays and auto-dismisses cleanly.
        CustomSnackBar.show(
          capturedContext,
          message: 'Final notice',
          duration: const Duration(milliseconds: 200),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Final notice'), findsOneWidget);

        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 450));
        expect(find.text('Final notice'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'UnifiedDashboard selection banner guides user to tap a device on radar without overflow',
      (tester) async {
        final cubit = _FakeTransferCubit(
          TransferState(
            model: TransferModel(),
            isReceiving: true,
            receiveFolder: '/storage/emulated/0/Download',
            selectedPaths: const ['/storage/emulated/0/DCIM/photo.jpg'],
          ),
        );
        addTearDown(cubit.close);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        for (final entry in const [
          (size: Size(360, 690), isDesktop: false),
          (size: Size(1280, 800), isDesktop: true),
        ]) {
          await tester.binding.setSurfaceSize(entry.size);
          await tester.pumpWidget(
            _wrapWithApp(
              cubit: cubit,
              child: UnifiedDashboard(isDesktop: entry.isDesktop),
            ),
          );
          await tester.pump(const Duration(milliseconds: 50));

          expect(find.text('1 item selected'), findsOneWidget);
          expect(
            find.text('Tap a device on the radar to send'),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        }
      },
    );

    testWidgets(
      'DeviceTransferMenu displays Direct 5GHz and LAN route readiness badges cleanly without overflow',
      (tester) async {
        final directPeer = UnifiedPeer(
          peerId: 'direct-peer-ui-1',
          name: 'Omar-Workstation-Ultra',
          platform: PeerPlatform.windows,
          lanIp: '192.168.1.40',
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
        final lanOnlyPeer = UnifiedPeer(
          peerId: 'lan-only-peer-ui-2',
          name: 'Ethernet-Desktop',
          platform: PeerPlatform.windows,
          lanIp: '192.168.1.41',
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

        final cubit = _FakeTransferCubit(
          TransferState(
            model: TransferModel(),
            localPeerId: 'local-peer-ui',
            localRadioCapabilities: const LocalRadioCapabilities(
              hasWifi: true,
              hasBle: true,
              canHostDirect5g: true,
              localPlatform: PeerPlatform.android,
            ),
            selectedPaths: const [r'C:\Users\Omar\Desktop\video.mp4'],
            unifiedPeers: [directPeer, lanOnlyPeer],
          ),
        );
        addTearDown(cubit.close);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        for (final entry in const [
          (size: Size(1100, 700), isDesktop: true),
          (size: Size(720, 420), isDesktop: true),
          (size: Size(360, 690), isDesktop: false),
        ]) {
          await tester.binding.setSurfaceSize(entry.size);
          await tester.pumpWidget(
            _wrapWithApp(
              cubit: cubit,
              child: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () => DeviceTransferMenu.show(
                    context,
                    directPeer.lanIp!,
                    directPeer.name,
                    entry.isDesktop,
                    peer: directPeer,
                  ),
                  child: const Text('Open Direct Menu'),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Open Direct Menu'));
          await tester.pump(const Duration(milliseconds: 300));

          expect(find.text('Direct 5GHz Wi-Fi • Auto'), findsOneWidget);
          expect(
            tester.takeException(),
            isNull,
            reason: 'Direct badge overflowed at ${entry.size}',
          );
        }

        // LAN-only peer shows encrypted Wi-Fi Network badge cleanly.
        await tester.binding.setSurfaceSize(const Size(360, 690));
        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => DeviceTransferMenu.show(
                  context,
                  lanOnlyPeer.lanIp!,
                  lanOnlyPeer.name,
                  false,
                  peer: lanOnlyPeer,
                ),
                child: const Text('Open LAN Menu'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open LAN Menu'));
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('Wi-Fi Network • Encrypted'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'TransferProgressView does not flash slow-speed banner during waitingAuth or analyzing phases',
      (tester) async {
        tester.view.physicalSize = const Size(360, 690);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final cubit = _FakeTransferCubit(
          TransferState(
            showProgressView: true,
            isTransferring: true,
            model: TransferModel(
              phase: TransferPhase.analyzing,
              status: 'Analyzing...',
              analyzeCount: 10,
              routeLabel: 'Wi-Fi Network',
              speed: 0.0,
            ),
          ),
        );
        addTearDown(cubit.close);

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: const TransferProgressView(isDesktop: false),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));

        for (int i = 1; i <= 8; i++) {
          cubit.pushState(
            TransferState(
              showProgressView: true,
              isTransferring: true,
              model: TransferModel(
                phase: i <= 4
                    ? TransferPhase.analyzing
                    : TransferPhase.waitingAuth,
                status: i <= 4
                    ? 'Analyzing...'
                    : 'Waiting for Peer to accept...',
                routeLabel: 'Wi-Fi Network',
                speed: 0.0,
                transferred: 0.0,
                progress: 0.0,
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(
          find.text('Slow speed? Get 10x faster speed now!'),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'AnimatedBackground and OrbitalRadar animate cleanly across frames without painter errors',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(400, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final cubit = _FakeTransferCubit(
          TransferState(
            model: TransferModel(),
            isReceiving: true,
            discoveredDevices: [
              DiscoveryModel(
                ip: '192.168.1.44',
                name: 'Pixel 9',
                lastSeen: DateTime.now(),
              ),
            ],
          ),
        );
        addTearDown(cubit.close);

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: const Stack(
              children: [
                AnimatedBackground(particleCount: 20),
                Center(child: OrbitalRadar(isDesktop: false, size: 280)),
              ],
            ),
          ),
        );

        for (int i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(find.text('Pixel 9'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('resolvePickedDirectoryPath & DesktopWindowHelper', () {
    test('resolves file:// and Android SAF content:// directory URIs cleanly', () {
      expect(resolvePickedDirectoryPath(null), isNull);

      expect(
        resolvePickedDirectoryPath(
          Uri.parse('file:///C:/Users/Omar/Downloads/Daphq/'),
          windows: true,
        ),
        r'C:\Users\Omar\Downloads\Daphq',
      );
      expect(
        resolvePickedDirectoryPath(
          Uri.parse('file:///C:/'),
          windows: true,
        ),
        r'C:\',
      );
      expect(
        resolvePickedDirectoryPath(
          Uri.parse('file:///home/omar/Downloads/'),
          windows: false,
        ),
        '/home/omar/Downloads',
      );
      expect(
        resolvePickedDirectoryPath(
          Uri.parse(
            'content://com.android.externalstorage.documents/tree/primary%3ADownload%2FDaphq',
          ),
        ),
        '/storage/emulated/0/Download/Daphq',
      );
      expect(
        resolvePickedDirectoryPath(
          Uri.parse(
            'content://com.android.externalstorage.documents/tree/1234-5678%3AMusic%2FRock',
          ),
        ),
        '/storage/1234-5678/Music/Rock',
      );
      expect(
        resolvePickedDirectoryPath(
          Uri.parse(
            'content://com.android.externalstorage.documents/tree/home%3AWork',
          ),
        ),
        '/storage/emulated/0/Documents/Work',
      );
      expect(
        resolvePickedDirectoryPath(
          Uri.parse(
            'content://com.android.providers.downloads.documents/tree/downloads',
          ),
        ),
        '/storage/emulated/0/Download',
      );
      expect(
        resolvePickedDirectoryPath(
          Uri.parse(
            'content://com.android.providers.downloads.documents/tree/raw%3A%2Fstorage%2Femulated%2F0%2FDownload%2FExport',
          ),
        ),
        '/storage/emulated/0/Download/Export',
      );
      // Regression: do not double-decode '%' or '%20' in folder names.
      expect(
        resolvePickedDirectoryPath(
          Uri.parse(
            'content://com.android.externalstorage.documents/tree/primary%3ADownload%2F100%25%20Done',
          ),
        ),
        '/storage/emulated/0/Download/100% Done',
      );
      expect(
        resolvePickedDirectoryPath(
          Uri.parse(
            'content://com.android.externalstorage.documents/tree/primary%3Atest%2520dir',
          ),
        ),
        '/storage/emulated/0/test%20dir',
      );
      // Regression: accept NTFS 16-hex and ext4/F2FS RFC 4122 volume UUIDs,
      // and reject traversal segments in Downloads raw: URIs.
      expect(
        resolvePickedDirectoryPath(
          Uri.parse(
            'content://com.android.externalstorage.documents/tree/01D8A3F4B2C1E5F6%3ABackups',
          ),
        ),
        '/storage/01D8A3F4B2C1E5F6/Backups',
      );
      expect(
        resolvePickedDirectoryPath(
          Uri.parse(
            'content://com.android.externalstorage.documents/tree/550e8400-e29b-41d4-a716-446655440000%3AMedia',
          ),
        ),
        '/storage/550e8400-e29b-41d4-a716-446655440000/Media',
      );
      expect(
        resolvePickedDirectoryPath(
          Uri.parse(
            'content://com.android.providers.downloads.documents/tree/raw%3A%2Fstorage%2Femulated%2F0%2FDownload%2F..%2F..%2Fetc',
          ),
        ),
        isNull,
      );
      // Regression: reject unsupported virtual downloads IDs and cloud SAF authorities.
      expect(
        resolvePickedDirectoryPath(
          Uri.parse(
            'content://com.android.providers.downloads.documents/tree/msd%3A1000000033',
          ),
        ),
        isNull,
      );
      expect(
        resolvePickedDirectoryPath(
          Uri.parse(
            'content://com.google.android.apps.docs.storage/tree/opaque-cloud-folder',
          ),
        ),
        isNull,
      );
    });

    test('DesktopWindowHelper degrades safely in headless test environments', () async {
      await DesktopWindowHelper.focus();
      await DesktopWindowHelper.bringToFront();
      // Should never throw when nativeapi DLL/window handle is unavailable.
      expect(true, isTrue);
    });
  });

  group('Refutation Gate UI & Click-Path Regressions', () {
    testWidgets(
      'OrbitalRadar central node reads live receiveFolder instead of stale closure',
      (tester) async {
        tester.view.physicalSize = const Size(360, 690);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final cubit = _FakeTransferCubit(
          TransferState(
            model: TransferModel(),
            isReceiving: false,
            isLocatingFolder: false,
            receiveFolder: null,
          ),
        );
        addTearDown(cubit.close);

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: const Center(child: OrbitalRadar(isDesktop: false, size: 260)),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));

        // Update receiveFolder while isReceiving stays false (outside buildWhen).
        cubit.pushState(cubit.state.copyWith(receiveFolder: '/storage/emulated/0/Download/Daphq'));
        await tester.pump(const Duration(milliseconds: 50));

        await tester.tap(find.byType(SleekDeviceIcon).first);
        await tester.pump(const Duration(milliseconds: 50));
        expect(cubit.startedReceiver, isTrue);
      },
    );

    testWidgets(
      'DeviceTransferMenu detects 1-peer offline, disables offline/unreachable Send, keeps CustomScrollView persistent, and auto-dismisses',
      (tester) async {
        final peer = UnifiedPeer(
          peerId: 'peer-menu-1',
          name: 'Pixel 9',
          platform: PeerPlatform.android,
          lanIp: '192.168.1.40',
          caps: const PeerCapabilities(
            tlsSupported: true,
            direct5gHostCapable: true,
            directClientCapable: true,
            multiStreamSupported: true,
            platform: PeerPlatform.android,
          ),
          lastSeenLan: DateTime.now(),
        );

        // Start with ONLY 1 peer (the most common 2-device setup) so removing it
        // transitions unifiedPeers [peer] -> [] and must genuinely show offline.
        final cubit = _FakeTransferCubit(
          TransferState(
            model: TransferModel(),
            selectedPaths: const ['/tmp/demo.jpg'],
            unifiedPeers: [peer],
            localRadioCapabilities: const LocalRadioCapabilities(
              hasWifi: true,
              hasBle: false,
              canHostDirect5g: true,
              localPlatform: PeerPlatform.android,
            ),
          ),
        );
        addTearDown(cubit.close);

        // Tight landscape height (720x420) @ 1.5x text scale must not overflow.
        await tester.binding.setSurfaceSize(const Size(720, 420));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: Size(720, 420),
              textScaler: TextScaler.linear(1.5),
            ),
            child: _wrapWithApp(
              cubit: cubit,
              designSize: const Size(720, 420),
              child: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => DeviceTransferMenu.show(
                    ctx,
                    '192.168.1.40',
                    'Pixel 9',
                    false,
                    peer: peer,
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Send to Pixel 9'), findsOneWidget);
        expect(find.byType(CustomScrollView), findsOneWidget);
        expect(tester.takeException(), isNull);

        // 1. Unreachable peer (BLE-only while local BLE is off) disables Send.
        final unreachablePeer = UnifiedPeer(
          peerId: 'peer-menu-1',
          name: 'Pixel 9',
          platform: PeerPlatform.android,
          bleAddress: 'AA:BB:CC:DD:EE:09',
          lastSeenBle: DateTime.now(),
        );
        cubit.pushState(cubit.state.copyWith(unifiedPeers: [unreachablePeer]));
        await tester.pump(const Duration(milliseconds: 100));
        final unreachableBtn = tester.widget<AnimatedPressButton>(
          find.ancestor(
            of: find.text('Unavailable'),
            matching: find.byType(AnimatedPressButton),
          ),
        );
        expect(unreachableBtn.onPressed, isNull);
        expect(find.text('Unavailable'), findsOneWidget);
        await tester.tap(find.text('Unavailable'));
        await tester.pump(const Duration(milliseconds: 50));
        expect(cubit.sendToPeerCalls, 0);

        // 2. Removing the ONLY peer ([peer] -> []) marks it offline & disables Send.
        cubit.pushState(cubit.state.copyWith(unifiedPeers: const []));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Device offline'), findsOneWidget);
        expect(find.text('Device Offline'), findsOneWidget);
        final offlineBtn = tester.widget<AnimatedPressButton>(
          find.ancestor(
            of: find.text('Device Offline'),
            matching: find.byType(AnimatedPressButton),
          ),
        );
        expect(offlineBtn.onPressed, isNull);
        await tester.tap(find.text('Device Offline'));
        await tester.pump(const Duration(milliseconds: 50));
        expect(cubit.sendToPeerCalls, 0);

        // 3. Incoming transfer starting auto-dismisses the bottom sheet cleanly.
        cubit.pushState(
          cubit.state.copyWith(isReceivingActive: true, showProgressView: true),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Send to Pixel 9'), findsNothing);
      },
    );

    testWidgets(
      'InfoDialog and UpdateDialog render cleanly inside real showDialog on tight viewports at 1.5x textScale',
      (tester) async {
        final cubit = _FakeTransferCubit(TransferState(model: TransferModel()));
        addTearDown(cubit.close);

        for (final size in const [Size(320, 540), Size(720, 420)]) {
          await tester.binding.setSurfaceSize(size);
          await tester.pumpWidget(
            MediaQuery(
              data: MediaQueryData(
                size: size,
                textScaler: const TextScaler.linear(1.5),
              ),
              child: _wrapWithApp(
                cubit: cubit,
                designSize: size,
                child: Builder(
                  builder: (ctx) => Column(
                    children: [
                      ElevatedButton(
                        onPressed: () => InfoDialog.show(ctx),
                        child: const Text('Info'),
                      ),
                      ElevatedButton(
                        onPressed: () => showDialog(
                          context: ctx,
                          builder: (_) => const UpdateDialog(
                            newVersion: '3.1.0',
                            whatsNew:
                                '# Highlights\n- `Direct 5GHz` speed\n> Quoted note\n```\ncode block\n```',
                            downloadUrl: 'https://daphq.omar-afifi.com/app.apk',
                            isDesktop: false,
                          ),
                        ),
                        child: const Text('Update'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );

          await tester.tap(find.text('Info'));
          await tester.pump(const Duration(milliseconds: 200));
          expect(
            tester.takeException(),
            isNull,
            reason: 'InfoDialog overflowed at $size @ 1.5x',
          );
          await tester.tap(find.text('Got it'));
          await tester.pump(const Duration(milliseconds: 200));

          await tester.tap(find.text('Update'));
          await tester.pump(const Duration(milliseconds: 200));
          expect(
            tester.takeException(),
            isNull,
            reason: 'UpdateDialog overflowed at $size @ 1.5x',
          );
          await tester.ensureVisible(find.text('Later'));
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tap(find.text('Later'));
          await tester.pump(const Duration(milliseconds: 200));
        }
        await tester.binding.setSurfaceSize(null);
      },
    );

    testWidgets(
      'TransferProgressView shows 1-tap Retry, suppresses slow-speed tip on Direct Hotspot, and shows it on slow Wi-Fi LAN',
      (tester) async {
        tester.view.physicalSize = const Size(360, 690);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final cubit = _FakeTransferCubit(
          TransferState(
            showProgressView: true,
            isTransferring: false,
            isLastTransferIncoming: false,
            canRetryLastSend: true,
            model: TransferModel(
              status: 'Connection lost',
              fileName: 'clip.mp4',
              totalSize: 10.0,
              transferred: 2.0,
              progress: 0.2,
              phase: TransferPhase.failed,
            ),
          ),
        );
        addTearDown(cubit.close);

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: const TransferProgressView(isDesktop: false),
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('Retry'), findsOneWidget);
        expect(find.text('Dismiss'), findsOneWidget);
        await tester.tap(find.text('Retry'));
        await tester.pump(const Duration(milliseconds: 50));
        expect(cubit.retriedLastSend, isTrue);

        // 8 slow frames on 'Direct Hotspot' must suppress the slow-speed banner.
        for (int i = 1; i <= 8; i++) {
          cubit.pushState(
            cubit.state.copyWith(
              isTransferring: true,
              canRetryLastSend: false,
              model: TransferModel(
                status: 'Sending files...',
                fileName: 'clip.mp4',
                totalSize: 10.0,
                transferred: 0.1 * i,
                progress: 0.01 * i,
                speed: 0.5 + (i * 0.01),
                routeLabel: 'Direct Hotspot',
                phase: TransferPhase.sending,
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(
          find.text('Slow speed? Get 10x faster speed now!'),
          findsNothing,
        );

        // 7 slow frames on 'Wi-Fi Network' MUST surface the slow-speed banner.
        for (int i = 1; i <= 7; i++) {
          cubit.pushState(
            cubit.state.copyWith(
              isTransferring: true,
              model: TransferModel(
                status: 'Sending files...',
                fileName: 'clip.mp4',
                totalSize: 10.0,
                transferred: 1.0 + 0.1 * i,
                progress: 0.1 + 0.01 * i,
                speed: 0.4 + (i * 0.01),
                routeLabel: 'Wi-Fi Network',
                phase: TransferPhase.sending,
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(
          find.text('Slow speed? Get 10x faster speed now!'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'DiscoveryStatusBanner failed troubleshooting AlertDialog is scrollable without overflow at 320x540 @ 1.5x',
      (tester) async {
        const tightSize = Size(320, 540);
        await tester.binding.setSurfaceSize(tightSize);
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final cubit = _FakeTransferCubit(TransferState(model: TransferModel()));
        addTearDown(cubit.close);
        final statusController = StreamController<ServiceStatus>.broadcast();
        addTearDown(statusController.close);
        final discovery = _StubDiscoveryService(
          status: ServiceStatus.failed,
          stream: statusController.stream,
        );

        await tester.pumpWidget(
          MediaQuery(
            data: const MediaQueryData(
              size: tightSize,
              textScaler: TextScaler.linear(1.5),
            ),
            child: _wrapWithApp(
              cubit: cubit,
              designSize: tightSize,
              child: DiscoveryStatusBanner(discoveryService: discovery),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 100));

        await tester.tap(find.text('How to fix this?'));
        await tester.pump(const Duration(milliseconds: 200));
        expect(tester.takeException(), isNull);
        final dialog = tester.widget<AlertDialog>(find.byType(AlertDialog));
        expect(dialog.scrollable, isTrue);
      },
    );

    testWidgets(
      'TransferProgressView hides 0.0 MB/s outside active byte transfer and never flashes danger red during idle or dismiss animations',
      (tester) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final cubit = _FakeTransferCubit(
          TransferState(
            showProgressView: true,
            isTransferring: true,
            model: TransferModel(
              phase: TransferPhase.waitingAuth,
              status: 'Switching to Wi-Fi network...',
              fileName: 'Daphq-v3.1.0.apk',
              speed: 0.0,
            ),
          ),
        );
        addTearDown(cubit.close);

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            child: BlocSelector<TransferCubit, TransferState, bool>(
              selector: (s) => s.showProgressView,
              builder: (context, showProgress) {
                return AnimatedSwitcher(
                  duration: const Duration(milliseconds: 300),
                  child: showProgress
                      ? const TransferProgressView(
                          key: ValueKey('progress'),
                          isDesktop: false,
                        )
                      : const SizedBox.shrink(key: ValueKey('home')),
                );
              },
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // 1. No misleading 0.0 MB/s before transfer starts.
        expect(find.text('0.0 MB/s'), findsNothing);

        // 2. Live sending phase DOES show active speed.
        cubit.pushState(
          TransferState(
            showProgressView: true,
            isTransferring: true,
            model: TransferModel(
              phase: TransferPhase.sending,
              status: 'Sending Data...',
              fileName: 'Daphq-v3.1.0.apk',
              progress: 0.5,
              totalSize: 21.9,
              transferred: 11.0,
              speed: 57.9,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('57.9 MB/s'), findsOneWidget);

        // 3. Finalizing ("Finishing up...") and Done ("Transfer Complete!") must NOT show 0.0 MB/s.
        cubit.pushState(
          TransferState(
            showProgressView: true,
            isTransferring: true,
            model: TransferModel(
              phase: TransferPhase.finalizing,
              status: 'Finishing up...',
              fileName: 'Daphq-v3.1.0.apk',
              progress: 1.0,
              totalSize: 21.9,
              transferred: 21.9,
              avgSpeed: '57.90',
              speed: 0.0,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 60));
        expect(find.text('0.0 MB/s'), findsNothing);
        expect(find.text('Avg: 57.90 MB/s'), findsOneWidget);

        cubit.pushState(
          TransferState(
            showProgressView: true,
            isTransferring: false,
            model: TransferModel(
              phase: TransferPhase.done,
              status: 'Transfer Complete!',
              fileName: 'Daphq-v3.1.0.apk',
              progress: 1.0,
              totalSize: 21.9,
              transferred: 21.9,
              avgSpeed: '63.61',
              totalTime: '0.3',
              speed: 0.0,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('0.0 MB/s'), findsNothing);
        expect(find.text('Avg: 63.61 MB/s | Time: 0.3s'), findsOneWidget);

        // 4. Dismissing progress back to home must NEVER flash AppColors.danger / "Transfer Failed"
        // while AnimatedSwitcher animates TransferProgressView out, even if model resets to idle "".
        cubit.pushState(
          TransferState(
            showProgressView: false,
            isTransferring: false,
            isReceivingActive: false,
            model: TransferModel(
              status: '',
              transferred: 0,
              totalSize: 0,
              progress: 0,
              fileName: '',
            ),
          ),
        );
        for (final ms in [16, 80, 150]) {
          await tester.pump(Duration(milliseconds: ms));
          expect(find.text('Transfer Failed'), findsNothing);
          final dangerTexts = tester
              .widgetList<Text>(find.byType(Text))
              .where((t) => t.style?.color == AppColors.danger)
              .toList();
          expect(dangerTexts, isEmpty);
        }
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'OrbitalRadar orbiting peer nodes remain clickable at all 4 quadrant angles after GPU Transform.translate optimization',
      (tester) async {
        tester.view.physicalSize = const Size(420, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final peers = List<UnifiedPeer>.generate(
          4,
          (i) => UnifiedPeer(
            peerId: 'orbit-peer-$i',
            name: 'Peer-$i',
            platform: PeerPlatform.android,
            lanIp: '192.168.1.${50 + i}',
            caps: const PeerCapabilities(
              tlsSupported: true,
              direct5gHostCapable: true,
              directClientCapable: true,
              multiStreamSupported: true,
              platform: PeerPlatform.android,
            ),
            lastSeenLan: DateTime.now(),
          ),
        );

        final cubit = _FakeTransferCubit(
          TransferState(
            model: TransferModel(),
            isReceiving: true,
            unifiedPeers: peers,
            discoveredDevices: peers
                .map((p) => p.toDiscoveryModel())
                .toList(growable: false),
            localRadioCapabilities: const LocalRadioCapabilities(
              hasWifi: true,
              hasBle: false,
              canHostDirect5g: true,
              localPlatform: PeerPlatform.windows,
            ),
          ),
        );
        addTearDown(cubit.close);

        await tester.pumpWidget(
          _wrapWithApp(
            cubit: cubit,
            designSize: const Size(420, 820),
            child: const SizedBox(
              height: 460,
              child: Center(child: OrbitalRadar(isDesktop: false, size: 320)),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 50));

        // Tap EVERY orbiting node across all 4 quadrants (0°, 90°, 180°, 270°)
        // and verify DeviceTransferMenu genuinely opens for each one.
        for (int i = 0; i < 4; i++) {
          final targetName = 'Peer-$i';
          expect(find.text(targetName), findsOneWidget);
          await tester.tap(find.text(targetName));
          await tester.pump(const Duration(milliseconds: 250));
          expect(
            find.text('Send to $targetName'),
            findsOneWidget,
            reason:
                'Orbiting peer $targetName failed hit-testing and did not open DeviceTransferMenu',
          );
          // Dismiss the opened bottom sheet before testing the next quadrant.
          Navigator.of(tester.element(find.text('Send to $targetName'))).pop();
          await tester.pump(const Duration(milliseconds: 250));
        }
        expect(tester.takeException(), isNull);
      },
    );
  });
}
