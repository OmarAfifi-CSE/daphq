import 'dart:async';
import 'dart:io';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:path/path.dart' as p;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:path_provider/path_provider.dart';
import 'package:device_info_plus/device_info_plus.dart';

import '../controllers/sender_controller.dart';
import '../controllers/receiver_controller.dart';
import '../controllers/v2_protocol_framing.dart'
    show DirectControlRequest, generateTransferSessionId, sendDirectControl;
import '../services/discovery_service.dart';
import '../services/history_service.dart';
import 'package:file_picker/file_picker.dart';
import '../models/transfer_model.dart';
import '../fabric/ble_beacon_codec.dart';
import '../fabric/direct_native_bridge.dart';
import '../fabric/peer_models.dart';
import '../fabric/peer_registry.dart';
import '../fabric/smart_link_evaluator.dart';
import '../security/device_identity_service.dart';
import '../security/trusted_devices_service.dart';
import 'transfer_state.dart';
import '../core/app_constants.dart';
import '../core/desktop_window_helper.dart';
import '../core/file_utils.dart';
import '../core/picked_directory_resolver.dart';
import '../services/native_share_service.dart';
import '../main.dart';

typedef DirectControlSenderFn = Future<Map<String, dynamic>> Function({
  required String host,
  required int port,
  required DeviceIdentity localIdentity,
  required String localDeviceName,
  required int localPort,
  required String action,
  String? expectedPeerFingerprint,
  Future<bool> Function(String actualFingerprint)? onVerifyPeerFingerprint,
  String? ssid,
  String? psk,
  String? hostIp,
  bool reverseConnect,
  int? frequencyMhz,
  String? reverseToken,
  Duration connectTimeout,
  Duration responseTimeout,
});

typedef HostedClientProberFn = Future<bool> Function(
  String ip,
  int port, {
  String? expectedFingerprint,
  String? expectedFingerprintPrefix,
});

class TransferCubit extends Cubit<TransferState> {
  final SenderController _sender;
  final ReceiverController _receiver;
  final DiscoveryService discoveryService;
  final DeviceIdentityService _identityService;
  final TrustedDevicesService _trustedDevicesService;
  final DirectNativeBridge _directBridge;
  final SmartLinkEvaluator _linkEvaluator;
  final PeerRegistry _peerRegistry;
  final DirectControlSenderFn? _directControlSenderOverride;
  final DirectControlSenderFn _directControlSender;
  final HostedClientProberFn? _hostedClientProberOverride;
  final Duration _existingClientProbeGrace;

  Completer<bool>? _authCompleter;
  TransferAuthRequest? _pendingAuthV2Request;
  Completer<bool>? _notifCompleter;
  StreamSubscription? _discoverySubscription;
  StreamSubscription? _heartbeatSubscription;
  StreamSubscription? _directEventsSubscription;
  StreamSubscription? _peersSubscription;
  StreamSubscription? _connectivitySubscription;
  Timer? _peerPruneTimer;
  bool _isStartingReceiver = false;
  int _receiverSessionSeq = 0;
  int _receiveCancelGeneration = 0;
  bool _pendingCancelledReceiveHistoryLog = false;
  bool _isPreparingSend = false;
  int _sendSessionToken = 0;
  Future<void> _receiverUpdateChain = Future<void>.value();
  Future<void>? _pendingDirectStopFuture;

  // Retained for 1-tap Retry on failed/cancelled outgoing sends.
  List<String>? _lastAttemptedSendPaths;
  UnifiedPeer? _lastAttemptedSendPeer;
  String? _lastAttemptedTargetIp;

  DeviceIdentity? _localIdentity;
  LocalRadioCapabilities? _localRadioCaps;
  PeerCapabilities _localPeerCaps = const PeerCapabilities();
  bool _bleDiscoveryStarted = false;
  bool _isHandlingIncomingDirect = false;
  final Set<String> _activeLanIps = <String>{};
  Completer<DirectGattLinkRequestEvent>? _pendingHostReadyCompleter;
  String? _pendingHostReadyPeerId;
  String? _pendingHostReadyRequestId;
  String? _pendingHostReadyExpectedFp;
  String? _pendingHostReadyExpectedFpPrefix;
  bool _activeHostedDirectSession = false;
  int _hostedDirectSessionEpoch = 0;
  int _scheduledHostedStopEpoch = -1;
  TransferPhase _lastReceiverPhase = TransferPhase.idle;
  String? _activeHostedDirectOwnerPeerId;
  String? _activeHostedDirectOwnerFp;
  bool _isStartingHostedDirect = false;
  bool _isDirectTransferActive = false;
  bool _activeDirectJoinFailed = false;
  bool _activeDirectPeerResponded = false;
  String? _activeDirectRequestId;
  String? _activeDirectPeerId;
  String? _activeDirectExpectedFp;
  String? _activeDirectExpectedFpPrefix;
  Timer? _hostedDirectWatchdogTimer;
  String? _activeDirectRouteLabel;
  int? _activeDirectFrequencyMhz;
  String? _activeDirectSubnetPrefix;
  Completer<void>? _hostedDirectAbortCompleter;
  int _activeListenPort = AppConstants.transferPort;
  bool _sendingIsolationActive = false;
  DateTime? _lastForegroundNotificationUpdate;
  final Map<String, DateTime> _peersLackingDirect5gHostUntil =
      <String, DateTime>{};
  DateTime? _localDirect5gHostSuppressUntil;
  bool _nativeCanHostDirect5g = false;
  Completer<void>? _pendingIncomingJoinFreqCompleter;

  static String? _extractIpv4SubnetPrefix(String? ip) {
    if (ip == null) return null;
    final trimmed = ip.trim();
    final parts = trimmed.split('.');
    if (parts.length != 4) return null;
    for (final part in parts) {
      final octet = int.tryParse(part);
      if (octet == null || octet < 0 || octet > 255) return null;
    }
    return '${parts[0]}.${parts[1]}.${parts[2]}.';
  }

  Completer<void> _resetHostedDirectAbortCompleter() {
    final prev = _hostedDirectAbortCompleter;
    if (prev != null && !prev.isCompleted) {
      prev.complete();
    }
    final next = Completer<void>();
    _hostedDirectAbortCompleter = next;
    return next;
  }

  bool _isPeerLackingDirect5gHost(String peerId) {
    final key = peerId.trim().toLowerCase();
    final expiry = _peersLackingDirect5gHostUntil[key];
    if (expiry == null) return false;
    if (DateTime.now().isAfter(expiry)) {
      _peersLackingDirect5gHostUntil.remove(key);
      return false;
    }
    return true;
  }

  void _markPeerLackingDirect5gHost(
    String peerId, {
    required bool isUnsupported,
  }) {
    final now = DateTime.now();
    _peersLackingDirect5gHostUntil.removeWhere((_, exp) => now.isAfter(exp));
    final ttl = isUnsupported
        ? const Duration(minutes: 5)
        : const Duration(seconds: 60);
    _peersLackingDirect5gHostUntil[peerId.trim().toLowerCase()] = now.add(ttl);
  }

  void _suppressLocalDirect5gHostTemporarily() {
    _localDirect5gHostSuppressUntil = DateTime.now().add(
      const Duration(minutes: 5),
    );
    final updatedCaps = _localRadioCaps?.copyWith(canHostDirect5g: false);
    if (updatedCaps != null) {
      _localRadioCaps = updatedCaps;
      unawaited(
        _applyLocalCapabilities(
          updatedCaps,
          restartBleIfNeeded: false,
        ),
      );
    }
  }

  LocalRadioCapabilities _effectiveLocalRadioCapabilities() {
    final suppressUntil = _localDirect5gHostSuppressUntil;
    if (suppressUntil != null && DateTime.now().isAfter(suppressUntil)) {
      _localDirect5gHostSuppressUntil = null;
      if (_nativeCanHostDirect5g && _localRadioCaps != null) {
        final restored = _localRadioCaps!.copyWith(canHostDirect5g: true);
        _localRadioCaps = restored;
        unawaited(
          _applyLocalCapabilities(
            restored,
            restartBleIfNeeded: false,
          ),
        );
      }
    }
    return _localRadioCaps ??
        LocalRadioCapabilities.fallbackForPlatform(
          DirectNativeBridge.currentPlatform(),
        );
  }

  void _setActiveDirectFrequency(int? frequencyMhz) {
    if (frequencyMhz != null && frequencyMhz > 0) {
      _activeDirectFrequencyMhz = frequencyMhz;
    }
    _activeDirectRouteLabel =
        directRouteLabelForFrequency(_activeDirectFrequencyMhz ?? frequencyMhz);
  }
  bool _receivingIsolationActive = false;
  bool _appliedTransferIsolation = false;

  String? get _stableDirectSsidTag =>
      deriveStableDirectSsidTag(_localIdentity?.peerId ?? state.localPeerId);

  Future<void> _syncTransferIsolation({bool? sending, bool? receiving}) async {
    if (sending != null) _sendingIsolationActive = sending;
    if (receiving != null) _receivingIsolationActive = receiving;
    final bool desired = _sendingIsolationActive || _receivingIsolationActive;
    if (desired == _appliedTransferIsolation) return;
    _appliedTransferIsolation = desired;
    discoveryService.setBroadcastPaused(desired);
    await _directBridge.setTransferPowerLock(desired);
  }

  void _safeEmit(TransferState nextState) {
    if (!isClosed) {
      emit(nextState);
    }
  }

  TransferCubit({
    SenderController? sender,
    ReceiverController? receiver,
    DiscoveryService? discoveryService,
    DeviceIdentityService? identityService,
    TrustedDevicesService? trustedDevicesService,
    DirectNativeBridge? directBridge,
    SmartLinkEvaluator? linkEvaluator,
    PeerRegistry? peerRegistry,
    DirectControlSenderFn? directControlSender,
    HostedClientProberFn? hostedClientProber,
    this._existingClientProbeGrace = const Duration(seconds: 3),
    bool autoStart = true,
  }) : _sender = sender ?? SenderController(),
       _receiver = receiver ?? ReceiverController(),
       discoveryService = discoveryService ?? DiscoveryService(),
       _identityService = identityService ?? DeviceIdentityService(),
       _trustedDevicesService =
           trustedDevicesService ?? TrustedDevicesService(),
       _directBridge = directBridge ?? DirectNativeBridge(),
       _linkEvaluator = linkEvaluator ?? const SmartLinkEvaluator(),
       _peerRegistry = peerRegistry ?? PeerRegistry(),
       _directControlSenderOverride = directControlSender,
       _directControlSender = directControlSender ?? sendDirectControl,
       _hostedClientProberOverride = hostedClientProber,
       super(TransferState(model: TransferModel())) {
    _bindPeerStreams();
    if (autoStart) {
      if (Platform.isAndroid) {
        FlutterForegroundTask.addTaskDataCallback(_onReceiveTaskData);
      }
      _initConnectivityListener();
      _initDiscovery();
      _startReceiverAutomatically();
    }
  }

  void _bindPeerStreams() {
    _peersSubscription = _peerRegistry.peersStream.listen((peers) {
      if (isClosed) return;
      final models = peers
          .map((p) => p.toDiscoveryModel())
          .toList(growable: false);
      emit(state.copyWith(unifiedPeers: peers, discoveredDevices: models));
    });

    _directEventsSubscription = _directBridge.events.listen(
      _handleDirectFabricEvent,
    );

    _heartbeatSubscription = discoveryService.heartbeatStream.listen((device) {
      if (isClosed) return;
      if (_localIdentity != null && device.peerId == _localIdentity!.peerId) {
        return;
      }
      _peerRegistry.touchLanHeartbeat(device);
    });

    _discoverySubscription = discoveryService.devicesStream.listen((devices) {
      if (isClosed) return;
      final nextIps = devices.map((d) => d.ip).toSet();
      for (final staleIp in _activeLanIps.difference(nextIps)) {
        _peerRegistry.detachLanIp(staleIp);
      }
      for (final d in devices) {
        if (_localIdentity != null && d.peerId == _localIdentity!.peerId) {
          continue;
        }
        _peerRegistry.upsertLanDiscovery(d);
      }
      _activeLanIps
        ..clear()
        ..addAll(nextIps);
    });
  }

  Future<void> initializeFabric({String? deviceName}) async {
    if (deviceName != null && deviceName.isNotEmpty && !isClosed) {
      emit(state.copyWith(deviceName: deviceName));
    }

    try {
      _localIdentity ??= await _identityService.loadOrCreate();
    } catch (_) {}

    if (isClosed) return;

    await _refreshTrustedDevices();

    final caps = await _fetchNativeCapabilities();
    if (isClosed) return;

    if (!isClosed && _localIdentity != null) {
      emit(
        state.copyWith(
          localPeerId: _localIdentity!.peerId,
          localFingerprint: _localIdentity!.certFingerprint,
        ),
      );
    }

    await _applyLocalCapabilities(
      caps,
      deviceNameOverride: deviceName,
      restartBleIfNeeded: true,
    );

    _peerPruneTimer ??= Timer.periodic(const Duration(seconds: 5), (_) {
      if (!isClosed) {
        _peerRegistry.pruneExpired();
      }
    });
  }

  Future<LocalRadioCapabilities> _fetchNativeCapabilities() async {
    try {
      return await _directBridge.getCapabilities();
    } catch (_) {
      return LocalRadioCapabilities.fallbackForPlatform(
        DirectNativeBridge.currentPlatform(),
      );
    }
  }

  /// Refreshes Wi-Fi, Bluetooth, and Nearby permissions from native OS adapters
  /// (e.g. after runtime permission prompts or returning from system settings)
  /// and automatically brings up BLE discovery when newly permitted.
  Future<void> refreshCapabilities({bool restartBleIfNeeded = true}) async {
    if (isClosed) return;
    final caps = await _fetchNativeCapabilities();
    if (isClosed) return;
    await _applyLocalCapabilities(
      caps,
      restartBleIfNeeded: restartBleIfNeeded,
    );
  }

  Future<void> _applyLocalCapabilities(
    LocalRadioCapabilities caps, {
    String? deviceNameOverride,
    bool restartBleIfNeeded = true,
  }) async {
    if (restartBleIfNeeded) {
      _nativeCanHostDirect5g = caps.canHostDirect5g;
      _localDirect5gHostSuppressUntil = null;
    }
    final prevHasBle = _localRadioCaps?.hasBle ?? false;
    final bool changed =
        _localRadioCaps != caps || state.localRadioCapabilities != caps;
    _localRadioCaps = caps;
    _localPeerCaps = PeerCapabilities(
      tlsSupported: true,
      direct5gHostCapable: caps.canHostDirect5g,
      directClientCapable: caps.canUseDirectWifi,
      multiStreamSupported: true,
      platform: caps.localPlatform,
    );

    if (changed && !isClosed) {
      emit(state.copyWith(localRadioCapabilities: caps));
    }

    if (!caps.hasBle) {
      _bleDiscoveryStarted = false;
    }

    final identity = _localIdentity;
    if (identity == null) return;

    discoveryService.updateAdvertisementMetadata(
      peerId: identity.peerId,
      certFingerprint: identity.certFingerprint,
      capabilities: _localPeerCaps,
      lanLink: caps.lanLink,
      updateLanLink: true,
      listenPort: _activeListenPort,
    );

    if (restartBleIfNeeded &&
        caps.hasBle &&
        (!prevHasBle || !_bleDiscoveryStarted)) {
      await _startBleIfReady(
        identity: identity,
        deviceName: deviceNameOverride ?? state.deviceName,
      );
    }
  }

  Future<void> _startBleIfReady({
    required DeviceIdentity identity,
    required String deviceName,
  }) async {
    try {
      final beacon = BleBeaconPayload(
        caps: _localPeerCaps,
        peerId: identity.peerId,
        fingerprintPrefix: identity.certFingerprint.substring(0, 16),
        transferPort: _activeListenPort,
      );
      final ok = await _directBridge.startBleDiscovery(
        beaconPayload: BleBeaconCodec.encode(beacon),
        peerId: identity.peerId,
        peerName: deviceName,
        fingerprint: identity.certFingerprint,
      );
      if (ok) {
        _bleDiscoveryStarted = true;
      }
    } catch (_) {}
  }

  Future<void> _refreshTrustedDevices() async {
    try {
      final trusted = await _trustedDevicesService.listTrustedDevices();
      _peerRegistry.setTrustedPeers({
        for (final d in trusted) d.peerId: d.certFingerprint,
      });
      if (!isClosed) {
        final peers = _peerRegistry.currentPeers;
        emit(
          state.copyWith(
            trustedDevices: trusted,
            unifiedPeers: peers,
            discoveredDevices: peers
                .map((p) => p.toDiscoveryModel())
                .toList(growable: false),
          ),
        );
      }
    } catch (_) {}
  }

  Future<void> revokeTrustedDevice(String peerId) async {
    try {
      await _trustedDevicesService.revokeDevice(peerId);
      await _refreshTrustedDevices();
    } catch (_) {}
  }

  Future<void> revokeTrustedDevices(Iterable<String> peerIds) async {
    try {
      await _trustedDevicesService.revokeDevices(peerIds);
      await _refreshTrustedDevices();
    } catch (_) {}
  }

