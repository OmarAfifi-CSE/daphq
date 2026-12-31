import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:device_info_plus/device_info_plus.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';

import '../core/app_constants.dart';
import '../core/utils/picked_directory_resolver.dart';
import '../fabric/ble_beacon_codec.dart';
import '../fabric/direct_client_prober.dart';
import '../fabric/direct_host_cooldown_tracker.dart';
import '../fabric/direct_native_bridge.dart';
import '../fabric/peer_models.dart';
import '../fabric/peer_registry.dart';
import '../fabric/smart_link_evaluator.dart';
import '../models/discovery_model.dart';
import '../models/transfer_model.dart';
import '../platform/android_foreground_task_handler.dart';
import '../platform/android_native_file_picker.dart';
import '../platform/android_permission_coordinator.dart';
import '../platform/android_share_intake_service.dart';
import '../platform/desktop_window_helper.dart';
import '../platform/os_folder_opener.dart';
import '../protocol/receiver_controller.dart';
import '../protocol/sender_controller.dart';
import '../protocol/transfer_protocol.dart'
    show DirectControlRequest, generateTransferSessionId, sendDirectControl;
import '../security/device_identity_service.dart';
import '../security/trusted_devices_service.dart';
import '../services/discovery_service.dart';
import '../services/receive_folder_store.dart';
import '../services/transfer_history_recorder.dart';
import 'transfer_state.dart';

part 'transfer_cubit_direct.dart';
part 'transfer_cubit_receive.dart';
part 'transfer_cubit_selection.dart';
part 'transfer_cubit_send.dart';

