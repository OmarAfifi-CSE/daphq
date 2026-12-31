part of 'transfer_cubit.dart';

/// Direct 5GHz Wi-Fi P2P / SoftAP & BLE GATT orchestration helpers for [TransferCubit].
extension _TransferCubitDirect on TransferCubit {
  Completer<void> _resetHostedDirectAbortCompleter() {
    final prev = _hostedDirectAbortCompleter;
    if (prev != null && !prev.isCompleted) {
      prev.complete();
    }
    final next = Completer<void>();
    _hostedDirectAbortCompleter = next;
    return next;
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
      unawaited(_applyLocalCapabilities(caps, restartBleIfNeeded: true));
      return;
    }

    if (event is DirectGattLinkRequestEvent) {
      if (event.action == 'hostReady' || event.action == 'hostFailed') {
        final normalizedPeer = event.peerId.trim().toLowerCase();
        final normalizedFp = event.peerFingerprint?.trim().toLowerCase();
        final matchesReq =
            _pendingHostReadyRequestId != null &&
            event.requestId == _pendingHostReadyRequestId;
        final matchesPeer =
            _pendingHostReadyPeerId == null ||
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
        _activeDirectSubnetPrefix = DirectClientProber.extractIpv4SubnetPrefix(
          hostInfo.hostIp,
        );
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
    if (_activeDirectExpectedFp != null &&
        _activeDirectExpectedFp!.isNotEmpty) {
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
      final String? targetLanIp = (lanIp != null && lanIp.isNotEmpty)
          ? lanIp
          : senderPeer?.lanIp;
      final int targetPort = (senderPeer != null && senderPeer.port > 0)
          ? senderPeer.port
          : AppConstants.transferPort;
      final String? resolvedFp =
          (expectedPeerFingerprint != null &&
              expectedPeerFingerprint.trim().isNotEmpty)
          ? expectedPeerFingerprint.trim().toLowerCase()
          : senderPeer?.certFingerprint?.trim().toLowerCase();
      final String? resolvedPrefix = senderPeer?.fingerprintPrefix
          ?.trim()
          .toLowerCase();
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
      if (_isBusyForIncomingDirect) return;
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
      if (!trust.allowed) return;
      expectedSenderFp = event.peerFingerprint ?? trust.trustedFingerprint;

      final PeerPlatform localPlatform =
          _localRadioCaps?.localPlatform ??
          DirectNativeBridge.currentPlatform();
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
      _activeDirectSubnetPrefix = DirectClientProber.extractIpv4SubnetPrefix(
        event.hostIp,
      );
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
        _activeDirectSubnetPrefix = DirectClientProber.extractIpv4SubnetPrefix(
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
        _scheduleHostedDirectWatchdog(timeout: const Duration(seconds: 35));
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
    } catch (e) {
      debugPrint('TransferCubit: _handleIncomingJoinHost error: $e');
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

  Future<String?> _waitForHostedClientIp({
    required bool Function() isAborted,
    Set<String> preExistingClients = const <String>{},
    int? probePort,
    String? expectedFingerprint,
    String? expectedFingerprintPrefix,
    Duration timeout = const Duration(seconds: 26),
    Duration? existingClientGrace,
  }) {
    return DirectClientProber.waitForHostedClientIp(
      directBridge: _directBridge,
      isAborted: () => isClosed || isAborted(),
      preExistingClients: preExistingClients,
      probePortNumber: probePort,
      expectedFingerprint: expectedFingerprint,
      expectedFingerprintPrefix: expectedFingerprintPrefix,
      proberOverride: _hostedClientProberOverride,
      timeout: timeout,
      existingClientGrace: existingClientGrace ?? _existingClientProbeGrace,
    );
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
    if (_isBusyForIncomingDirect) return;
    _isStartingHostedDirect = true;
    _hostedDirectWatchdogTimer?.cancel();
    _syncDirectTransientSuppression();
    try {
      final normalizedPeerId = event.peerId.trim().toLowerCase();
      final trustCheck = await _validateIncomingDirectTrust(
        event.peerId,
        event.peerFingerprint,
      );
      if (!trustCheck.allowed) return;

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
          (event.peerFingerprint ?? trustCheck.trustedFingerprint)
              ?.trim()
              .toLowerCase();
      _activeDirectSubnetPrefix = DirectClientProber.extractIpv4SubnetPrefix(
        hostInfo.hostIp,
      );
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
                event.peerFingerprint ?? trustCheck.trustedFingerprint,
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