  void _handleDirectFabricEvent(DirectFabricEvent event) {
    if (isClosed) return;
    if (event is DirectBleBeaconEvent) {
      final decoded = event.decodedPayload;
      if (decoded == null || decoded.peerId == _localIdentity?.peerId) {
        return;
      }
      _peerRegistry.upsertBleBeacon(
        decoded,
        bleAddress: event.bleAddress,
        deviceName: event.deviceName,
        rssi: event.rssi,
      );
      return;
    }

    if (event is DirectRadioStateEvent) {
      final caps = event.toCapabilities(DirectNativeBridge.currentPlatform());
      unawaited(
        _applyLocalCapabilities(caps, restartBleIfNeeded: true),
      );
      return;
    }

    if (event is DirectGattLinkRequestEvent) {
      if (event.action == 'hostReady' || event.action == 'hostFailed') {
        final normalizedPeer = event.peerId.trim().toLowerCase();
        final normalizedFp = event.peerFingerprint?.trim().toLowerCase();
        final matchesReq = _pendingHostReadyRequestId != null &&
            event.requestId == _pendingHostReadyRequestId;
        final matchesPeer = _pendingHostReadyPeerId == null ||
            _pendingHostReadyPeerId == normalizedPeer;

        bool matchesFp = true;
        if (_pendingHostReadyExpectedFp != null &&
            _pendingHostReadyExpectedFp!.isNotEmpty) {
          if (normalizedFp != null && normalizedFp.isNotEmpty) {
            matchesFp = normalizedFp == _pendingHostReadyExpectedFp;
          } else {
            matchesFp = matchesPeer;
          }
        } else if (_pendingHostReadyExpectedFpPrefix != null &&
            _pendingHostReadyExpectedFpPrefix!.isNotEmpty) {
          if (normalizedFp != null && normalizedFp.isNotEmpty) {
            matchesFp = normalizedFp.startsWith(
              _pendingHostReadyExpectedFpPrefix!,
            );
          } else {
            matchesFp = matchesPeer;
          }
        } else if (!matchesPeer) {
          matchesFp = false;
        }

        final validMatch = _pendingHostReadyRequestId != null
            ? (matchesReq && matchesFp)
            : matchesPeer;
        if (_pendingHostReadyCompleter != null &&
            !_pendingHostReadyCompleter!.isCompleted &&
            validMatch) {
          if (event.action == 'hostFailed') {
            _pendingHostReadyCompleter!.completeError(
              event.error ?? 'directHostFailed',
            );
          } else {
            _pendingHostReadyCompleter!.complete(event);
          }
        }
        return;
      }

      if (event.action == 'joinFailed') {
        _handleIncomingJoinFailed(
          peerId: event.peerId,
          peerFingerprint: event.peerFingerprint,
          targetRequestId: event.targetRequestId,
        );
        return;
      }

      if (event.action == 'teardown') {
        final normalizedPeer = event.peerId.trim().toLowerCase();
        final normalizedFp = event.peerFingerprint?.trim().toLowerCase();
        final bool ownerMatches =
            _activeHostedDirectSession &&
            _activeHostedDirectOwnerPeerId != null &&
            normalizedPeer == _activeHostedDirectOwnerPeerId &&
            (_activeHostedDirectOwnerFp == null ||
                (normalizedFp != null &&
                    normalizedFp == _activeHostedDirectOwnerFp));
        if (ownerMatches) {
          unawaited(_stopHostedDirectSession());
        }
        return;
      }

      if (event.action == 'joinHost') {
        unawaited(_handleIncomingJoinHost(event));
        return;
      }

      if (event.action == 'startHostAndWait') {
        unawaited(_handleIncomingStartHostRequest(event));
      }
    }
  }

  bool get _hasActiveDirectNetworkTransition =>
      _isDirectTransferActive ||
      _activeHostedDirectSession ||
      _isStartingHostedDirect ||
      _isHandlingIncomingDirect;

  void _syncDirectTransientSuppression() {
    discoveryService.setTransientStatusSuppressed(
      _hasActiveDirectNetworkTransition,
    );
  }

  bool get _isBusyForIncomingDirect =>
      isClosed ||
      state.isTransferring ||
      state.isReceivingActive ||
      state.authRequest != null ||
      _isPreparingSend ||
      _receiver.hasActiveTransfer ||
      state.isDirectLinkConnecting ||
      _activeHostedDirectSession ||
      _isStartingHostedDirect ||
      _isHandlingIncomingDirect;

  Future<({bool allowed, String? trustedFingerprint})>
  _validateIncomingDirectTrust(String peerId, String? peerFingerprint) async {
    final normalizedPeerId = peerId.trim().toLowerCase();
    final trusted = normalizedPeerId.isNotEmpty
        ? await _trustedDevicesService.getDevice(normalizedPeerId)
        : null;
    if (trusted != null &&
        peerFingerprint != null &&
        peerFingerprint.trim().isNotEmpty &&
        trusted.certFingerprint.trim().toLowerCase() !=
            peerFingerprint.trim().toLowerCase()) {
      return (allowed: false, trustedFingerprint: null);
    }
    return (allowed: true, trustedFingerprint: trusted?.certFingerprint);
  }

  Future<Map<String, dynamic>> _handleDirectControlRequest(
    DirectControlRequest req,
  ) async {
    if (!req.isIdentityVerified) {
      return <String, dynamic>{'ok': false, 'error': 'unverifiedSender'};
    }
    if (req.action == 'teardown') {
      final normalizedPeer = req.senderPeerId.trim().toLowerCase();
      final normalizedFp = req.senderFingerprint?.trim().toLowerCase();
      final bool ownerMatches =
          _activeHostedDirectSession &&
          _activeHostedDirectOwnerPeerId != null &&
          normalizedPeer == _activeHostedDirectOwnerPeerId &&
          (_activeHostedDirectOwnerFp == null ||
              (normalizedFp != null &&
                  normalizedFp == _activeHostedDirectOwnerFp));
      if (!ownerMatches) {
        return <String, dynamic>{'ok': false, 'error': 'unauthorizedTeardown'};
      }
      await _stopHostedDirectSession();
      return <String, dynamic>{'ok': true};
    }
    if (req.action == 'joinFailed') {
      final handled = _handleIncomingJoinFailed(
        peerId: req.senderPeerId,
        peerFingerprint: req.senderFingerprint,
        targetRequestId: req.targetRequestId ?? req.reverseToken,
      );
      return <String, dynamic>{'ok': handled};
    }
    if (state.receiveFolder == null) {
      return <String, dynamic>{'ok': false, 'error': 'receiverFolderUnset'};
    }
    if (_isBusyForIncomingDirect) {
      return <String, dynamic>{'ok': false, 'error': 'busy'};
    }

    if (req.action == 'joinHost') {
      if (req.ssid == null || req.psk == null) {
        return <String, dynamic>{'ok': false, 'error': 'missingCredentials'};
      }
      // Claim incoming direct slot synchronously before any await to prevent
      // concurrent BLE + LAN direct control TOCTOU races.
      _isHandlingIncomingDirect = true;
      bool handedOff = false;
      try {
        final trust = await _validateIncomingDirectTrust(
          req.senderPeerId,
          req.senderFingerprint,
        );
        if (!trust.allowed) {
          return <String, dynamic>{'ok': false, 'error': 'fingerprintMismatch'};
        }
        handedOff = true;
        unawaited(
          _handleIncomingJoinHost(
            DirectGattLinkRequestEvent(
              requestId: req.requestId,
              peerId: req.senderPeerId,
              peerName: req.senderDeviceName,
              peerFingerprint: req.senderFingerprint,
              action: 'joinHost',
              ssid: req.ssid,
              psk: req.psk,
              hostIp: req.hostIp,
              port: req.port,
              useReverseConnect: req.useReverseConnect,
              frequencyMhz: req.frequencyMhz,
              reverseToken: req.reverseToken,
            ),
            cameFromLan: true,
            senderLanIp: req.senderIp,
            alreadyClaimedSlot: true,
          ),
        );
        return <String, dynamic>{'ok': true, 'requestId': req.requestId};
      } finally {
        if (!handedOff) {
          _isHandlingIncomingDirect = false;
        }
      }
    }

    if (req.action == 'startHostAndWait') {
      // Claim host-start lock synchronously before awaiting trust store.
      _isStartingHostedDirect = true;
      _hostedDirectWatchdogTimer?.cancel();
      _syncDirectTransientSuppression();
      try {
        final trust = await _validateIncomingDirectTrust(
          req.senderPeerId,
          req.senderFingerprint,
        );
        if (!trust.allowed) {
          return <String, dynamic>{'ok': false, 'error': 'fingerprintMismatch'};
        }
        await _awaitPendingDirectStop();
        if (isClosed) {
          return <String, dynamic>{'ok': false, 'error': 'closed'};
        }
        if (!state.isReceiving) {
          await startReceiver();
        }
        final senderPeer = _peerRegistry.getByPeerId(req.senderPeerId);
        final bool senderCanHost5g =
            req.senderCanHost5g ??
            (senderPeer != null && senderPeer.caps.direct5gHostCapable);
        final hostInfo = await _directBridge.startDirectHost(
          prefer5Ghz: true,
          stableTag: _stableDirectSsidTag,
          allow24GhzFallback: !senderCanHost5g,
        );
        if (hostInfo == null) {
          if (senderCanHost5g) {
            _suppressLocalDirect5gHostTemporarily();
            return <String, dynamic>{
              'ok': false,
              'error': 'direct5gUnsupported',
            };
          }
          return <String, dynamic>{'ok': false, 'error': 'directHostFailed'};
        }
        _activeHostedDirectSession = true;
        final int sessionEpoch = ++_hostedDirectSessionEpoch;
        final hostedAbortCompleter = _resetHostedDirectAbortCompleter();
        _activeHostedDirectOwnerPeerId = req.senderPeerId.trim().toLowerCase();
        _activeHostedDirectOwnerFp =
            (req.senderFingerprint ?? trust.trustedFingerprint)
                ?.trim()
                .toLowerCase();
        _activeDirectSubnetPrefix = _extractIpv4SubnetPrefix(hostInfo.hostIp);
        _setActiveDirectFrequency(hostInfo.frequencyMhz);
        _scheduleHostedDirectWatchdog();
        if (req.useReverseConnect && req.port > 0) {
          final preExistingClients =
              (await _directBridge.getDirectHostClients()).toSet();
          unawaited(
            _waitForHostedClientAndReverseAccept(
              port: req.port,
              peerName: req.senderDeviceName,
              sessionEpoch: sessionEpoch,
              abortSignal: hostedAbortCompleter.future,
              expectedSenderFingerprint:
                  req.senderFingerprint ?? trust.trustedFingerprint,
              reverseToken: req.reverseToken,
              frequencyMhz: hostInfo.frequencyMhz,
              preExistingClients: preExistingClients,
            ),
          );
        }
        return <String, dynamic>{
          'ok': true,
          'ssid': hostInfo.ssid,
          'psk': hostInfo.psk,
          'hostIp': hostInfo.hostIp,
          'port': _activeListenPort,
          'frequencyMhz': hostInfo.frequencyMhz,
          'reverseConnect': req.useReverseConnect,
        };
      } catch (e) {
        await _stopHostedDirectSession();
        return <String, dynamic>{'ok': false, 'error': e.toString()};
      } finally {
        _isStartingHostedDirect = false;
        _syncDirectTransientSuppression();
      }
    }

    return <String, dynamic>{'ok': false, 'error': 'unknownAction'};
  }

  bool _handleIncomingJoinFailed({
    required String peerId,
    String? peerFingerprint,
    String? targetRequestId,
  }) {
    if (!_isDirectTransferActive || _activeDirectPeerResponded) return false;
    final normalizedPeer = peerId.trim().toLowerCase();
    if (_activeDirectPeerId == null ||
        normalizedPeer.isEmpty ||
        normalizedPeer != _activeDirectPeerId) {
      return false;
    }

    if (targetRequestId != null &&
        targetRequestId.isNotEmpty &&
        _activeDirectRequestId != null &&
        targetRequestId != _activeDirectRequestId) {
      return false;
    }

    final normalizedFp = peerFingerprint?.trim().toLowerCase();
    if (_activeDirectExpectedFp != null && _activeDirectExpectedFp!.isNotEmpty) {
      if (normalizedFp == null || normalizedFp != _activeDirectExpectedFp) {
        return false;
      }
    } else if (_activeDirectExpectedFpPrefix != null &&
        _activeDirectExpectedFpPrefix!.isNotEmpty) {
      if (normalizedFp == null ||
          normalizedFp.isEmpty ||
          !normalizedFp.startsWith(_activeDirectExpectedFpPrefix!)) {
        return false;
      }
    }

    _activeDirectJoinFailed = true;
    _sender.failReverseSetup('Peer could not join the direct Wi-Fi link.');
    return true;
  }

  Future<void> _sendDirectJoinFailedSignal({
    required String peerId,
    String? targetRequestId,
    String? lanIp,
    String? sourceBleAddress,
    String? expectedPeerFingerprint,
  }) async {
    if (isClosed) return;
    try {
      final senderPeer = _peerRegistry.getByPeerId(peerId);
      final String? targetLanIp =
          (lanIp != null && lanIp.isNotEmpty) ? lanIp : senderPeer?.lanIp;
      final int targetPort = (senderPeer != null && senderPeer.port > 0)
          ? senderPeer.port
          : AppConstants.transferPort;
      final String? resolvedFp =
          (expectedPeerFingerprint != null &&
                  expectedPeerFingerprint.trim().isNotEmpty)
              ? expectedPeerFingerprint.trim().toLowerCase()
              : senderPeer?.certFingerprint?.trim().toLowerCase();
      final String? resolvedPrefix =
          senderPeer?.fingerprintPrefix?.trim().toLowerCase();
      final identity = _localIdentity ?? await _identityService.loadOrCreate();
      _localIdentity = identity;
      if (isClosed) return;
      final localCaps = _effectiveLocalRadioCapabilities();

      bool sent = false;
      if (targetLanIp != null &&
          targetLanIp.isNotEmpty &&
          ((resolvedFp != null && resolvedFp.isNotEmpty) ||
              (resolvedPrefix != null && resolvedPrefix.isNotEmpty))) {
        try {
          await _directControlSender(
            host: targetLanIp,
            port: targetPort,
            localIdentity: identity,
            localDeviceName: state.deviceName,
            localPort: _activeListenPort,
            action: 'joinFailed',
            reverseToken: targetRequestId,
            expectedPeerFingerprint: resolvedFp,
            onVerifyPeerFingerprint:
                (resolvedFp == null || resolvedFp.isEmpty) &&
                        resolvedPrefix != null &&
                        resolvedPrefix.isNotEmpty
                    ? (actualFp) async =>
                        actualFp.toLowerCase().startsWith(resolvedPrefix)
                    : null,
            connectTimeout: const Duration(seconds: 2),
            responseTimeout: const Duration(seconds: 2),
          );
          sent = true;
        } catch (_) {}
      }

      if (isClosed) return;
      final String? bleAddr =
          (sourceBleAddress != null && sourceBleAddress.isNotEmpty)
              ? sourceBleAddress
              : senderPeer?.bleAddress;
      if (!sent && bleAddr != null && bleAddr.isNotEmpty && localCaps.hasBle) {
        try {
          await _directBridge.exchangeGattLink(
            bleAddress: bleAddr,
            payload: <String, dynamic>{
              'requestId': generateTransferSessionId(),
              if (targetRequestId != null && targetRequestId.isNotEmpty)
                'targetRequestId': targetRequestId,
              'peerId': identity.peerId,
              'peerName': state.deviceName,
              'peerFingerprint': identity.certFingerprint,
              'action': 'joinFailed',
            },
          );
        } catch (_) {}
      }
    } catch (_) {}
  }