typedef DirectControlSenderFn =
    Future<Map<String, dynamic>> Function({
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

typedef HostedClientProberFn = HostedClientPortProberFn;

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
  final DirectHostCooldownTracker _hostCooldownTracker =
      DirectHostCooldownTracker();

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
  int _sessionRevision = 0;
  bool _isNativePickerOpen = false;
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
  bool _receivingIsolationActive = false;
  bool _appliedTransferIsolation = false;
  DateTime? _lastForegroundNotificationUpdate;
  Completer<void>? _pendingIncomingJoinFreqCompleter;

  DiscoveryService get discovery => discoveryService;

  String? get _stableDirectSsidTag =>
      deriveStableDirectSsidTag(_localIdentity?.peerId ?? state.localPeerId);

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

  void _safeEmit(TransferState nextState) {
    if (!isClosed) {
      emit(nextState);
    }
  }

  Future<void> _syncTransferIsolation({bool? sending, bool? receiving}) async {
    if (sending != null) _sendingIsolationActive = sending;
    if (receiving != null) _receivingIsolationActive = receiving;
    final bool desired = _sendingIsolationActive || _receivingIsolationActive;
    if (desired == _appliedTransferIsolation) return;
    _appliedTransferIsolation = desired;
    discoveryService.setBroadcastPaused(desired);
    await _directBridge.setTransferPowerLock(desired);
  }

  LocalRadioCapabilities _effectiveLocalRadioCapabilities() {
    if (_hostCooldownTracker.consumeExpiredLocalSuppression() &&
        _localRadioCaps != null) {
      final restored = _localRadioCaps!.copyWith(canHostDirect5g: true);
      _localRadioCaps = restored;
      unawaited(
        _applyLocalCapabilities(restored, restartBleIfNeeded: false),
      );
    }
    return _localRadioCaps ??
        LocalRadioCapabilities.fallbackForPlatform(
          DirectNativeBridge.currentPlatform(),
        );
  }

  void _suppressLocalDirect5gHostTemporarily() {
    _hostCooldownTracker.suppressLocal5gHost();
    final updatedCaps = _localRadioCaps?.copyWith(canHostDirect5g: false);
    if (updatedCaps != null) {
      _localRadioCaps = updatedCaps;
      unawaited(
        _applyLocalCapabilities(updatedCaps, restartBleIfNeeded: false),
      );
    }
  }

  void _setActiveDirectFrequency(int? frequencyMhz) {
    if (frequencyMhz != null && frequencyMhz > 0) {
      _activeDirectFrequencyMhz = frequencyMhz;
    }
    _activeDirectRouteLabel = directRouteLabelForFrequency(
      _activeDirectFrequencyMhz ?? frequencyMhz,
    );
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
    } catch (e) {
      debugPrint('TransferCubit: identity loadOrCreate failed: $e');
    }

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
      _hostCooldownTracker.resetNativeCapability(caps.canHostDirect5g);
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
    } catch (e) {
      debugPrint('TransferCubit: startBleDiscovery failed: $e');
    }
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
    } catch (e) {
      debugPrint('TransferCubit: _refreshTrustedDevices failed: $e');
    }
  }

  /// Pure read-only evaluation of the predicted link plan for [peer] using the
  /// cubit's configured [SmartLinkEvaluator] and current radio capabilities.
  /// Safe to call from `Widget.build()` with zero state/platform side effects.
  LinkPlan planForPeer(UnifiedPeer peer) {
    final caps =
        state.localRadioCapabilities ??
        _localRadioCaps ??
        LocalRadioCapabilities.fallbackForPlatform(
          DirectNativeBridge.currentPlatform(),
        );
    return _linkEvaluator.planTransfer(
      peer: peer,
      localCaps: caps,
      localPeerId: state.localPeerId ?? _localIdentity?.peerId ?? '',
    );
  }

  Future<void> revokeTrustedDevice(String peerId) async {
    try {
      await _trustedDevicesService.revokeDevice(peerId);
      await _refreshTrustedDevices();
    } catch (e) {
      debugPrint('TransferCubit: revokeTrustedDevice failed: $e');
    }
  }

  Future<void> revokeTrustedDevices(Iterable<String> peerIds) async {
    try {
      await _trustedDevicesService.revokeDevices(peerIds);
      await _refreshTrustedDevices();
    } catch (e) {
      debugPrint('TransferCubit: revokeTrustedDevices failed: $e');
    }
  }

  // --- Receive / Foreground Lifecycle Public API ---
  void setReceiveFolder(String path, {bool saveToPrefs = true}) =>
      _setReceiveFolderImpl(path, saveToPrefs: saveToPrefs);

  void stopReceiver({String? reason}) => _stopReceiverImpl(reason: reason);

  Future<void> startReceiver() => _startReceiverImpl();

  Future<void> resolveAuth(
    bool accept, {
    bool trustPeer = false,
    bool replaceSameNamePeers = false,
  }) => _resolveAuthImpl(
    accept,
    trustPeer: trustPeer,
    replaceSameNamePeers: replaceSameNamePeers,
  );

  void resolveNotificationWarning(bool proceed) =>
      _resolveNotificationWarningImpl(proceed);

  void cancelReceiving({String? reason}) =>
      _cancelReceivingImpl(reason: reason);

  // --- File Selection Public API ---
  Future<void> addExternalFiles(List<String> paths) =>
      _addExternalFilesImpl(paths);

  void setExternalShareAdding(bool adding) =>
      _setExternalShareAddingImpl(adding);

  void reportShareCopyError(String fileName) =>
      _reportShareCopyErrorImpl(fileName);

  Future<void> addSelectedPaths(
    List<String> paths, {
    bool showLoading = true,
  }) => _addSelectedPathsImpl(paths, showLoading: showLoading);

  void removeSelectedPath(String path) => _removeSelectedPathImpl(path);

  void clearSelection() => _clearSelectionImpl();

  Future<void> pickItems(FileType type) => _pickItemsImpl(type);

  Future<void> pickFolder() => _pickFolderImpl();

  // --- Send Public API ---
  Future<void> sendData({List<String>? paths}) => _sendDataImpl(paths: paths);

  Future<void> sendToPeer(UnifiedPeer peer, {List<String>? paths}) =>
      _sendToPeerImpl(peer, paths: paths);

  Future<void> retryLastSend() => _retryLastSendImpl();

  void cancelSending({String? reason}) => _cancelSendingImpl(reason: reason);

  // --- Shared UI State & Navigation Actions ---
  void setTargetIp(String ip) {
    _safeEmit(state.copyWith(targetIp: ip));
  }

  void clearFeedback() {
    _safeEmit(state.copyWith(clearFeedback: true));
  }

  Future<void> openReceivedFolder() async {
    final folder = state.receiveFolder;
    if (folder == null) return;

    try {
      await OsFolderOpener.openFolder(folder, createIfMissing: true);
    } catch (e) {
      if (Platform.isAndroid) {
        _safeEmit(
          state.copyWith(
            errorMessage:
                'Could not open folder automatically. Please check: $folder',
          ),
        );
      } else {
        _safeEmit(state.copyWith(errorMessage: 'Error opening folder: $e'));
      }
    }
  }

  void dismissProgress() {
    _lastAttemptedSendPaths = null;
    _lastAttemptedSendPeer = null;
    _lastAttemptedTargetIp = null;
    if (!state.isLastTransferIncoming && state.selectedPaths.isEmpty) {
      if (Platform.isAndroid) {
        AndroidShareIntakeService.cancel();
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
}