  Future<void> _handleIncomingJoinHost(
    DirectGattLinkRequestEvent event, {
    bool cameFromLan = false,
    String? senderLanIp,
    bool alreadyClaimedSlot = false,
  }) async {
    if (state.receiveFolder == null || event.ssid == null || event.psk == null) {
      if (alreadyClaimedSlot) _isHandlingIncomingDirect = false;
      return;
    }
    if (!alreadyClaimedSlot) {
      if (_isBusyForIncomingDirect) {
        return;
      }
      _isHandlingIncomingDirect = true;
    }
    bool keepDirectSession = false;
    bool shouldNotifyJoinFailed = false;
    String? expectedSenderFp;
    _syncDirectTransientSuppression();
    try {
      final trust = await _validateIncomingDirectTrust(
        event.peerId,
        event.peerFingerprint,
      );
      if (!trust.allowed) {
        return;
      }
      expectedSenderFp = event.peerFingerprint ?? trust.trustedFingerprint;

      final PeerPlatform localPlatform =
          _localRadioCaps?.localPlatform ?? DirectNativeBridge.currentPlatform();
      // Defense-in-depth against silent Evil-Twin Wi-Fi hijacking over unsigned
      // BLE GATT on Windows/desktop (which has no OS Wi-Fi confirmation dialog):
      // untrusted BLE joinHost MUST originate from a peer already observed on
      // the local BLE radar with a matching fingerprint prefix, MUST use
      // immediate reverse-connect + reverseToken (so Windows pins the sender's
      // TLS certificate and always restores Wi-Fi in finally, and never writes
      // a persistent WLAN profile), while allowing legitimate Android 16 5GHz
      // LOHS (`AndroidShare_XXXX`), Android <=9 (`DIRECT-xx-`), and hotspot SSIDs.
      if (!cameFromLan &&
          localPlatform != PeerPlatform.android &&
          trust.trustedFingerprint == null) {
        final normFp = event.peerFingerprint?.trim().toLowerCase();
        final knownPeer = _peerRegistry.getByPeerId(event.peerId);
        final prefix = knownPeer?.fingerprintPrefix?.trim().toLowerCase();
        final bool validBleJoin =
            knownPeer != null &&
            prefix != null &&
            prefix.isNotEmpty &&
            event.useReverseConnect &&
            event.reverseToken != null &&
            event.reverseToken!.isNotEmpty &&
            normFp != null &&
            normFp.length == 64 &&
            normFp.startsWith(prefix);
        if (!validBleJoin) {
          if (event.sourceBleAddress != null &&
              event.sourceBleAddress!.isNotEmpty) {
            shouldNotifyJoinFailed = true;
          }
          return;
        }
      }

      await _awaitPendingDirectStop();
      if (isClosed) return;

      if (!event.useReverseConnect && !state.isReceiving) {
        await startReceiver();
      }
      final String joinStatus = 'Connecting directly to ${event.peerName}...';
      _safeEmit(
        state.copyWith(
          isDirectLinkConnecting: true,
          directLinkStatus: joinStatus,
        ),
      );
      _setActiveDirectFrequency(event.frequencyMhz);
      _activeDirectSubnetPrefix = _extractIpv4SubnetPrefix(event.hostIp);
      final joinFreqCompleter = Completer<void>();
      _pendingIncomingJoinFreqCompleter = joinFreqCompleter;
      late final DirectClientConnection? conn;
      try {
        conn = await _directBridge.connectDirectClient(
          ssid: event.ssid!,
          psk: event.psk!,
          frequencyMhz: event.frequencyMhz,
          expectedGatewayIp: event.hostIp,
        );
        if (conn == null) {
          _activeDirectFrequencyMhz = null;
          _activeDirectRouteLabel = null;
          _activeDirectSubnetPrefix = null;
          shouldNotifyJoinFailed = true;
          // If the sender is reachable on LAN, it transparently falls back to
          // Router LAN TLS — do not flash a false error snackbar before arrival.
          final bool peerHasLan =
              cameFromLan ||
              (_peerRegistry.getByPeerId(event.peerId)?.hasLan ?? false);
          if (event.useReverseConnect && !peerHasLan) {
            _safeEmit(
              state.copyWith(
                errorMessage:
                    'Could not join Direct 5GHz link from ${event.peerName}.',
              ),
            );
          }
          return;
        }
        final int? resolvedFreq =
            (conn.frequencyMhz != null && conn.frequencyMhz! > 0)
                ? conn.frequencyMhz
                : event.frequencyMhz;
        _activeDirectSubnetPrefix = _extractIpv4SubnetPrefix(
          conn.gatewayIp.isNotEmpty ? conn.gatewayIp : event.hostIp,
        );
        _setActiveDirectFrequency(resolvedFreq);
      } finally {
        if (!joinFreqCompleter.isCompleted) {
          joinFreqCompleter.complete();
        }
        if (identical(_pendingIncomingJoinFreqCompleter, joinFreqCompleter)) {
          _pendingIncomingJoinFreqCompleter = null;
        }
      }
      final int? resolvedFreq = _activeDirectFrequencyMhz;
      if (!event.useReverseConnect) {
        _activeHostedDirectSession = true;
        _hostedDirectSessionEpoch++;
        _resetHostedDirectAbortCompleter();
        _activeHostedDirectOwnerPeerId = event.peerId.trim().toLowerCase();
        _activeHostedDirectOwnerFp = expectedSenderFp?.trim().toLowerCase();
        _scheduleHostedDirectWatchdog(
          timeout: const Duration(seconds: 35),
        );
        keepDirectSession = true;
        return;
      }

      final senderIp = conn.gatewayIp.isNotEmpty
          ? conn.gatewayIp
          : (event.hostIp ?? '192.168.49.1');
      final identity = _localIdentity ?? await _identityService.loadOrCreate();
      _localIdentity = identity;
      _safeEmit(
        state.copyWith(
          isDirectLinkConnecting: false,
          clearDirectLinkStatus: true,
        ),
      );

      await _receiver.acceptReverseTransfer(
        senderIp: senderIp,
        port: event.port,
        saveDirectory: state.receiveFolder!,
        deviceName: state.deviceName,
        useTls: true,
        expectedSenderFingerprint: expectedSenderFp,
        reverseAuthToken: event.reverseToken,
        directFrequencyMhz: resolvedFreq,
        isPrivateDirectLink: true,
        isBusyProvider: () => state.isTransferring || _isPreparingSend,
        onPeerReportedFrequency: _setActiveDirectFrequency,
        localIdentity: identity,
        onUpdate: _handleReceiverModelUpdate,
        onRequestAuthV2: _authorizeIncomingTransfer,
        onAuthDismissed: _handleAuthDismissed,
        onDone: () => _handleReceiverTransferDone(isServerExit: false),
      );
    } catch (_) {
    } finally {
      _isHandlingIncomingDirect = false;
      if (!keepDirectSession) {
        if (_receiver.currentPhase == TransferPhase.done) {
          await _receiver.waitForPendingFinalAck();
        } else {
          await _receiver.waitForPendingRejection();
        }
        _activeDirectRouteLabel = null;
        _activeDirectFrequencyMhz = null;
        _activeDirectSubnetPrefix = null;
        await _stopDirectSessionSerialized();
      }
      if (shouldNotifyJoinFailed) {
        unawaited(
          _sendDirectJoinFailedSignal(
            peerId: event.peerId,
            targetRequestId: event.requestId,
            lanIp: senderLanIp,
            sourceBleAddress: event.sourceBleAddress,
            expectedPeerFingerprint: expectedSenderFp,
          ),
        );
      }
      _syncDirectTransientSuppression();
      _safeEmit(
        state.copyWith(
          isDirectLinkConnecting: false,
          clearDirectLinkStatus: true,
        ),
      );
    }
  }

  void _scheduleHostedDirectWatchdog({
    Duration timeout = const Duration(seconds: 90),
  }) {
    _hostedDirectWatchdogTimer?.cancel();
    _hostedDirectWatchdogTimer = Timer(timeout, () {
      if (isClosed) return;
      if (!_activeHostedDirectSession) return;
      if (state.isReceivingActive ||
          state.isTransferring ||
          state.authRequest != null) {
        // Transfer or AuthDialog is still live — re-arm instead of dying
        // as a one-shot timer or cutting Wi-Fi under an open AuthDialog.
        _scheduleHostedDirectWatchdog(timeout: const Duration(seconds: 60));
        return;
      }
      unawaited(_stopHostedDirectSession());
    });
  }

  Future<void> _stopDirectSessionSerialized() {
    final prev = _pendingDirectStopFuture;
    final next = (prev ?? Future<void>.value())
        .catchError((_) {})
        .then((_) => _directBridge.stopDirectSession())
        .catchError((_) {});
    _pendingDirectStopFuture = next;
    return next.whenComplete(() {
      if (identical(_pendingDirectStopFuture, next)) {
        _pendingDirectStopFuture = null;
      }
    });
  }

  Future<void> _awaitPendingDirectStop() async {
    final pending = _pendingDirectStopFuture;
    if (pending != null) {
      await pending.catchError((_) {});
    }
  }

  Future<bool> _probeDirectHostClientPort(
    String ip,
    int port, {
    String? expectedFingerprint,
    String? expectedFingerprintPrefix,
  }) async {
    final override = _hostedClientProberOverride;
    if (override != null) {
      return override(
        ip,
        port,
        expectedFingerprint: expectedFingerprint,
        expectedFingerprintPrefix: expectedFingerprintPrefix,
      );
    }
    final normFp = expectedFingerprint?.trim().toLowerCase();
    final normPrefix = expectedFingerprintPrefix?.trim().toLowerCase();
    final bool verifyTlsIdentity =
        (normFp != null && normFp.isNotEmpty) ||
        (normPrefix != null && normPrefix.isNotEmpty);
    Socket? sock;
    try {
      if (verifyTlsIdentity) {
        final secure = await SecureSocket.connect(
          ip,
          port,
          onBadCertificate: (_) => true,
          timeout: const Duration(milliseconds: 650),
        );
        sock = secure;
        final cert = secure.peerCertificate;
        if (cert == null) return false;
        final actualFp = DeviceIdentityService.fingerprintFromCertificate(cert)
            .toLowerCase();
        if (normFp != null && normFp.isNotEmpty) {
          return actualFp == normFp;
        }
        return actualFp.startsWith(normPrefix!);
      }
      sock = await Socket.connect(
        ip,
        port,
        timeout: const Duration(milliseconds: 500),
      );
      return true;
    } catch (_) {
      return false;
    } finally {
      sock?.destroy();
    }
  }

  Future<String?> _waitForHostedClientIp({
    required bool Function() isAborted,
    Set<String> preExistingClients = const <String>{},
    int? probePort,
    String? expectedFingerprint,
    String? expectedFingerprintPrefix,
    Duration timeout = const Duration(seconds: 26),
    Duration? existingClientGrace,
  }) async {
    final grace = existingClientGrace ?? _existingClientProbeGrace;
    final startedAt = DateTime.now();
    final deadline = startedAt.add(timeout);
    while (!isClosed && !isAborted()) {
      final clients = await _directBridge.getDirectHostClients();
      if (clients.isNotEmpty) {
        final newClients = clients
            .where((ip) => !preExistingClients.contains(ip))
            .toList(growable: false);
        if (newClients.length == 1) {
          return newClients.first;
        }
        if (newClients.length > 1) {
          if (probePort != null && probePort > 0) {
            final results = await Future.wait(
              newClients.map(
                (ip) async => (
                  ip: ip,
                  ok: await _probeDirectHostClientPort(
                    ip,
                    probePort,
                    expectedFingerprint: expectedFingerprint,
                    expectedFingerprintPrefix: expectedFingerprintPrefix,
                  ),
                ),
              ),
            );
            for (final r in results) {
              if (r.ok) return r.ip;
            }
          } else {
            return newClients.first;
          }
        } else if (DateTime.now().difference(startedAt) >= grace &&
            probePort != null &&
            probePort > 0) {
          // Only probe pre-existing hotspot clients after giving newly-joining
          // peers a grace window, and require TLS identity verification when
          // expected fingerprint/prefix is known so unrelated Daphq devices
          // never trigger a false Security Alert.
          final results = await Future.wait(
            clients.map(
              (ip) async => (
                ip: ip,
                ok: await _probeDirectHostClientPort(
                  ip,
                  probePort,
                  expectedFingerprint: expectedFingerprint,
                  expectedFingerprintPrefix: expectedFingerprintPrefix,
                ),
              ),
            ),
          );
          for (final r in results) {
            if (r.ok) return r.ip;
          }
        }
      }
      if (DateTime.now().isAfter(deadline)) break;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return null;
  }

  Future<void> _waitForHostedClientAndReverseAccept({
    required int port,
    required String peerName,
    required int sessionEpoch,
    Future<void>? abortSignal,
    String? expectedSenderFingerprint,
    String? reverseToken,
    int? frequencyMhz,
    Set<String> preExistingClients = const <String>{},
  }) async {
    bool isEpochActive() =>
        !isClosed &&
        _activeHostedDirectSession &&
        _hostedDirectSessionEpoch == sessionEpoch;

    Future<void> retireOrStopEpoch() async {
      if (!isEpochActive()) return;
      if (_isDirectTransferActive) {
        // Outgoing Direct P2P already owns the native Wi-Fi bridge — only retire
        // stale hosted epoch metadata without calling stopDirectSession().
        _hostedDirectWatchdogTimer?.cancel();
        _hostedDirectWatchdogTimer = null;
        final pendingAbort = _hostedDirectAbortCompleter;
        _hostedDirectAbortCompleter = null;
        if (pendingAbort != null && !pendingAbort.isCompleted) {
          pendingAbort.complete();
        }
        _hostedDirectSessionEpoch++;
        _activeHostedDirectSession = false;
        _activeHostedDirectOwnerPeerId = null;
        _activeHostedDirectOwnerFp = null;
        _activeDirectSubnetPrefix = null;
        return;
      }
      await _stopHostedDirectSession();
    }

    try {
      final clientIp = await _waitForHostedClientIp(
        isAborted: () => !isEpochActive(),
        preExistingClients: preExistingClients,
        probePort: port,
        expectedFingerprint: expectedSenderFingerprint,
      );
      if (clientIp == null ||
          !isEpochActive() ||
          state.receiveFolder == null ||
          state.isTransferring ||
          _isPreparingSend) {
        await retireOrStopEpoch();
        return;
      }
      final identity = _localIdentity ?? await _identityService.loadOrCreate();
      _localIdentity = identity;
      if (!isEpochActive() || state.isTransferring || _isPreparingSend) {
        await retireOrStopEpoch();
        return;
      }
      await _receiver.acceptReverseTransfer(
        senderIp: clientIp,
        port: port,
        saveDirectory: state.receiveFolder!,
        deviceName: state.deviceName,
        useTls: true,
        expectedSenderFingerprint: expectedSenderFingerprint,
        reverseAuthToken: reverseToken,
        localIdentity: identity,
        directFrequencyMhz: frequencyMhz,
        isPrivateDirectLink: true,
        isAborted: () => !isEpochActive(),
        abortSignal: abortSignal,
        isBusyProvider: () => state.isTransferring || _isPreparingSend,
        onPeerReportedFrequency: (freq) {
          if (!isEpochActive()) return;
          _setActiveDirectFrequency(freq);
        },
        onAuthDismissed: () {
          if (!isEpochActive()) return;
          _handleAuthDismissed();
        },
        onUpdate: (model) {
          if (!isEpochActive()) return;
          _handleReceiverModelUpdate(model);
        },
        onRequestAuthV2: (req) async {
          if (!isEpochActive()) return false;
          return _authorizeIncomingTransfer(req);
        },
        onDone: () {
          if (!isEpochActive()) return;
          _handleReceiverTransferDone(isServerExit: false);
        },
      );
    } catch (_) {
      await retireOrStopEpoch();
    } finally {
      // If acceptReverseTransfer bailed early (e.g. BUSY) without calling onDone,
      // ensure the hosted AP for this exact epoch does not stay stranded (without
      // tearing down a newly started outgoing Direct P2P transfer).
      if (isEpochActive() &&
          !state.isReceivingActive &&
          state.authRequest == null &&
          !_receiver.hasPendingFinalAck) {
        await retireOrStopEpoch();
      }
    }
  }

  void _clearPendingHostReady({Object? failError}) {
    final pending = _pendingHostReadyCompleter;
    if (failError != null && pending != null && !pending.isCompleted) {
      pending.completeError(failError);
    }
    _pendingHostReadyCompleter = null;
    _pendingHostReadyPeerId = null;
    _pendingHostReadyRequestId = null;
    _pendingHostReadyExpectedFp = null;
    _pendingHostReadyExpectedFpPrefix = null;
  }

  void _resetActiveDirectSendState({bool clearActiveFlag = false}) {
    _activeDirectRouteLabel = null;
    _activeDirectFrequencyMhz = null;
    _activeDirectJoinFailed = false;
    _activeDirectPeerResponded = false;
    _activeDirectRequestId = null;
    _activeDirectPeerId = null;
    _activeDirectExpectedFp = null;
    _activeDirectExpectedFpPrefix = null;
    if (clearActiveFlag) {
      _isDirectTransferActive = false;
    }
  }

  void _restoreIdleReceiverNotification({
    bool serverFailed = false,
    bool skipUpdateWhenTransferring = false,
  }) {
    if (state.isReceiving && !serverFailed) {
      if (Platform.isAndroid &&
          (!skipUpdateWhenTransferring || !state.isTransferring)) {
        FlutterForegroundTask.updateService(
          notificationTitle: AppConstants.appName,
          notificationText: "Waiting for incoming files...",
          notificationButtons: [
            const NotificationButton(
              id: 'stopReceivingButton',
              text: 'Stop Receiving',
            ),
          ],
        );
      }
    } else if (!skipUpdateWhenTransferring || !state.isTransferring) {
      _stopForegroundService();
    }
  }

  Future<void> _stopHostedDirectSession() async {
    _hostedDirectWatchdogTimer?.cancel();
    _hostedDirectWatchdogTimer = null;
    final pendingAbort = _hostedDirectAbortCompleter;
    _hostedDirectAbortCompleter = null;
    if (pendingAbort != null && !pendingAbort.isCompleted) {
      pendingAbort.complete();
    }
    if (!_activeHostedDirectSession) {
      if (!_isDirectTransferActive && !_isHandlingIncomingDirect) {
        _activeDirectRouteLabel = null;
        _activeDirectFrequencyMhz = null;
        _activeDirectSubnetPrefix = null;
      }
      return;
    }
    _hostedDirectSessionEpoch++;
    _activeHostedDirectSession = false;
    _activeHostedDirectOwnerPeerId = null;
    _activeHostedDirectOwnerFp = null;
    _activeDirectRouteLabel = null;
    _activeDirectFrequencyMhz = null;
    _activeDirectSubnetPrefix = null;
    unawaited(_receiver.abortPendingFinalAck());
    await _stopDirectSessionSerialized();
    _syncDirectTransientSuppression();
  }

  /// Tears down the active Direct Wi-Fi session while never disrupting an
  /// active incoming receive or an open [AuthDialog] on a hosted AP.
  Future<void> _stopDirectSessionPreservingActiveReceive() async {
    if (_activeHostedDirectSession) {
      if (!state.isReceivingActive && state.authRequest == null) {
        await _stopHostedDirectSession();
      }
    } else {
      await _stopDirectSessionSerialized();
    }
  }

  void _scheduleHostedDirectStopAfterWait({
    required Future<void> Function() waitFn,
  }) {
    if (!_activeHostedDirectSession) {
      unawaited(_stopHostedDirectSession());
      return;
    }
    final int stopEpoch = _hostedDirectSessionEpoch;
    if (_scheduledHostedStopEpoch == stopEpoch) return;
    _scheduledHostedStopEpoch = stopEpoch;
    unawaited(
      waitFn().whenComplete(() {
        if (isClosed ||
            _hostedDirectSessionEpoch != stopEpoch ||
            !_activeHostedDirectSession) {
          return;
        }
        if (state.isReceivingActive ||
            state.isTransferring ||
            state.authRequest != null) {
          // Overlapping activity took over during the linger window: clear the
          // dedup epoch so teardown can be scheduled once it finishes, and re-arm watchdog.
          if (_scheduledHostedStopEpoch == stopEpoch) {
            _scheduledHostedStopEpoch = -1;
          }
          _scheduleHostedDirectWatchdog(timeout: const Duration(seconds: 60));
          return;
        }
        unawaited(_stopHostedDirectSession());
      }),
    );
  }

  Future<void> _handleIncomingStartHostRequest(
    DirectGattLinkRequestEvent event,
  ) async {
    if (state.receiveFolder == null) return;
    if (_isBusyForIncomingDirect) {
      return;
    }
    // Claim host-start lock synchronously before awaiting trust lookup.
    _isStartingHostedDirect = true;
    _hostedDirectWatchdogTimer?.cancel();
    _syncDirectTransientSuppression();
    try {
      final normalizedPeerId = event.peerId.trim().toLowerCase();
      final trusted = normalizedPeerId.isNotEmpty
          ? await _trustedDevicesService.getDevice(normalizedPeerId)
          : null;
      if (trusted != null &&
          event.peerFingerprint != null &&
          event.peerFingerprint!.trim().isNotEmpty &&
          trusted.certFingerprint.trim().toLowerCase() !=
              event.peerFingerprint!.trim().toLowerCase()) {
        return;
      }

      await _awaitPendingDirectStop();
      if (isClosed) return;

      if (!state.isReceiving) {
        await startReceiver();
      }
      final senderPeer = _peerRegistry.getByPeerId(event.peerId);
      final bool senderCanHost5g =
          event.senderCanHost5g ??
          (senderPeer != null && senderPeer.caps.direct5gHostCapable);
      final hostInfo = await _directBridge.startDirectHost(
        prefer5Ghz: true,
        stableTag: _stableDirectSsidTag,
        allow24GhzFallback: !senderCanHost5g,
      );
      if (hostInfo == null) {
        if (senderCanHost5g) {
          _suppressLocalDirect5gHostTemporarily();
        }
        final bleAddr =
            (senderPeer?.bleAddress != null &&
                    senderPeer!.bleAddress!.isNotEmpty)
                ? senderPeer.bleAddress
                : event.sourceBleAddress;
        if (bleAddr != null && bleAddr.isNotEmpty) {
          final identity =
              _localIdentity ?? await _identityService.loadOrCreate();
          _localIdentity = identity;
          unawaited(
            _directBridge.exchangeGattLink(
              bleAddress: bleAddr,
              payload: <String, dynamic>{
                'requestId': event.requestId,
                'peerId': identity.peerId,
                'peerName': state.deviceName,
                'peerFingerprint': identity.certFingerprint,
                'action': 'hostFailed',
                'error': senderCanHost5g
                    ? 'direct5gUnsupported'
                    : 'directHostFailed',
              },
            ),
          );
        }
        return;
      }
      _activeHostedDirectSession = true;
      final int sessionEpoch = ++_hostedDirectSessionEpoch;
      final hostedAbortCompleter = _resetHostedDirectAbortCompleter();
      _activeHostedDirectOwnerPeerId = normalizedPeerId;
      _activeHostedDirectOwnerFp =
          (event.peerFingerprint ?? trusted?.certFingerprint)
              ?.trim()
              .toLowerCase();
      _activeDirectSubnetPrefix = _extractIpv4SubnetPrefix(hostInfo.hostIp);
      _setActiveDirectFrequency(hostInfo.frequencyMhz);

      final peer = _peerRegistry.getByPeerId(event.peerId);
      final bleAddr = (peer?.bleAddress != null && peer!.bleAddress!.isNotEmpty)
          ? peer.bleAddress
          : event.sourceBleAddress;
      if (bleAddr == null || bleAddr.isEmpty) {
        await _stopHostedDirectSession();
        return;
      }

      final identity = _localIdentity ?? await _identityService.loadOrCreate();
      _localIdentity = identity;

      final resp = await _directBridge.exchangeGattLink(
        bleAddress: bleAddr,
        payload: <String, dynamic>{
          'requestId': event.requestId,
          'peerId': identity.peerId,
          'peerName': state.deviceName,
          'peerFingerprint': identity.certFingerprint,
          'action': 'hostReady',
          'ssid': hostInfo.ssid,
          'psk': hostInfo.psk,
          'hostIp': hostInfo.hostIp,
          'port': _activeListenPort,
          'reverseConnect': event.useReverseConnect,
          'frequencyMhz': hostInfo.frequencyMhz,
        },
      );
      if (resp == null || resp['ok'] == false) {
        await _stopHostedDirectSession();
        return;
      }
      _scheduleHostedDirectWatchdog();
      if (event.useReverseConnect && event.port > 0) {
        final preExistingClients =
            (await _directBridge.getDirectHostClients()).toSet();
        unawaited(
          _waitForHostedClientAndReverseAccept(
            port: event.port,
            peerName: event.peerName,
            sessionEpoch: sessionEpoch,
            abortSignal: hostedAbortCompleter.future,
            expectedSenderFingerprint:
                event.peerFingerprint ?? trusted?.certFingerprint,
            reverseToken: event.reverseToken,
            frequencyMhz: hostInfo.frequencyMhz,
            preExistingClients: preExistingClients,
          ),
        );
      }
    } catch (_) {
      await _stopHostedDirectSession();
    } finally {
      _isStartingHostedDirect = false;
      _syncDirectTransientSuppression();
    }
  }

  void _initConnectivityListener() {
    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      results,
    ) async {
      if (isClosed) return;

      final List<ConnectivityResult> resultList = results;

      final bool isDisconnected =
          resultList.isNotEmpty &&
          resultList.every((r) => r == ConnectivityResult.none);

      if (isDisconnected) {
        if (state.isTransferring &&
            !state.isDirectLinkConnecting &&
            !_isDirectTransferActive &&
            state.model.phase != TransferPhase.done) {
          // Verify no usable local IPv4 interface remains before aborting
          // (local-only Hotspots / Direct Wi-Fi often report ConnectivityResult.none).
          final hasLocalNet = await DiscoveryService.hasActiveLocalNetwork();
          if (!hasLocalNet &&
              !isClosed &&
              state.isTransferring &&
              !state.isDirectLinkConnecting &&
              !_isDirectTransferActive &&
              state.model.phase != TransferPhase.done) {
            cancelSending(reason: "No network connection. Transfer cancelled.");
          }
        }
      }

      // If receiver was active (but not mid-transfer or negotiating/hosting direct link),
      // avoid tearing down a healthy 0.0.0.0 server on transient Wi-Fi transitions;
      // only restart when not already bound to anyIPv4.
      if (state.isReceiving &&
          !state.isReceivingActive &&
          !state.isDirectLinkConnecting &&
          !_activeHostedDirectSession &&
          !_isStartingHostedDirect &&
          !_isHandlingIncomingDirect &&
          !state.isTransferring &&
          !_isStartingReceiver) {
        if (_receiver.isListeningOnAnyIpv4) {
          discoveryService.triggerBroadcast();
        } else {
          startReceiver();
        }
      }

      // Refresh local LAN telemetry whenever router/Ethernet connectivity
      // changes while idle so cached lanLink never goes stale across networks.
      if (!state.isDirectLinkConnecting &&
          !_isDirectTransferActive &&
          !_activeHostedDirectSession &&
          !_isStartingHostedDirect &&
          !_isHandlingIncomingDirect &&
          !state.isTransferring &&
          !state.isReceivingActive) {
        unawaited(refreshCapabilities(restartBleIfNeeded: false));
      }
    });
  }

  DiscoveryService get discovery => discoveryService;

  Future<void> _initDiscovery() async {
    String deviceName = 'Unknown Device';
    final deviceInfo = DeviceInfoPlugin();

    try {
      if (Platform.isAndroid) {
        final androidInfo = await deviceInfo.androidInfo;
        deviceName = "${androidInfo.manufacturer} ${androidInfo.model}";
      } else if (Platform.isWindows) {
        final windowsInfo = await deviceInfo.windowsInfo;
        deviceName = windowsInfo.computerName;
      } else if (Platform.isIOS) {
        final iosInfo = await deviceInfo.iosInfo;
        deviceName = iosInfo.name;
      } else if (Platform.isMacOS) {
        final macInfo = await deviceInfo.macOsInfo;
        deviceName = macInfo.computerName;
      } else {
        deviceName = Platform.localHostname;
      }
    } catch (_) {
      deviceName = Platform.localHostname;
    }

    if (isClosed) return;
    try {
      await initializeFabric(deviceName: deviceName);
    } catch (_) {}

    if (isClosed) return;
    await discoveryService.startDiscovery(
      deviceName,
      peerId: _localIdentity?.peerId,
      certFingerprint: _localIdentity?.certFingerprint,
      capabilities: _localPeerCaps,
      listenPort: _activeListenPort,
    );
  }

  Future<void> _startReceiverAutomatically() async {
    // Allow HomePage's post-frame startup permissions to begin before checking
    // storage/notification requirements so we don't collide with permission_handler.
    await Future.delayed(const Duration(milliseconds: 250));
    if (Platform.isAndroid) {
      await StartupPermissionCoordinator.waitUntilFinished();
    }

    if (state.isReceiving) return;

    String? defaultPath;

    // 1. Try to load saved custom path first
    try {
      final docDir = await getApplicationDocumentsDirectory();
      final file = File(p.join(docDir.path, 'daphq_receive_path.txt'));
      if (file.existsSync()) {
        final savedPath = await file.readAsString();
        if (savedPath.isNotEmpty && Directory(savedPath).existsSync()) {
          defaultPath = savedPath;
        }
      }
    } catch (_) {}

    // 2. If no valid saved path, fallback to OS defaults
    if (defaultPath == null) {
      try {
        if (Platform.isAndroid) {
          // Use external storage downloads
          defaultPath = "/storage/emulated/0/Download/Daphq";
        } else {
          final downloadsDir = await getDownloadsDirectory();
          if (downloadsDir != null) {
            defaultPath = p.join(downloadsDir.path, "Daphq");
          }
        }
      } catch (_) {}
    }

    if (defaultPath != null && state.receiveFolder == null) {
      setReceiveFolder(defaultPath, saveToPrefs: false);
      startReceiver();
    }

    if (!isClosed) {
      emit(state.copyWith(isLocatingFolder: false));
    }
  }

  Future<void> addExternalFiles(List<String> paths) async {
    if (paths.isEmpty) return;
    _safeEmit(state.copyWith(isAddingFiles: true));

    try {
      final List<String> cleanedPaths = [];
      for (var path in paths) {
        // Clean path: remove quotes that might be added by Windows shell escaping (e.g. "C:\" -> C:")
        var p = path.trim();
        if (p.startsWith('"')) p = p.substring(1);
        if (p.endsWith('"')) p = p.substring(0, p.length - 1);
        cleanedPaths.add(p);
      }

      // Check if the path exists as either a file or a directory asynchronously
      final List<String> validPaths = [];
      final Map<String, bool> newDirs = {};

      // Process in chunks to keep UI responsive
      const int chunkSize = 50;
      for (int i = 0; i < cleanedPaths.length; i += chunkSize) {
        final chunk = cleanedPaths.skip(i).take(chunkSize);
        await Future.wait(
          chunk.map((p) async {
            final type = await FileSystemEntity.type(p);
            if (type != FileSystemEntityType.notFound) {
              validPaths.add(p);
              newDirs[p] = type == FileSystemEntityType.directory;
            }
          }),
        );
        // Yield to event loop
        await Future.delayed(Duration.zero);
      }

      if (validPaths.isNotEmpty) {
        final updatedDirs = Map<String, bool>.from(state.selectedPathsIsDir)
          ..addAll(newDirs);
        final bool dismissIdleProgress =
            state.showProgressView &&
            !state.isTransferring &&
            !state.isReceivingActive;
        _safeEmit(
          state.copyWith(
            selectedPaths: {...state.selectedPaths, ...validPaths}.toList(),
            selectedPathsIsDir: updatedDirs,
            showProgressView: dismissIdleProgress ? false : state.showProgressView,
            canRetryLastSend: dismissIdleProgress ? false : state.canRetryLastSend,
          ),
        );
      }
    } catch (e) {
      _safeEmit(state.copyWith(errorMessage: "Error adding external files: $e"));
    } finally {
      _safeEmit(state.copyWith(isAddingFiles: false));
    }
  }

  /// Toggles the file-preparing indicator while Android's native share stream
  /// is copying shared media into the temporary cache.
  void setExternalShareAdding(bool adding) {
    if (isClosed || state.isAddingFiles == adding) return;
    _safeEmit(state.copyWith(isAddingFiles: adding));
  }

  void _onReceiveTaskData(dynamic message) {
    if (message == 'stopReceivingButton') {
      stopReceiver();
    } else if (message == 'cancelSendingButton') {
      cancelSending();
    }
  }

  Future<bool> _prepareRequirements() async {
    if (!Platform.isAndroid) return true;
    await StartupPermissionCoordinator.waitUntilFinished();

    bool showedWarning = false;

    // 0. Storage Permission Check
    bool hasStorage = false;
    bool storagePermanentlyDenied = false;

    // Check Android version
    final deviceInfo = DeviceInfoPlugin();
    final androidInfo = await deviceInfo.androidInfo;
    final sdkInt = androidInfo.version.sdkInt;

    if (sdkInt >= 30) {
      // Android 11+ uses Manage External Storage for folders
      if (await Permission.manageExternalStorage.isGranted) {
        hasStorage = true;
      } else {
        final status = await Permission.manageExternalStorage.request();
        hasStorage = status.isGranted;
        storagePermanentlyDenied = status.isPermanentlyDenied;
      }
    } else {
      // Older Androids use standard Storage permission
      if (await Permission.storage.isGranted) {
        hasStorage = true;
      } else {
        final status = await Permission.storage.request();
        hasStorage = status.isGranted;
        storagePermanentlyDenied = status.isPermanentlyDenied;
      }
    }

    if (!hasStorage) {
      if (storagePermanentlyDenied) {
        _safeEmit(state.copyWith(showStorageSettingsDialog: true));
        return false;
      } else {
        _safeEmit(
          state.copyWith(
            errorMessage:
                "Error: Storage permission is strictly required to transfer files.",
          ),
        );
        return false;
      }
    }

    // 1. Notification Permission Check
    PermissionStatus notifStatus = await Permission.notification.status;
    if (notifStatus.isDenied) {
      notifStatus = await Permission.notification.request();
    }

    if (notifStatus.isPermanentlyDenied) {
      if (_notifCompleter != null && !_notifCompleter!.isCompleted) {
        _notifCompleter!.complete(false);
      }
      final completer = Completer<bool>();
      _notifCompleter = completer;
      _safeEmit(state.copyWith(showNotificationWarningDialog: true));
      bool proceed = await completer.future;
      if (identical(_notifCompleter, completer)) {
        _notifCompleter = null;
      }
      if (!proceed) return false;
      showedWarning = true;
      _safeEmit(
        state.copyWith(
          errorMessage:
              "Warning: Transfer may stop if minimized without notifications.",
        ),
      );
    } else if (!notifStatus.isGranted &&
        notifStatus != PermissionStatus.permanentlyDenied) {
      return false;
    }

    // 2. Battery Optimization Check (Fire-and-forget Async to prevent blocking transfer init)
    _triggerBatteryCheck(showedWarning);
    return true;
  }

  Future<void> _triggerBatteryCheck(bool showedWarning) async {
    bool isIgnoring = await Permission.ignoreBatteryOptimizations.isGranted;
    if (!isIgnoring) {
      final delay = showedWarning
          ? const Duration(milliseconds: 4500)
          : const Duration(milliseconds: 500);
      await Future.delayed(delay);

      if (isClosed || (!state.isReceiving && !state.isTransferring)) {
        return;
      }

      emit(state.copyWith(showBatteryOptimizationSnackBar: true));
    }
  }

  Future<void> _startForegroundService(
    String title,
    String text, {
    NotificationButton? button,
  }) async {
    if (Platform.isAndroid) {
      final safeTitle = title.isEmpty ? AppConstants.appName : title;
      final safeText = text.isEmpty ? "Running..." : text;

      await FlutterForegroundTask.startService(
        notificationTitle: safeTitle,
        notificationText: safeText,
        callback: startCallback,
        serviceId: AppConstants.foregroundServiceId,
        serviceTypes: [ForegroundServiceTypes.dataSync],
        notificationIcon: const NotificationIcon(
          metaDataName: 'com.pravera.flutter_foreground_task.notification_icon',
        ),
        notificationButtons: button != null ? [button] : null,
      );
    }
  }

  void _stopForegroundService() {
    if (Platform.isAndroid) {
      FlutterForegroundTask.stopService();
    }
  }

  void setReceiveFolder(String path, {bool saveToPrefs = true}) {
    _safeEmit(state.copyWith(receiveFolder: path));

    // Save to local text file asynchronously
    if (saveToPrefs) {
      getApplicationDocumentsDirectory()
          .then((docDir) async {
            final file = File(p.join(docDir.path, 'daphq_receive_path.txt'));
            await file.writeAsString(path);
          })
          .catchError((_) {});
    }

    // If receiver is already running, restart it with the new folder
    // but only if there is no active transfer happening right now.
    if (state.isReceiving && !state.isReceivingActive) {
      startReceiver();
    }
  }

  void setTargetIp(String ip) {
    _safeEmit(state.copyWith(targetIp: ip));
  }

  /// Surfaces a share-intent copy failure reported by the native layer
  /// (plan T-015) — previously a failed copy was dropped silently and the
  /// transfer proceeded without that file.
  void reportShareCopyError(String fileName) {
    if (isClosed) return;
    emit(state.copyWith(
      errorMessage: 'Could not copy "$fileName" from the share. '
          'Please try sharing it again.',
    ));
  }

  void clearFeedback() {
    _safeEmit(state.copyWith(clearFeedback: true));
  }

  void stopReceiver({String? reason}) {
    _receiverSessionSeq++;
    _receiveCancelGeneration++;
    _receiver.stop(reason: reason);
    _hostedDirectSessionEpoch++;
    unawaited(_stopHostedDirectSession());
    discoveryService.triggerBroadcast(
      isOnline: false,
    ); // Signal other devices to remove us instantly
    _safeEmit(
      state.copyWith(
        isReceiving: false,
        isReceivingActive: false,
        clearFeedback: true,
        model: TransferModel(
          status: reason ?? "Receiver Stopped",
          transferred: 0,
          totalSize: 0,
          progress: 0,
          fileName: "",
        ),
      ),
    );
    _stopForegroundService();
  }

  void _handleAuthDismissed() {
    _pendingAuthV2Request = null;
    if (!isClosed && state.authRequest != null) {
      emit(state.copyWith(clearAuthRequest: true));
    }
    if (_authCompleter != null && !_authCompleter!.isCompleted) {
      _authCompleter!.complete(false);
    }
  }

  void _handleReceiverModelUpdate(TransferModel model) {
    // Capture phase, cancel generation, and Direct route label synchronously
    // before async queue or session teardown clears active Direct state.
    final int capturedCancelGen = _receiveCancelGeneration;
    final TransferPhase phase = model.phase != TransferPhase.idle
        ? model.phase
        : _receiver.currentPhase;
    final bool? receiverIsDirect = _receiver.activeTransferIsPrivateDirect;
    final bool allowDirectBadge =
        receiverIsDirect == true ||
        (receiverIsDirect == null &&
            (_activeHostedDirectSession ||
                _isHandlingIncomingDirect ||
                state.isDirectLinkConnecting));
    final String? capturedDirectLabel =
        allowDirectBadge ? (_activeDirectRouteLabel ?? 'Direct Wi-Fi') : null;
    _receiverUpdateChain = _receiverUpdateChain.then((_) async {
      if (isClosed) return;
      _lastReceiverPhase = phase;
      final bool isBusy =
          phase == TransferPhase.receiving ||
          phase == TransferPhase.finalizing;

      // Drop stale pre-cancel or post-cancel busy frames so cancelReceiving()
      // never bounces back to isReceivingActive: true ("Finishing up...") after
      // the user cancelled.
      if ((capturedCancelGen != _receiveCancelGeneration ||
              _receiver.isActiveTransferCancelled) &&
          isBusy) {
        return;
      }

      if (isBusy) {
        _pendingCancelledReceiveHistoryLog = false;
      }

      final bool wasActive = state.isReceivingActive;
      final bool shouldLogDeferredReceive =
          _pendingCancelledReceiveHistoryLog &&
          (phase == TransferPhase.cancelled || phase == TransferPhase.done);
      final bool finishedActiveReceive =
          (wasActive || shouldLogDeferredReceive) && !isBusy;

      // Write log when transitioning from busy to idle (serialized cleanly),
      // including user-cancelled receives where cancelReceiving() already
      // cleared isReceivingActive synchronously.
      if (finishedActiveReceive) {
        _pendingCancelledReceiveHistoryLog = false;
        final String status = phase == TransferPhase.done
            ? "success"
            : (phase == TransferPhase.cancelled ? "cancelled" : "failed");

        final List<dynamic> filesList =
            _receiver.lastReceivedMetadata?["files"] ?? [];
        final List<dynamic> emptyDirsList =
            _receiver.lastReceivedMetadata?["emptyDirs"] ?? [];
        if (filesList.isNotEmpty || emptyDirsList.isNotEmpty) {
          final Map<String, double> items = {};
          for (final f in filesList) {
            final String pathStr = f["path"] as String;
            final int size = f["size"] as int;
            final String topLevelName = p.posix.split(pathStr).first;
            items[topLevelName] =
                (items[topLevelName] ?? 0.0) + (size / 1024 / 1024);
          }
          for (final dirEntry in emptyDirsList) {
            if (dirEntry is String && dirEntry.isNotEmpty) {
              final String topLevelName = p.posix.split(dirEntry).first;
              if (topLevelName.isNotEmpty) {
                items.putIfAbsent(topLevelName, () => 0.0);
              }
            }
          }

          final List<HistoryEntryInput> entries = [];
          for (final entry in items.entries) {
            entries.add(
              HistoryEntryInput(
                fileName: entry.key,
                fileSizeMB: entry.value,
                direction: 'receive',
                status: status,
                localPath: status == 'success' && state.receiveFolder != null
                    ? p.join(state.receiveFolder!, entry.key)
                    : null,
              ),
            );
          }
          await HistoryService.addEntries(entries);
        } else {
          if (model.fileName.isNotEmpty &&
              (model.totalSize > 0 || phase == TransferPhase.done)) {
            await HistoryService.addEntry(
              fileName: model.fileName,
              fileSizeMB: model.totalSize,
              direction: 'receive',
              status: status,
              localPath: status == 'success' ? state.receiveFolder : null,
            );
          }
        }
      }

      final bool authDeclinedOrEndedHosted =
          !isBusy &&
          _activeHostedDirectSession &&
          receiverIsDirect != false &&
          state.authRequest == null &&
          (phase == TransferPhase.cancelled ||
              phase == TransferPhase.failed ||
              phase == TransferPhase.done ||
              model.status == 'Transfer Rejected');
      if ((finishedActiveReceive && receiverIsDirect != false) ||
          authDeclinedOrEndedHosted) {
        _scheduleHostedDirectStopAfterWait(
          waitFn: phase == TransferPhase.done
              ? _receiver.waitForPendingFinalAck
              : _receiver.waitForPendingRejection,
        );
      }

      if (!isClosed) {
        final bool preserveVisibleOutcome =
            !isBusy &&
            !wasActive &&
            (state.isTransferring ||
                (state.showProgressView &&
                    (phase == TransferPhase.idle ||
                        state.model.phase == TransferPhase.done)));
        if (preserveVisibleOutcome) {
          return;
        }
        final bool? liveReceiverIsDirect =
            _receiver.activeTransferIsPrivateDirect;
        final bool isExplicitNonDirect =
            receiverIsDirect == false ||
            (receiverIsDirect == null && liveReceiverIsDirect == false);
        final String? activeDirectLabel = isExplicitNonDirect
            ? null
            : ((liveReceiverIsDirect == true ||
                    _activeHostedDirectSession ||
                    _isHandlingIncomingDirect ||
                    state.isDirectLinkConnecting)
                ? (_activeDirectRouteLabel ??
                    capturedDirectLabel ??
                    'Direct Wi-Fi')
                : capturedDirectLabel);
        if (activeDirectLabel != null) {
          model.routeLabel = model.routeLabel ?? activeDirectLabel;
        }
        final bool clearDirectSetup =
            !isExplicitNonDirect &&
            state.isDirectLinkConnecting &&
            (isBusy ||
                phase == TransferPhase.done ||
                phase == TransferPhase.cancelled ||
                phase == TransferPhase.failed);
        unawaited(_syncTransferIsolation(receiving: isBusy));
        emit(
          state.copyWith(
            model: model,
            isReceivingActive: isBusy,
            isLastTransferIncoming: isBusy ? true : state.isLastTransferIncoming,
            showProgressView: isBusy ? true : state.showProgressView,
            isDirectLinkConnecting: clearDirectSetup ? false : null,
            clearDirectLinkStatus: clearDirectSetup,
          ),
        );
      }

      if (Platform.isAndroid && state.isReceiving) {
        final now = DateTime.now();
        final shouldThrottle = isBusy &&
            _lastForegroundNotificationUpdate != null &&
            now.difference(_lastForegroundNotificationUpdate!).inMilliseconds <
                1500;
        if (!shouldThrottle) {
          _lastForegroundNotificationUpdate = now;
          String title = isBusy
              ? 'Receiving: ${model.fileName}'
              : AppConstants.appName;
          String text = isBusy
              ? '${model.transferred.toStringAsFixed(2)} MB (${(model.progress * 100).toInt()}%) - ${model.speed.toStringAsFixed(1)} MB/s'
              : model.status;

          FlutterForegroundTask.updateService(
            notificationTitle: title,
            notificationText: text,
            notificationButtons: [
              const NotificationButton(
                id: 'stopReceivingButton',
                text: 'Stop Receiving',
              ),
            ],
          );
        }
      }
    }).catchError((_) {});
  }

  Future<bool> _authorizeIncomingTransfer(TransferAuthRequest req) async {
    bool isMismatch = false;
    bool hasSameNameTrustedPeer = false;

    if (req.senderPeerId != null && req.senderFingerprint != null) {
      final trust = await _trustedDevicesService.checkTrust(
        req.senderPeerId!,
        req.senderFingerprint!,
      );
      if (trust == TrustCheckResult.trusted &&
          req.isTls &&
          req.isIdentityVerified) {
        await _trustedDevicesService.touchLastSeen(
          req.senderPeerId!,
          displayName: req.senderDeviceName,
        );
        await _refreshTrustedDevices();
        return true;
      } else if (trust == TrustCheckResult.fingerprintMismatch) {
        isMismatch = true;
      } else {
        final existingTrusted =
            await _trustedDevicesService.listTrustedDevices();
        final peerPlatform =
            _peerRegistry.getByPeerId(req.senderPeerId!)?.platform.name ??
            'unknown';
        hasSameNameTrustedPeer = TrustedDevicesService.hasSameNameTrustedPeer(
          existingTrusted,
          peerId: req.senderPeerId!,
          displayName: req.senderDeviceName,
          platform: peerPlatform,
        );
      }
    }

    try {
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        unawaited(DesktopWindowHelper.bringToFront());
      } else if (Platform.isAndroid) {
        FlutterForegroundTask.wakeUpScreen();
        FlutterForegroundTask.launchApp();
      }
    } catch (_) {}

    if (isClosed) return false;

    if (_authCompleter != null && !_authCompleter!.isCompleted) {
      _authCompleter!.complete(false);
    }

    _pendingAuthV2Request = req;
    final completer = Completer<bool>();
    _authCompleter = completer;
    _safeEmit(
      state.copyWith(
        authRequest: AuthRequest(
          senderIp: req.senderIp,
          senderName: req.senderDeviceName,
          fileCount: req.fileCount,
          totalSizeMB: req.totalSizeMB,
          senderPeerId: req.senderPeerId,
          senderFingerprint: req.senderFingerprint,
          isTls: req.isTls,
          isTrustedPeer: false,
          isFingerprintMismatch: isMismatch,
          hasSameNameTrustedPeer: hasSameNameTrustedPeer,
        ),
      ),
    );
    return completer.future;
  }

  void _handleReceiverTransferDone({required bool isServerExit}) {
    // Serialize behind _receiverUpdateChain so isReceivingActive never flips to
    // false before a pending TransferPhase.done model update (which awaits
    // HistoryService persistence) has been emitted to the UI.
    _receiverUpdateChain = _receiverUpdateChain.then((_) async {
      if (isClosed) return;
      final bool completedCleanly =
          _lastReceiverPhase == TransferPhase.done ||
          _receiver.currentPhase == TransferPhase.done;
      final bool serverFailed =
          isServerExit && _receiver.currentPhase == TransferPhase.failed;
      _restoreIdleReceiverNotification(
        serverFailed: serverFailed,
        skipUpdateWhenTransferring: true,
      );

      if (state.isReceivingActive || (serverFailed && state.isReceiving)) {
        _safeEmit(
          state.copyWith(
            isReceiving: serverFailed ? false : state.isReceiving,
            isReceivingActive: false,
          ),
        );
      }

      _scheduleHostedDirectStopAfterWait(
        waitFn: completedCleanly
            ? _receiver.waitForPendingFinalAck
            : _receiver.waitForPendingRejection,
      );
    }).catchError((_) {});
  }

  Future<void> startReceiver() async {
    if (state.receiveFolder == null || _isStartingReceiver) return;
    _isStartingReceiver = true;
    final int myRxToken = ++_receiverSessionSeq;

    try {
      if (!await _prepareRequirements() ||
          isClosed ||
          myRxToken != _receiverSessionSeq) {
        return;
      }

      DeviceIdentity? identity = _localIdentity;
      if (identity == null) {
        try {
          identity = await _identityService.loadOrCreate();
          _localIdentity = identity;
        } catch (_) {}
      }
      if (isClosed || myRxToken != _receiverSessionSeq) return;

      _safeEmit(state.copyWith(isReceiving: true));
      discoveryService.triggerBroadcast(); // Signal other devices immediately
      if (!state.isTransferring) {
        await _startForegroundService(
          AppConstants.appName,
          "Waiting for incoming files...",
          button: const NotificationButton(
            id: 'stopReceivingButton',
            text: 'Stop Receiving',
          ),
        );
      }
      if (isClosed || myRxToken != _receiverSessionSeq) return;

      unawaited(
        _receiver
            .startReceiver(
              saveDirectory: state.receiveFolder!,
              deviceName: state.deviceName,
              tlsContext: identity?.createServerContext(),
              localIdentity: identity,
              onListening: (boundPort) {
                if (boundPort <= 0 ||
                    myRxToken != _receiverSessionSeq ||
                    isClosed) {
                  return;
                }
                final bool changed = _activeListenPort != boundPort;
                _activeListenPort = boundPort;
                discoveryService.updateAdvertisementMetadata(
                  listenPort: boundPort,
                );
                if (changed && _bleDiscoveryStarted && identity != null) {
                  unawaited(
                    _startBleIfReady(
                      identity: identity,
                      deviceName: state.deviceName,
                    ),
                  );
                }
              },
              onAuthDismissed: _handleAuthDismissed,
              onUpdate: _handleReceiverModelUpdate,
              onRequestAuthV2: _authorizeIncomingTransfer,
              onDirectControlRequest: _handleDirectControlRequest,
              directFrequencyProvider: () => _activeDirectFrequencyMhz,
              resolveDirectFrequency: () async {
                final pending = _pendingIncomingJoinFreqCompleter;
                if (_activeDirectFrequencyMhz == null &&
                    pending != null &&
                    !pending.isCompleted) {
                  await pending.future.timeout(
                    const Duration(milliseconds: 600),
                    onTimeout: () {},
                  );
                }
                return _activeDirectFrequencyMhz;
              },
              isPrivateDirectLinkForPeer: (peerIp) {
                final subnet = _activeDirectSubnetPrefix;
                return (_activeHostedDirectSession ||
                        _isHandlingIncomingDirect) &&
                    subnet != null &&
                    peerIp.startsWith(subnet);
              },
              onPeerReportedFrequency: _setActiveDirectFrequency,
              isBusyProvider: () => state.isTransferring || _isPreparingSend,
              onDone: () {
                if (myRxToken != _receiverSessionSeq || isClosed) return;
                _handleReceiverTransferDone(isServerExit: true);
              },
            )
            .catchError((_) {
              if (myRxToken != _receiverSessionSeq || isClosed) return;
              _stopForegroundService();
              _safeEmit(
                state.copyWith(isReceiving: false, isReceivingActive: false),
              );
            }),
      );
    } finally {
      _isStartingReceiver = false;
    }
  }

  Future<void> resolveAuth(
    bool accept, {
    bool trustPeer = false,
    bool replaceSameNamePeers = false,
  }) async {
    final ar = state.authRequest;
    final pendingReq = _pendingAuthV2Request ??
        (ar == null
            ? null
            : TransferAuthRequest(
                senderIp: ar.senderIp,
                senderDeviceName: ar.senderName,
                fileCount: ar.fileCount,
                totalSizeMB: ar.totalSizeMB,
                senderPeerId: ar.senderPeerId,
                senderFingerprint: ar.senderFingerprint,
                isTls: ar.isTls,
              ));
    _pendingAuthV2Request = null;

    if (accept &&
        trustPeer &&
        pendingReq?.senderPeerId != null &&
        pendingReq?.senderFingerprint != null) {
      await _trustedDevicesService.trustDevice(
        peerId: pendingReq!.senderPeerId!,
        certFingerprint: pendingReq.senderFingerprint!,
        displayName: pendingReq.senderDeviceName,
        platform: _peerRegistry
                .getByPeerId(pendingReq.senderPeerId!)
                ?.platform
                .name ??
            'unknown',
        replaceSameNameEntries: replaceSameNamePeers,
      );
      await _refreshTrustedDevices();
    }

    if (_authCompleter != null && !_authCompleter!.isCompleted) {
      _authCompleter!.complete(accept);
    }
    if (!isClosed) {
      emit(state.copyWith(clearAuthRequest: true));
    }
  }

  void resolveNotificationWarning(bool proceed) {
    if (_notifCompleter != null && !_notifCompleter!.isCompleted) {
      _notifCompleter!.complete(proceed);
    }
    _safeEmit(state.copyWith(clearFeedback: true));
  }

  Future<void> addSelectedPaths(
    List<String> paths, {
    bool showLoading = true,
  }) async {
    if (paths.isEmpty) return;

    if (showLoading) {
      _safeEmit(state.copyWith(isAddingFiles: true));
    }

    final currentRevision = _sessionRevision;

    try {
      // 1. Process files asynchronously WITHOUT reading the current state
      final Map<String, bool> newDirs = {};

      // Give UI a chance to render the loading spinner if needed
      if (showLoading) {
        await Future.delayed(const Duration(milliseconds: 50));
      }

      // Process in chunks to prevent freezing the event loop
      const int chunkSize = 50;
      for (int i = 0; i < paths.length; i += chunkSize) {
        if (_sessionRevision != currentRevision) return; // Abort if cleared

        final chunk = paths.skip(i).take(chunkSize);
        await Future.wait(
          chunk.map((p) async {
            newDirs[p] = await FileSystemEntity.isDirectory(p);
          }),
        );
        // Yield to event loop
        await Future.delayed(Duration.zero);
      }

      if (_sessionRevision != currentRevision) {
        return; // Final check before emitting
      }

      // 2. Synchronously read the LATEST state and update it
      // This prevents race conditions if addSelectedPaths is called concurrently
      final newPathsSet = {...state.selectedPaths, ...paths};
      final newList = newPathsSet.toList();
      final updatedDirs = Map<String, bool>.from(state.selectedPathsIsDir)
        ..addAll(newDirs);
      final bool dismissIdleProgress =
          state.showProgressView &&
          !state.isTransferring &&
          !state.isReceivingActive;

      _safeEmit(
        state.copyWith(
          selectedPaths: newList,
          selectedPathsIsDir: updatedDirs,
          showProgressView: dismissIdleProgress ? false : state.showProgressView,
          canRetryLastSend: dismissIdleProgress ? false : state.canRetryLastSend,
        ),
      );
    } catch (_) {
    } finally {
      if (showLoading && _sessionRevision == currentRevision) {
        _safeEmit(state.copyWith(isAddingFiles: false));
      }
    }
  }

  void removeSelectedPath(String path) {
    final newList = List<String>.from(state.selectedPaths)..remove(path);
    final newDirs = Map<String, bool>.from(state.selectedPathsIsDir)
      ..remove(path);
    _safeEmit(
      state.copyWith(selectedPaths: newList, selectedPathsIsDir: newDirs),
    );
  }

  int _sessionRevision = 0;

  void clearSelection() {
    _sessionRevision++;
    _lastAttemptedSendPaths = null;
    _lastAttemptedSendPeer = null;
    _lastAttemptedTargetIp = null;
    if (Platform.isAndroid) {
      NativeShareService.cancel();
    }
    _safeEmit(state.copyWith(clearSelection: true, canRetryLastSend: false));
  }

  Future<void> pickItems(FileType type) async {
    _safeEmit(state.copyWith(isAddingFiles: true));
    try {
      String? initialDirectory;

      // Smart folder opening for Desktop
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        final home =
            Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
        if (home != null) {
          if (type == FileType.image) {
            initialDirectory = p.join(
              home,
              Platform.isWindows ? 'Pictures' : 'Pictures',
            );
          } else if (type == FileType.video) {
            initialDirectory = p.join(
              home,
              Platform.isWindows ? 'Videos' : 'Movies',
            );
          }
        }
      }

      final files = await FilePicker.pickFiles(
        type: (Platform.isWindows || Platform.isMacOS || Platform.isLinux)
            ? FileType.any
            : type,
        initialDirectory: initialDirectory,
      );

      if (files.isNotEmpty) {
        await addSelectedPaths(
          files.map((file) => file.path).whereType<String>().toList(),
        );
      }
    } catch (e) {
      _safeEmit(state.copyWith(errorMessage: "Error picking files: $e"));
    } finally {
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        await DesktopWindowHelper.focus();
      }
      _safeEmit(state.copyWith(isAddingFiles: false));
    }
  }

  Future<void> pickFolder() async {
    _safeEmit(state.copyWith(isAddingFiles: true));
    try {
      final uri = await FilePicker.pickDirectory();
      if (uri != null) {
        final path = resolvePickedDirectoryPath(uri);
        if (path == null || !Directory(path).existsSync()) {
          _safeEmit(
            state.copyWith(
              errorMessage:
                  "This folder can't be accessed directly. Please choose a local folder on device storage.",
            ),
          );
        } else {
          await addSelectedPaths([path]);
        }
      }
    } catch (e) {
      _safeEmit(state.copyWith(errorMessage: "Error picking folder: $e"));
    } finally {
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        await DesktopWindowHelper.focus();
      }
      _safeEmit(state.copyWith(isAddingFiles: false));
    }
  }

  Future<void> sendData({List<String>? paths}) async {
    final itemsToSend = paths ?? state.selectedPaths;
    final trimmedTarget = state.targetIp.trim();
    if (itemsToSend.isEmpty ||
        state.isTransferring ||
        state.isReceivingActive ||
        _isPreparingSend ||
        trimmedTarget.isEmpty) {
      return;
    }

    final matchedPeer = _findUnifiedPeerForTarget(trimmedTarget);
    if (matchedPeer != null) {
      await _executeSend(
        itemsToSend: itemsToSend,
        targetIp: trimmedTarget,
        peer: matchedPeer,
      );
      return;
    }

    String targetDeviceName = "the other device";
    try {
      targetDeviceName = state.discoveredDevices
          .firstWhere((d) => d.ip == trimmedTarget)
          .name;
    } catch (_) {}

    final syntheticPeer = UnifiedPeer(
      peerId: 'legacy:$trimmedTarget',
      name: targetDeviceName,
      platform: PeerPlatform.unknown,
      lanIp: trimmedTarget,
      lastSeenLan: DateTime.now(),
    );
    await _executeSend(
      itemsToSend: itemsToSend,
      targetIp: trimmedTarget,
      peer: syntheticPeer,
    );
  }

  Future<void> sendToPeer(UnifiedPeer peer, {List<String>? paths}) async {
    final itemsToSend = paths ?? state.selectedPaths;
    if (itemsToSend.isEmpty ||
        state.isTransferring ||
        state.isReceivingActive ||
        _isPreparingSend) {
      return;
    }
    final displayTarget =
        peer.lanIp ?? 'ble:${peer.bleAddress ?? peer.peerId}';
    _safeEmit(state.copyWith(targetIp: displayTarget));
    await _executeSend(
      itemsToSend: itemsToSend,
      targetIp: displayTarget,
      peer: peer,
    );
  }

  /// Retries the most recently failed/cancelled outgoing transfer in 1 tap.
  Future<void> retryLastSend() async {
    final retryPaths = _lastAttemptedSendPaths;
    final retryPeer = _lastAttemptedSendPeer;
    final retryIp = _lastAttemptedTargetIp;
    if (retryPaths == null ||
        retryPaths.isEmpty ||
        retryPeer == null ||
        state.isTransferring ||
        state.isReceivingActive ||
        _isPreparingSend) {
      return;
    }
    final freshPeer = _peerRegistry.getByPeerId(retryPeer.peerId) ?? retryPeer;
    await _executeSend(
      itemsToSend: List<String>.from(retryPaths),
      targetIp: freshPeer.lanIp ?? retryIp ?? state.targetIp,
      peer: freshPeer,
    );
  }

  UnifiedPeer? _findUnifiedPeerForTarget(String target) {
    for (final peer in state.unifiedPeers) {
      if (peer.lanIp == target ||
          peer.bleAddress == target ||
          'ble:${peer.bleAddress ?? peer.peerId}' == target) {
        return peer;
      }
    }
    return null;
  }

  Future<bool> _probeLanHealthy(String ip, int port) async {
    try {
      final sock = await Socket.connect(
        ip,
        port,
        timeout: const Duration(milliseconds: 900),
      );
      await sock.close();
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> _executeSend({
    required List<String> itemsToSend,
    required String targetIp,
    required UnifiedPeer peer,
  }) async {
    if (_isPreparingSend || state.isTransferring || state.isReceivingActive) {
      return;
    }
    final int mySendToken = ++_sendSessionToken;
    _isPreparingSend = true;
    try {
      if (!await _prepareRequirements() ||
          isClosed ||
          mySendToken != _sendSessionToken ||
          state.isReceivingActive) {
        return;
      }
    } finally {
      _isPreparingSend = false;
    }

    TransferPhase lastSenderPhase = TransferPhase.analyzing;
    TransferModel lastSenderModel = TransferModel(
      status: 'Preparing transfer...',
      phase: TransferPhase.analyzing,
    );
    _lastAttemptedSendPaths = List<String>.from(itemsToSend);
    _lastAttemptedSendPeer = peer;
    _lastAttemptedTargetIp = targetIp;

    void onTokenizedSenderUpdate(TransferModel model) {
      if (mySendToken != _sendSessionToken || isClosed) return;
      lastSenderPhase = model.phase;
      lastSenderModel = model;
      _handleSenderModelUpdate(model);
    }

    _safeEmit(
      state.copyWith(
        isTransferring: true,
        isLastTransferIncoming: false,
        showProgressView: true,
        canRetryLastSend: false,
        clearFeedback: true,
        model: lastSenderModel,
      ),
    );

    await _startForegroundService(
      AppConstants.appName,
      "Sending files...",
      button: const NotificationButton(
        id: 'cancelSendingButton',
        text: 'Cancel Sending',
      ),
    );
    if (mySendToken != _sendSessionToken || isClosed) return;

    // Clear selection immediately so it doesn't pop back on error
    _safeEmit(state.copyWith(clearSelection: true));

    bool directSessionStarted = false;
    try {
      await _syncTransferIsolation(sending: true);
      final identity = _localIdentity ?? await _identityService.loadOrCreate();
      _localIdentity = identity;
      final localCaps = _effectiveLocalRadioCapabilities();

      peer = _peerRegistry.getByPeerId(peer.peerId) ?? peer;
      if (_isPeerLackingDirect5gHost(peer.peerId) &&
          peer.caps.direct5gHostCapable) {
        peer = peer.copyWith(
          caps: peer.caps.copyWith(direct5gHostCapable: false),
        );
      }

      bool lanProbeHealthy = true;
      if (peer.hasLan && peer.hasBle && localCaps.hasBle) {
        lanProbeHealthy = await _probeLanHealthy(peer.lanIp!, peer.port);
      }

      if (mySendToken != _sendSessionToken || isClosed) return;

      final LinkPlan plan = _linkEvaluator.planTransfer(
        peer: peer,
        localCaps: localCaps,
        localPeerId: identity.peerId,
        lanProbeHealthy: lanProbeHealthy,
      );

      if (plan.strategy == LinkExecutionStrategy.unreachable) {
        throw plan.reason;
      }

      TransferModel decorateRoute(TransferModel model, String routeLabel) {
        model.routeLabel = model.routeLabel ?? routeLabel;
        return model;
      }

      Future<void> sendViaLan(String routeLabel) {
        final effectiveIp = peer.lanIp ?? targetIp;
        return _sender.sendData(
          paths: itemsToSend,
          targetIp: effectiveIp,
          targetDeviceName: peer.name,
          senderDeviceName: state.deviceName,
          port: peer.port,
          useTls: plan.useTls,
          expectedPeerFingerprint: peer.certFingerprint,
          localIdentity: identity,
          parallelStreams: plan.parallelStreams,
          adaptiveStreamScaling: true,
          onVerifyPeerFingerprint: peer.fingerprintPrefix != null
              ? (actualFp) async => actualFp.toLowerCase().startsWith(
                    peer.fingerprintPrefix!.toLowerCase(),
                  )
              : null,
          onUpdate: (model) =>
              onTokenizedSenderUpdate(decorateRoute(model, routeLabel)),
        );
      }

      if (plan.strategy == LinkExecutionStrategy.lanTriggeredDirectP2p ||
          plan.strategy == LinkExecutionStrategy.bleTriggeredDirectP2p) {
        if (_activeHostedDirectSession &&
            !state.isReceivingActive &&
            state.authRequest == null) {
          await _stopHostedDirectSession();
        }
        await _awaitPendingDirectStop();
        if (mySendToken != _sendSessionToken || isClosed) return;
        directSessionStarted = true;
        _isDirectTransferActive = true;
        _activeDirectJoinFailed = false;
        _activeDirectPeerResponded = false;
        _activeDirectRequestId = null;
        _activeDirectPeerId = peer.peerId.trim().toLowerCase();
        _activeDirectExpectedFp = peer.certFingerprint?.trim().toLowerCase();
        _activeDirectExpectedFpPrefix =
            peer.fingerprintPrefix?.trim().toLowerCase();
        _syncDirectTransientSuppression();
        final String? initialLanIp = peer.lanIp;
        bool peerResponded = false;
        bool switchedWifi = false;
        bool remoteDirectSignaled = false;

        try {
          await _executeDirectP2pTransfer(
            sendToken: mySendToken,
            peer: peer,
            itemsToSend: itemsToSend,
            plan: plan,
            localCaps: localCaps,
            identity: identity,
            onWifiSwitched: () => switchedWifi = true,
            onRemoteDirectSignaled: () => remoteDirectSignaled = true,
            onUpdate: (model) {
              if (mySendToken != _sendSessionToken || isClosed) return;
              if (model.phase == TransferPhase.sending ||
                  model.phase == TransferPhase.finalizing ||
                  model.phase == TransferPhase.done ||
                  (model.phase == TransferPhase.waitingAuth &&
                      model.status.contains(' to accept'))) {
                peerResponded = true;
                _activeDirectPeerResponded = true;
              }
              if ((model.phase == TransferPhase.failed ||
                      model.phase == TransferPhase.cancelled) &&
                  !peerResponded &&
                  (peer.hasLan || initialLanIp != null) &&
                  !model.status.startsWith('Security Alert:')) {
                return;
              }
              onTokenizedSenderUpdate(
                decorateRoute(model, _activeDirectRouteLabel ?? 'Direct Wi-Fi'),
              );
            },
          );
        } catch (directError) {
          final errText = directError.toString();
          final bool securityBlocked = directError is HandshakeException ||
              directError is TlsException ||
              errText.contains('Security Alert') ||
              errText.toLowerCase().contains('mismatch') ||
              errText.toLowerCase().contains('rejected');
          final bool userCancelled = mySendToken != _sendSessionToken;
          final bool rejectedOrCancelledAfterResponse =
              peerResponded &&
              ((directError is TransferSendException &&
                      directError.phase == TransferPhase.cancelled) ||
                  lastSenderPhase == TransferPhase.cancelled);
          final bool cancelled =
              userCancelled || rejectedOrCancelledAfterResponse;
          final bool hasLanFallback = peer.hasLan || initialLanIp != null;

          if (peerResponded || cancelled || securityBlocked || !hasLanFallback) {
            rethrow;
          }

          // Pre-bytes Direct setup failed: teardown direct state, wait briefly
          // for Router Wi-Fi recovery if needed, and transparently fall back to LAN TLS.
          final bool peerReportedJoinFailed = _activeDirectJoinFailed;
          _resetActiveDirectSendState();
          await _stopDirectSessionPreservingActiveReceive();
          directSessionStarted = false;
          _isDirectTransferActive = false;
          _syncDirectTransientSuppression();
          if (mySendToken != _sendSessionToken || isClosed) return;

          _safeEmit(
            state.copyWith(
              isDirectLinkConnecting: true,
              directLinkStatus: 'Switching to Wi-Fi network...',
              model: TransferModel(
                status: 'Switching to Wi-Fi network...',
                fileName: state.model.fileName,
                phase: TransferPhase.waitingAuth,
              ),
            ),
          );

          final latestBeforeProbe = _peerRegistry.getByPeerId(peer.peerId);
          if (latestBeforeProbe != null && latestBeforeProbe.hasLan) {
            peer = latestBeforeProbe;
          }
          if (switchedWifi) {
            for (var attempt = 0; attempt < 6; attempt++) {
              if (mySendToken != _sendSessionToken || isClosed) return;
              final latestPeer = _peerRegistry.getByPeerId(peer.peerId);
              if (latestPeer != null && latestPeer.hasLan) {
                peer = latestPeer;
              }
              final probeIp = peer.lanIp ?? initialLanIp;
              if (probeIp != null &&
                  await _probeLanHealthy(probeIp, peer.port)) {
                break;
              }
              if (mySendToken != _sendSessionToken || isClosed) return;
              await Future<void>.delayed(const Duration(milliseconds: 400));
            }
          }
          if (mySendToken != _sendSessionToken || isClosed) return;

          if (remoteDirectSignaled && !peerReportedJoinFailed) {
            await _sendDirectTeardownSignal(
              peer: peer,
              identity: identity,
              localCaps: localCaps,
              fallbackLanIp: initialLanIp,
            );
          }
          if (mySendToken != _sendSessionToken || isClosed) return;

          _safeEmit(
            state.copyWith(
              isDirectLinkConnecting: false,
              clearDirectLinkStatus: true,
            ),
          );

          final fallbackIp = peer.lanIp ?? initialLanIp;
          final fallbackLabel =
              SmartLinkEvaluator.isDirectHotspotOrP2pSubnetIp(fallbackIp)
              ? 'Direct Hotspot'
              : 'Wi-Fi Network';
          if (peer.lanIp == null && initialLanIp != null) {
            peer = peer.copyWith(lanIp: () => initialLanIp);
          }
          await sendViaLan(fallbackLabel);
        }
      } else {
        final routeLabel =
            SmartLinkEvaluator.isDirectHotspotOrP2pSubnetIp(peer.lanIp)
            ? 'Direct Hotspot'
            : (plan.reason == 'High-Speed LAN'
                  ? 'High-Speed LAN'
                  : 'Wi-Fi Network');
        await sendViaLan(routeLabel);
      }

      // Log success individually for each item atomically
      if (itemsToSend.isNotEmpty) {
        try {
          final List<HistoryEntryInput> entries = [];
          for (final path in itemsToSend) {
            final double sizeMB = await _getPathSizeMB(path);
            entries.add(
              HistoryEntryInput(
                fileName: p.basename(path),
                fileSizeMB: sizeMB,
                direction: 'send',
                status: 'success',
              ),
            );
          }
          await HistoryService.addEntries(entries);
        } catch (_) {}
      }

      // Keep TrustedDevicesService lastSeen & displayName current on verified
      // outgoing transfers too, not only incoming auto-accepts.
      if (peer.isTrusted ||
          (_peerRegistry.getByPeerId(peer.peerId)?.isTrusted ?? false)) {
        try {
          await _trustedDevicesService.touchLastSeen(
            peer.peerId,
            displayName: peer.name,
          );
          await _refreshTrustedDevices();
        } catch (_) {}
      }

      if (mySendToken == _sendSessionToken && !isClosed) {
        _lastAttemptedSendPaths = null;
        _lastAttemptedSendPeer = null;
        _lastAttemptedTargetIp = null;
        _safeEmit(
          state.copyWith(
            isTransferring: false,
            isDirectLinkConnecting: false,
            clearDirectLinkStatus: true,
            canRetryLastSend: false,
            clearFeedback: true,
          ),
        );
      }

      if (mySendToken == _sendSessionToken) {
        _restoreIdleReceiverNotification();
      }
    } catch (e) {
      final TransferPhase terminalPhase = e is TransferSendException
          ? e.phase
          : (lastSenderPhase == TransferPhase.cancelled
                ? TransferPhase.cancelled
                : TransferPhase.failed);
      final String status =
          terminalPhase == TransferPhase.cancelled ? "cancelled" : "failed";

      // Log failure/cancellation even if cancelSending bumped _sendSessionToken,
      // while shielding UI state & foreground service updates via token check below.
      if (itemsToSend.isNotEmpty) {
        try {
          final List<HistoryEntryInput> entries = [];
          for (final path in itemsToSend) {
            final double sizeMB = await _getPathSizeMB(path);
            entries.add(
              HistoryEntryInput(
                fileName: p.basename(path),
                fileSizeMB: sizeMB,
                direction: 'send',
                status: status,
              ),
            );
          }
          await HistoryService.addEntries(entries);
        } catch (_) {}
      }

      if (mySendToken != _sendSessionToken) {
        return;
      }

      String errorMsg = e.toString();
      if (errorMsg.endsWith('.')) {
        errorMsg = errorMsg.substring(0, errorMsg.length - 1);
      }

      if (mySendToken == _sendSessionToken && !isClosed) {
        final TransferModel nextModel = lastSenderPhase == terminalPhase
            ? lastSenderModel
            : TransferModel(
                status: errorMsg,
                transferred: lastSenderModel.transferred,
                totalSize: lastSenderModel.totalSize,
                progress: lastSenderModel.progress,
                fileName: lastSenderModel.fileName,
                phase: terminalPhase,
              );
        final bool retryable =
            _lastAttemptedSendPaths != null &&
            _lastAttemptedSendPaths!.isNotEmpty &&
            _lastAttemptedSendPeer != null;
        _safeEmit(
          state.copyWith(
            isTransferring: false,
            isDirectLinkConnecting: false,
            clearDirectLinkStatus: true,
            canRetryLastSend: retryable,
            errorMessage: terminalPhase == TransferPhase.failed &&
                    !state.showProgressView
                ? errorMsg
                : null,
            model: nextModel,
          ),
        );
      }
    } finally {
      if (mySendToken == _sendSessionToken) {
        _resetActiveDirectSendState(clearActiveFlag: true);
        await _syncTransferIsolation(sending: false);
        if (directSessionStarted) {
          await _stopDirectSessionPreservingActiveReceive();
        }
        _syncDirectTransientSuppression();
        _safeEmit(
          state.copyWith(
            isDirectLinkConnecting: false,
            clearDirectLinkStatus: true,
          ),
        );
        _restoreIdleReceiverNotification();
      }
    }
  }

  void _handleSenderModelUpdate(TransferModel model) {
    final bool clearDirectSetup =
        state.isDirectLinkConnecting &&
        (model.phase == TransferPhase.sending ||
            model.phase == TransferPhase.finalizing ||
            model.phase == TransferPhase.done ||
            model.phase == TransferPhase.cancelled ||
            model.phase == TransferPhase.failed ||
            (model.phase == TransferPhase.waitingAuth &&
                model.status.contains(' to accept')));
    if (!isClosed) {
      emit(
        state.copyWith(
          model: model,
          isDirectLinkConnecting: clearDirectSetup ? false : null,
          clearDirectLinkStatus: clearDirectSetup,
        ),
      );
    }
    if (Platform.isAndroid && state.isTransferring) {
      final now = DateTime.now();
      final bool isSendingBusy = model.phase == TransferPhase.sending;
      final bool shouldThrottle = isSendingBusy &&
          _lastForegroundNotificationUpdate != null &&
          now.difference(_lastForegroundNotificationUpdate!).inMilliseconds <
              1500;
      if (!shouldThrottle) {
        _lastForegroundNotificationUpdate = now;
        FlutterForegroundTask.updateService(
          notificationTitle: 'Sending: ${model.fileName}',
          notificationText:
              '${model.transferred.toStringAsFixed(2)} MB (${(model.progress * 100).toInt()}%) - ${model.speed.toStringAsFixed(1)} MB/s',
          notificationButtons: [
            const NotificationButton(
              id: 'cancelSendingButton',
              text: 'Cancel Sending',
            ),
          ],
        );
      }
    }
  }

  Future<void> _sendDirectTeardownSignal({
    required UnifiedPeer peer,
    required DeviceIdentity identity,
    required LocalRadioCapabilities localCaps,
    String? fallbackLanIp,
  }) async {
    final reqId = generateTransferSessionId();
    bool sent = false;
    final String? lanIp = peer.lanIp ?? fallbackLanIp;
    if (lanIp != null && lanIp.isNotEmpty) {
      try {
        await _directControlSender(
          host: lanIp,
          port: peer.port,
          localIdentity: identity,
          localDeviceName: state.deviceName,
          localPort: _activeListenPort,
          action: 'teardown',
          expectedPeerFingerprint: peer.certFingerprint,
          onVerifyPeerFingerprint: peer.fingerprintPrefix != null
              ? (actualFp) async => actualFp.toLowerCase().startsWith(
                    peer.fingerprintPrefix!.toLowerCase(),
                  )
              : null,
          connectTimeout: const Duration(seconds: 2),
          responseTimeout: const Duration(seconds: 2),
        );
        sent = true;
      } catch (_) {}
    }
    final bleAddr = peer.bleAddress;
    if (!sent && bleAddr != null && bleAddr.isNotEmpty && localCaps.hasBle) {
      try {
        await _directBridge.exchangeGattLink(
          bleAddress: bleAddr,
          payload: <String, dynamic>{
            'requestId': reqId,
            'peerId': identity.peerId,
            'peerName': state.deviceName,
            'peerFingerprint': identity.certFingerprint,
            'action': 'teardown',
          },
        );
      } catch (_) {}
    }
  }

  Future<void> _executeDirectP2pTransfer({
    required int sendToken,
    required UnifiedPeer peer,
    required List<String> itemsToSend,
    required LinkPlan plan,
    required LocalRadioCapabilities localCaps,
    required DeviceIdentity identity,
    required void Function() onWifiSwitched,
    void Function()? onRemoteDirectSignaled,
    required void Function(TransferModel) onUpdate,
  }) async {
    bool isSendStale() => isClosed || sendToken != _sendSessionToken;
    void checkSendActive() {
      if (isSendStale()) {
        throw const TransferSendException(
          'Transfer Cancelled',
          TransferPhase.cancelled,
        );
      }
    }

    _activeDirectFrequencyMhz = null;
    _activeDirectRouteLabel = null;
    bool currentLocalCanHost5g = localCaps.canHostDirect5g;
    final bool preferLanControl =
        plan.strategy == LinkExecutionStrategy.lanTriggeredDirectP2p &&
        peer.hasLan;
    final String? bleAddr = peer.bleAddress;
    final bool canBleControl =
        bleAddr != null && bleAddr.isNotEmpty && localCaps.hasBle;

    if (!preferLanControl && !canBleControl) {
      throw 'No LAN or BLE control channel available for Direct 5GHz.';
    }

    final reqId = generateTransferSessionId();
    _activeDirectRequestId = reqId;
    String? verifiedFingerprint = peer.certFingerprint;

    bool matchesPinnedOrPrefix(String fp) {
      final norm = fp.trim().toLowerCase();
      if (norm.length != 64) return true;
      final pinned = peer.certFingerprint?.trim().toLowerCase();
      if (pinned != null && pinned.isNotEmpty) return norm == pinned;
      final prefix = peer.fingerprintPrefix?.trim().toLowerCase();
      if (prefix != null && prefix.isNotEmpty) return norm.startsWith(prefix);
      return true;
    }

    Future<bool> verifyPeerCert(
      String actualFp, {
      Completer<void>? pendingJoin,
    }) async {
      if (verifiedFingerprint == null &&
          pendingJoin != null &&
          !pendingJoin.isCompleted) {
        await pendingJoin.future.timeout(
          const Duration(seconds: 25),
          onTimeout: () {},
        );
      }
      if (verifiedFingerprint != null) {
        return actualFp.toLowerCase() == verifiedFingerprint!.toLowerCase();
      }
      if (peer.fingerprintPrefix != null) {
        return actualFp.toLowerCase().startsWith(
          peer.fingerprintPrefix!.toLowerCase(),
        );
      }
      return false;
    }

    bool useReverseConnect = plan.useReverseConnect;
    bool localCanHostGroup() =>
        currentLocalCanHost5g ||
        (localCaps.localPlatform == PeerPlatform.android &&
            localCaps.canUseDirectWifi);
    final bool peerCanHostGroup =
        peer.caps.direct5gHostCapable ||
        (peer.platform == PeerPlatform.android && peer.caps.directClientCapable);

    Future<bool> runLocalHostDirectTransfer({
      required bool allowFallbackToPeer,
      bool? allow24GhzFallback,
    }) async {
      checkSendActive();
      _safeEmit(
        state.copyWith(
          isDirectLinkConnecting: true,
          directLinkStatus:
              'Setting up fast direct connection with ${peer.name}...',
        ),
      );
      final hostInfo = await _directBridge.startDirectHost(
        prefer5Ghz: true,
        stableTag: _stableDirectSsidTag,
        allow24GhzFallback: allow24GhzFallback ?? !allowFallbackToPeer,
      );
      checkSendActive();
      if (hostInfo == null && allowFallbackToPeer) {
        currentLocalCanHost5g = false;
        _suppressLocalDirect5gHostTemporarily();
        useReverseConnect = SmartLinkEvaluator.resolveUseReverseConnect(
          localHostsGo: false,
          localPlatform: localCaps.localPlatform,
          peerPlatform: peer.platform,
        );
        return false;
      } else if (hostInfo == null) {
        throw 'Could not start a direct Wi-Fi connection on this device.';
      }
      _setActiveDirectFrequency(hostInfo.frequencyMhz);

      final String waitingPeerStatus = 'Connecting directly to ${peer.name}...';
      _safeEmit(
        state.copyWith(
          directLinkStatus: waitingPeerStatus,
        ),
      );

      final String? reverseToken =
          useReverseConnect ? generateTransferSessionId() : null;
      final Completer<void> joinHostDone = Completer<void>();

      Future<bool> dispatchJoinHost(
        int connectPort, {
        int? reverseTransferSeq,
      }) async {
        try {
          if (isSendStale()) return false;
          bool signaled = false;
          String? observedFp;

          if (preferLanControl) {
            try {
              final lanResp = await _sendLanDirectControlWithRetry(
                peer: peer,
                isStale: isSendStale,
                send: (targetHost, controlPort) => _directControlSender(
                  host: targetHost,
                  port: controlPort,
                  localIdentity: identity,
                  localDeviceName: state.deviceName,
                  localPort: connectPort,
                  action: 'joinHost',
                  expectedPeerFingerprint: verifiedFingerprint,
                  onVerifyPeerFingerprint: verifiedFingerprint == null
                      ? (actualFp) async {
                          if (!matchesPinnedOrPrefix(actualFp)) return false;
                          observedFp = actualFp.toLowerCase();
                          return true;
                        }
                      : null,
                  ssid: hostInfo.ssid,
                  psk: hostInfo.psk,
                  hostIp: hostInfo.hostIp,
                  reverseConnect: useReverseConnect,
                  frequencyMhz: hostInfo.frequencyMhz,
                  reverseToken: reverseToken,
                  connectTimeout: const Duration(seconds: 4),
                  responseTimeout: const Duration(seconds: 5),
                ),
              );
              if (isSendStale()) return false;
              signaled = lanResp['ok'] == true;
              final echoedReqId = lanResp['requestId'] as String?;
              if (signaled &&
                  echoedReqId != null &&
                  echoedReqId.isNotEmpty) {
                _activeDirectRequestId = echoedReqId;
              }
            } catch (e) {
              if (e is HandshakeException || e is TlsException) rethrow;
              signaled = false;
            }
          }

          if (isSendStale()) return false;
          if (!signaled && canBleControl) {
            final gattResp = await _directBridge.exchangeGattLink(
              bleAddress: bleAddr,
              payload: <String, dynamic>{
                'requestId': reqId,
                'peerId': identity.peerId,
                'peerName': state.deviceName,
                'peerFingerprint': identity.certFingerprint,
                'action': 'joinHost',
                'ssid': hostInfo.ssid,
                'psk': hostInfo.psk,
                'hostIp': hostInfo.hostIp,
                'port': connectPort,
                'reverseConnect': useReverseConnect,
                'reverseToken': ?reverseToken,
                'frequencyMhz': hostInfo.frequencyMhz,
              },
            );
            if (gattResp != null && gattResp['ok'] != false) {
              signaled = true;
              observedFp = (gattResp['fp'] as String?) ?? observedFp;
            }
          }

          if (isSendStale()) return false;
          if (!signaled) {
            if (useReverseConnect && !isSendStale()) {
              _sender.failReverseSetup(
                'Could not signal Direct 5GHz link to ${peer.name}.',
                null,
                reverseTransferSeq,
              );
            }
            return false;
          }
          onRemoteDirectSignaled?.call();

          if (observedFp != null && observedFp!.length == 64) {
            final normalizedFp = observedFp!.toLowerCase();
            final trusted = await _trustedDevicesService.getDevice(peer.peerId);
            if (isSendStale()) return false;
            if (trusted != null &&
                trusted.certFingerprint.trim().toLowerCase() != normalizedFp) {
              final mismatchError = HandshakeException(
                'Peer certificate mismatch for ${peer.name}.',
              );
              if (useReverseConnect) {
                _sender.failReverseSetup(
                  mismatchError,
                  null,
                  reverseTransferSeq,
                );
              } else {
                throw mismatchError;
              }
              return false;
            }
            verifiedFingerprint = normalizedFp;
            _activeDirectExpectedFp = normalizedFp;
          }
          return true;
        } catch (e, st) {
          if (isSendStale()) return false;
          if (e is HandshakeException || e is TlsException) {
            if (!useReverseConnect) rethrow;
            _sender.failReverseSetup(e, st, reverseTransferSeq);
            return false;
          }
          if (useReverseConnect) {
            _sender.failReverseSetup(
              'Could not signal Direct 5GHz link to ${peer.name}.',
              st,
              reverseTransferSeq,
            );
          }
          return false;
        } finally {
          if (!joinHostDone.isCompleted) {
            joinHostDone.complete();
          }
        }
      }

      if (useReverseConnect) {
        await _sender.sendData(
          paths: itemsToSend,
          targetIp: hostInfo.hostIp,
          targetDeviceName: peer.name,
          senderDeviceName: state.deviceName,
          port: 0,
          useTls: plan.useTls,
          expectedPeerFingerprint: verifiedFingerprint,
          expectedPeerFingerprintProvider: () => verifiedFingerprint,
          localIdentity: identity,
          parallelStreams: plan.parallelStreams,
          adaptiveStreamScaling: true,
          listenForReverseReceiver: true,
          reverseAuthToken: reverseToken,
          reverseConnectTimeout: const Duration(seconds: 35),
          onReverseListening: (boundPort) {
            final int capturedSeq = _sender.activeTransferSeq;
            unawaited(
              dispatchJoinHost(
                boundPort,
                reverseTransferSeq: capturedSeq,
              ),
            );
          },
          onVerifyPeerFingerprint: (actualFp) =>
              verifyPeerCert(actualFp, pendingJoin: joinHostDone),
          directFrequencyProvider: () => _activeDirectFrequencyMhz,
          isPrivateDirectLinkProvider: () => true,
          onPeerReportedFrequency: _setActiveDirectFrequency,
          onUpdate: onUpdate,
        );
      } else {
        final preExistingClients =
            (await _directBridge.getDirectHostClients()).toSet();
        checkSendActive();
        final signaled = await dispatchJoinHost(_activeListenPort);
        checkSendActive();
        if (!signaled) {
          throw 'Could not signal Direct 5GHz link to ${peer.name}.';
        }
        _safeEmit(
          state.copyWith(
            directLinkStatus: waitingPeerStatus,
          ),
        );
        final int targetPeerPort =
            peer.port > 0 ? peer.port : AppConstants.transferPort;
        final clientIp = await _waitForHostedClientIp(
          isAborted: () => isSendStale() || _activeDirectJoinFailed,
          preExistingClients: preExistingClients,
          probePort: targetPeerPort,
          expectedFingerprint: verifiedFingerprint,
          expectedFingerprintPrefix: peer.fingerprintPrefix,
        );
        checkSendActive();
        if (clientIp == null) {
          throw _activeDirectJoinFailed
              ? '${peer.name} could not join the Direct link.'
              : '${peer.name} did not join the Direct 5GHz link in time.';
        }
        onWifiSwitched();
        await _sender.sendData(
          paths: itemsToSend,
          targetIp: clientIp,
          targetDeviceName: peer.name,
          senderDeviceName: state.deviceName,
          port: peer.port > 0 ? peer.port : AppConstants.transferPort,
          useTls: plan.useTls,
          expectedPeerFingerprint: verifiedFingerprint,
          expectedPeerFingerprintProvider: () => verifiedFingerprint,
          localIdentity: identity,
          parallelStreams: plan.parallelStreams,
          adaptiveStreamScaling: true,
          onVerifyPeerFingerprint: (actualFp) => verifyPeerCert(actualFp),
          directFrequencyProvider: () => _activeDirectFrequencyMhz,
          isPrivateDirectLinkProvider: () => true,
          onPeerReportedFrequency: _setActiveDirectFrequency,
          onUpdate: onUpdate,
        );
      }
      return true;
    }

    if (plan.shouldLocalHostDirectGroup) {
      if (await runLocalHostDirectTransfer(
        allowFallbackToPeer: peerCanHostGroup,
        allow24GhzFallback: !peer.caps.direct5gHostCapable,
      )) {
        return;
      }
      checkSendActive();
    }

    checkSendActive();
    // Peer hosts the Direct AP/GO (e.g. Windows 5GHz Mobile Hotspot when Android
    // sends to Windows, or Android GO when an offline Windows PC sends to Android).
    _safeEmit(
      state.copyWith(
        isDirectLinkConnecting: true,
        directLinkStatus:
            'Setting up fast direct connection with ${peer.name}...',
      ),
    );

    Future<({DirectClientConnection conn, String? fallbackHostIp, int targetPort})>
    requestAndJoinPeerHost({
      required int listenPort,
      String? reverseToken,
    }) async {
      checkSendActive();
      String? ssid;
      String? psk;
      String? hostIp;
      int targetPort = peer.port;
      int? freqMhz;

      String? lanErrorReason;
      bool lanExplicitRefusal = false;
      if (preferLanControl) {
        try {
          final lanResp = await _sendLanDirectControlWithRetry(
            peer: peer,
            isStale: isSendStale,
            send: (targetHost, controlPort) {
              if (_directControlSenderOverride == null) {
                return sendDirectControl(
                  host: targetHost,
                  port: controlPort,
                  localIdentity: identity,
                  localDeviceName: state.deviceName,
                  localPort: listenPort,
                  action: 'startHostAndWait',
                  expectedPeerFingerprint: verifiedFingerprint,
                  onVerifyPeerFingerprint: verifiedFingerprint == null
                      ? (actualFp) async {
                          if (!matchesPinnedOrPrefix(actualFp)) return false;
                          verifiedFingerprint = actualFp.toLowerCase();
                          return true;
                        }
                      : null,
                  reverseConnect: useReverseConnect,
                  reverseToken: reverseToken,
                  senderCanHost5g: currentLocalCanHost5g,
                  connectTimeout: const Duration(seconds: 4),
                  responseTimeout: const Duration(seconds: 22),
                );
              }
              return _directControlSender(
                host: targetHost,
                port: controlPort,
                localIdentity: identity,
                localDeviceName: state.deviceName,
                localPort: listenPort,
                action: 'startHostAndWait',
                expectedPeerFingerprint: verifiedFingerprint,
                onVerifyPeerFingerprint: verifiedFingerprint == null
                    ? (actualFp) async {
                        if (!matchesPinnedOrPrefix(actualFp)) return false;
                        verifiedFingerprint = actualFp.toLowerCase();
                        return true;
                      }
                    : null,
                reverseConnect: useReverseConnect,
                reverseToken: reverseToken,
                connectTimeout: const Duration(seconds: 4),
                responseTimeout: const Duration(seconds: 22),
              );
            },
          );
          if (lanResp['ok'] == true &&
              lanResp['ssid'] is String &&
              lanResp['psk'] is String) {
            ssid = lanResp['ssid'] as String;
            psk = lanResp['psk'] as String;
            hostIp = lanResp['hostIp'] as String?;
            targetPort = (lanResp['port'] as num?)?.toInt() ?? peer.port;
            freqMhz = (lanResp['frequencyMhz'] as num?)?.toInt();
          } else {
            final err = lanResp['error'];
            if (err is String && err.trim().isNotEmpty) {
              lanErrorReason = err.trim();
              if (lanErrorReason == 'direct5gUnsupported' ||
                  lanErrorReason == 'directHostFailed' ||
                  lanErrorReason == 'busy' ||
                  lanErrorReason == 'fingerprintMismatch' ||
                  lanErrorReason == 'receiverFolderUnset') {
                lanExplicitRefusal = true;
              }
            }
          }
        } catch (e) {
          if (e is HandshakeException || e is TlsException) rethrow;
          lanErrorReason = e.toString();
        }
      }

      checkSendActive();
      if (ssid == null && canBleControl && !lanExplicitRefusal) {
        _pendingHostReadyPeerId = peer.peerId.trim().toLowerCase();
        _pendingHostReadyRequestId = reqId;
        _pendingHostReadyExpectedFp = peer.certFingerprint?.trim().toLowerCase();
        _pendingHostReadyExpectedFpPrefix = peer.fingerprintPrefix
            ?.trim()
            .toLowerCase();
        final hostReadyCompleter = Completer<DirectGattLinkRequestEvent>();
        hostReadyCompleter.future.catchError(
          (_) => DirectGattLinkRequestEvent(
            requestId: reqId,
            peerId: peer.peerId,
            peerName: peer.name,
            action: 'hostReady',
          ),
        );
        _pendingHostReadyCompleter = hostReadyCompleter;

        late final DirectGattLinkRequestEvent hostReady;
        try {
          final gattResp = await _directBridge.exchangeGattLink(
            bleAddress: bleAddr,
            payload: <String, dynamic>{
              'requestId': reqId,
              'peerId': identity.peerId,
              'peerName': state.deviceName,
              'peerFingerprint': identity.certFingerprint,
              'action': 'startHostAndWait',
              'port': listenPort,
              'reverseConnect': useReverseConnect,
              'reverseToken': ?reverseToken,
              'senderCanHost5g': currentLocalCanHost5g,
            },
          );
          checkSendActive();
          if (gattResp == null || gattResp['ok'] == false) {
            throw 'Could not reach ${peer.name}. Make sure both devices are nearby and unlocked.';
          }
          final fp = (gattResp['fp'] as String?)?.trim().toLowerCase();
          if (fp != null && fp.length == 64) {
            if (!matchesPinnedOrPrefix(fp)) {
              throw HandshakeException(
                'Peer certificate mismatch for ${peer.name}.',
              );
            }
            verifiedFingerprint = fp;
            if (identical(_pendingHostReadyCompleter, hostReadyCompleter)) {
              _pendingHostReadyExpectedFp = fp;
            }
          }

          hostReady = await hostReadyCompleter.future.timeout(
            const Duration(seconds: 22),
          );
        } finally {
          if (identical(_pendingHostReadyCompleter, hostReadyCompleter)) {
            _clearPendingHostReady();
          }
        }

        if (hostReady.peerFingerprint != null &&
            hostReady.peerFingerprint!.length == 64) {
          if (!matchesPinnedOrPrefix(hostReady.peerFingerprint!)) {
            throw HandshakeException(
              'Peer certificate mismatch for ${peer.name}.',
            );
          }
          verifiedFingerprint = hostReady.peerFingerprint!.toLowerCase();
        }

        ssid = hostReady.ssid;
        psk = hostReady.psk;
        hostIp = hostReady.hostIp;
        if (hostReady.port > 0) targetPort = hostReady.port;
        freqMhz = hostReady.frequencyMhz;
      }

      checkSendActive();
      if (ssid == null || psk == null) {
        final detail = (lanErrorReason != null && lanErrorReason.isNotEmpty)
            ? ' ($lanErrorReason)'
            : '';
        throw 'Could not establish a direct connection with ${peer.name}.$detail';
      }
      onRemoteDirectSignaled?.call();

      _setActiveDirectFrequency(freqMhz);
      final String clientConnectStatus = 'Connecting directly to ${peer.name}...';
      _safeEmit(
        state.copyWith(
          directLinkStatus: clientConnectStatus,
        ),
      );
      onWifiSwitched();
      final clientConn = await _directBridge.connectDirectClient(
        ssid: ssid,
        psk: psk,
        frequencyMhz: freqMhz,
        expectedGatewayIp: hostIp,
      );
      checkSendActive();
      if (clientConn == null) {
        throw 'Could not connect to ${peer.name}\'s direct Wi-Fi.';
      }
      _setActiveDirectFrequency(clientConn.frequencyMhz ?? freqMhz);
      return (conn: clientConn, fallbackHostIp: hostIp, targetPort: targetPort);
    }

    if (useReverseConnect) {
      final reverseToken = generateTransferSessionId();
      final joinDone = Completer<void>();
      bool suppressFallbackErrorUpdate = false;
      Object? reverseHostFallbackError;
      try {
        await _sender.sendData(
          paths: itemsToSend,
          targetIp: peer.lanIp ?? '0.0.0.0',
          targetDeviceName: peer.name,
          senderDeviceName: state.deviceName,
          port: 0,
          useTls: plan.useTls,
          expectedPeerFingerprint: verifiedFingerprint,
          expectedPeerFingerprintProvider: () => verifiedFingerprint,
          localIdentity: identity,
          parallelStreams: plan.parallelStreams,
          adaptiveStreamScaling: true,
          listenForReverseReceiver: true,
          reverseAuthToken: reverseToken,
          reverseConnectTimeout: const Duration(seconds: 35),
          onReverseListening: (boundPort) {
            final int capturedSeq = _sender.activeTransferSeq;
            unawaited(() async {
              try {
                await requestAndJoinPeerHost(
                  listenPort: boundPort,
                  reverseToken: reverseToken,
                );
              } catch (e, st) {
                if (isSendStale()) return;
                final errStr = e.toString();
                final bool isUnsupported =
                    errStr.contains('direct5gUnsupported');
                final bool isHostFailed = errStr.contains('directHostFailed');
                if (!plan.shouldLocalHostDirectGroup &&
                    ((isUnsupported && currentLocalCanHost5g) ||
                        (isHostFailed && localCanHostGroup()))) {
                  suppressFallbackErrorUpdate = true;
                  reverseHostFallbackError = e;
                }
                _sender.failReverseSetup(e, st, capturedSeq);
              } finally {
                if (!joinDone.isCompleted) {
                  joinDone.complete();
                }
              }
            }());
          },
          onVerifyPeerFingerprint: (actualFp) =>
              verifyPeerCert(actualFp, pendingJoin: joinDone),
          directFrequencyProvider: () => _activeDirectFrequencyMhz,
          resolveDirectFrequency: () async {
            if (_activeDirectFrequencyMhz == null && !joinDone.isCompleted) {
              await joinDone.future.timeout(
                const Duration(milliseconds: 600),
                onTimeout: () {},
              );
            }
            return _activeDirectFrequencyMhz;
          },
          isPrivateDirectLinkProvider: () => true,
          onPeerReportedFrequency: _setActiveDirectFrequency,
          onUpdate: (model) {
            if (suppressFallbackErrorUpdate &&
                model.phase == TransferPhase.failed) {
              return;
            }
            onUpdate(model);
          },
        );
        return;
      } catch (e) {
        checkSendActive();
        final errStr = (reverseHostFallbackError ?? e).toString();
        final bool isUnsupported = errStr.contains('direct5gUnsupported');
        final bool isHostFailed = errStr.contains('directHostFailed');
        if (!plan.shouldLocalHostDirectGroup &&
            ((isUnsupported && currentLocalCanHost5g) ||
                (isHostFailed && localCanHostGroup()))) {
          _markPeerLackingDirect5gHost(
            peer.peerId,
            isUnsupported: isUnsupported,
          );
          useReverseConnect = SmartLinkEvaluator.resolveUseReverseConnect(
            localHostsGo: true,
            localPlatform: localCaps.localPlatform,
            peerPlatform: peer.platform,
          );
          await runLocalHostDirectTransfer(allowFallbackToPeer: false);
          return;
        }
        rethrow;
      }
    }

    late final ({DirectClientConnection conn, String? fallbackHostIp, int targetPort})
        joined;
    try {
      joined = await requestAndJoinPeerHost(
        listenPort: _activeListenPort,
      );
    } catch (e) {
      checkSendActive();
      final errStr = e.toString();
      final bool isUnsupported = errStr.contains('direct5gUnsupported');
      final bool isHostFailed = errStr.contains('directHostFailed');
      if (!plan.shouldLocalHostDirectGroup &&
          ((isUnsupported && currentLocalCanHost5g) ||
              (isHostFailed && localCanHostGroup()))) {
        _markPeerLackingDirect5gHost(
          peer.peerId,
          isUnsupported: isUnsupported,
        );
        useReverseConnect = SmartLinkEvaluator.resolveUseReverseConnect(
          localHostsGo: true,
          localPlatform: localCaps.localPlatform,
          peerPlatform: peer.platform,
        );
        await runLocalHostDirectTransfer(allowFallbackToPeer: false);
        return;
      }
      rethrow;
    }
    checkSendActive();
    final targetHostIp = joined.conn.gatewayIp.isNotEmpty
        ? joined.conn.gatewayIp
        : (joined.fallbackHostIp ?? '192.168.49.1');

    await _sender.sendData(
      paths: itemsToSend,
      targetIp: targetHostIp,
      targetDeviceName: peer.name,
      senderDeviceName: state.deviceName,
      port: joined.targetPort,
      useTls: plan.useTls,
      expectedPeerFingerprint: verifiedFingerprint,
      expectedPeerFingerprintProvider: () => verifiedFingerprint,
      localIdentity: identity,
      parallelStreams: plan.parallelStreams,
      adaptiveStreamScaling: true,
      onVerifyPeerFingerprint: (actualFp) => verifyPeerCert(actualFp),
      directFrequencyProvider: () => _activeDirectFrequencyMhz,
      isPrivateDirectLinkProvider: () => true,
      onPeerReportedFrequency: _setActiveDirectFrequency,
      onUpdate: onUpdate,
    );
  }

  @override
  Future<void> close() {
    _receiverSessionSeq++;
    _sendSessionToken++;
    if (Platform.isAndroid) {
      FlutterForegroundTask.removeTaskDataCallback(_onReceiveTaskData);
    }
    if (_notifCompleter != null && !_notifCompleter!.isCompleted) {
      _notifCompleter!.complete(false);
    }
    if (_authCompleter != null && !_authCompleter!.isCompleted) {
      _authCompleter!.complete(false);
    }
    _clearPendingHostReady(failError: 'TransferCubit closed');
    _hostedDirectWatchdogTimer?.cancel();
    _hostedDirectWatchdogTimer = null;
    final pendingAbort = _hostedDirectAbortCompleter;
    _hostedDirectAbortCompleter = null;
    if (pendingAbort != null && !pendingAbort.isCompleted) {
      pendingAbort.complete();
    }
    _hostedDirectSessionEpoch++;
    _activeHostedDirectSession = false;
    _activeDirectSubnetPrefix = null;
    unawaited(_receiver.abortPendingFinalAck());
    _peerPruneTimer?.cancel();
    _discoverySubscription?.cancel();
    _heartbeatSubscription?.cancel();
    _directEventsSubscription?.cancel();
    _peersSubscription?.cancel();
    _connectivitySubscription?.cancel();
    _directBridge.stopBleDiscovery();
    _directBridge.stopDirectSession();
    _activeDirectRouteLabel = null;
    unawaited(_syncTransferIsolation(sending: false, receiving: false));
    _peerRegistry.dispose();
    discoveryService.dispose();
    _receiver.stop();
    _sender.cancel();
    _stopForegroundService();
    return super.close();
  }

  void cancelSending({String? reason}) {
    _sendSessionToken++;
    _sender.cancel(reason: reason);
    _clearPendingHostReady(failError: reason ?? "Transfer Cancelled");
    _resetActiveDirectSendState(clearActiveFlag: true);
    unawaited(_stopDirectSessionPreservingActiveReceive());
    discoveryService.setTransientStatusSuppressed(false);
    unawaited(_syncTransferIsolation(sending: false));
    final bool retryable =
        _lastAttemptedSendPaths != null &&
        _lastAttemptedSendPaths!.isNotEmpty &&
        _lastAttemptedSendPeer != null;
    _safeEmit(
      state.copyWith(
        isTransferring: false,
        isDirectLinkConnecting: false,
        canRetryLastSend: retryable,
        clearDirectLinkStatus: true,
        clearFeedback: true,
        model: TransferModel(
          status: reason ?? "Transfer Cancelled",
          transferred: state.model.transferred,
          totalSize: state.model.totalSize,
          progress: state.model.progress,
          fileName: state.model.fileName,
          phase: TransferPhase.cancelled,
        ),
      ),
    );
    _restoreIdleReceiverNotification();
  }

  void cancelReceiving({String? reason}) {
    _receiveCancelGeneration++;
    final bool? receiverIsDirect = _receiver.activeTransferIsPrivateDirect;
    if (state.isReceivingActive) {
      _pendingCancelledReceiveHistoryLog = true;
    }
    _receiver.cancelActiveTransfer(reason: reason);
    unawaited(_syncTransferIsolation(receiving: false));
    if (state.authRequest != null) {
      resolveAuth(false);
    }
    _safeEmit(
      state.copyWith(
        isReceivingActive: false,
        isDirectLinkConnecting: false,
        clearDirectLinkStatus: true,
        clearFeedback: true,
        clearAuthRequest: true,
        model: TransferModel(
          status: reason ?? "Transfer Cancelled",
          transferred: state.model.transferred,
          totalSize: state.model.totalSize,
          progress: state.model.progress,
          fileName: state.model.fileName,
          phase: TransferPhase.cancelled,
        ),
      ),
    );
    if (receiverIsDirect != false) {
      _scheduleHostedDirectStopAfterWait(
        waitFn: _receiver.waitForPendingRejection,
      );
    }
  }

  Future<void> openReceivedFolder() async {
    final folder = state.receiveFolder;
    if (folder == null) return;

    try {
      await FileUtils.openFolder(folder, createIfMissing: true);
    } catch (e) {
      if (Platform.isAndroid) {
        _safeEmit(
          state.copyWith(
            errorMessage:
                "Could not open folder automatically. Please check: $folder",
          ),
        );
      } else {
        _safeEmit(state.copyWith(errorMessage: "Error opening folder: $e"));
      }
    }
  }

  void dismissProgress() {
    // Only clear Android share cache when dismissing an outgoing transfer that
    // has NO newly queued outgoing files (never wipe files shared/selected while
    // the previous transfer's completion screen was visible!).
    _lastAttemptedSendPaths = null;
    _lastAttemptedSendPeer = null;
    _lastAttemptedTargetIp = null;
    if (!state.isLastTransferIncoming && state.selectedPaths.isEmpty) {
      if (Platform.isAndroid) {
        NativeShareService.cancel();
      }
    }

    final bool canClearDirectBanner =
        !state.isTransferring &&
        !state.isReceivingActive &&
        !_isHandlingIncomingDirect &&
        !_isStartingHostedDirect;
    _safeEmit(
      state.copyWith(
        showProgressView: false,
        canRetryLastSend: false,
        isDirectLinkConnecting: canClearDirectBanner ? false : null,
        clearDirectLinkStatus: canClearDirectBanner,
      ),
    );
    _restoreIdleReceiverNotification();
  }

  Future<double> _getPathSizeMB(String path) async {
    try {
      if (await FileSystemEntity.isDirectory(path)) {
        int totalBytes = 0;
        await for (final entity in Directory(
          path,
        ).list(recursive: true, followLinks: false).handleError((_) {})) {
          if (entity is File) {
            try {
              totalBytes += await entity.length();
            } catch (_) {}
          }
        }
        return totalBytes / 1024 / 1024;
      } else {
        final file = File(path);
        if (await file.exists()) {
          final len = await file.length();
          return len / 1024 / 1024;
        }
      }
    } catch (_) {}
    return 0.0;
  }

  /// Sends a Direct Wi-Fi LAN control request, retrying briefly on transient
  /// socket/timeout errors (e.g. while Android finishes re-associating with
  /// the router Wi-Fi right after an earlier Direct session).
  Future<Map<String, dynamic>> _sendLanDirectControlWithRetry({
    required UnifiedPeer peer,
    required Future<Map<String, dynamic>> Function(String host, int port) send,
    bool Function()? isStale,
    int maxAttempts = 3,
    Duration retryDelay = const Duration(milliseconds: 500),
  }) async {
    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      if (isClosed || (isStale?.call() ?? false)) {
        throw 'Transfer Cancelled';
      }
      final latestPeer = _peerRegistry.getByPeerId(peer.peerId);
      final String? targetIp =
          (latestPeer?.lanIp != null && latestPeer!.lanIp!.isNotEmpty)
              ? latestPeer.lanIp
              : peer.lanIp;
      if (targetIp == null || targetIp.isEmpty) {
        throw const SocketException('Peer LAN IP is unavailable');
      }
      final targetPort = latestPeer?.port ?? peer.port;
      try {
        return await send(targetIp, targetPort);
      } on HandshakeException {
        rethrow;
      } on TlsException {
        rethrow;
      } catch (e) {
        final isTransient = e is SocketException || e is TimeoutException;
        if (!isTransient ||
            attempt + 1 >= maxAttempts ||
            isClosed ||
            (isStale?.call() ?? false)) {
          rethrow;
        }
        await Future<void>.delayed(retryDelay);
        if (isClosed || (isStale?.call() ?? false)) {
          throw 'Transfer Cancelled';
        }
      }
    }
    throw StateError('LAN direct control retries exhausted');
  }
}
