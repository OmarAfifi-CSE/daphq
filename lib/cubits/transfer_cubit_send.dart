part of 'transfer_cubit.dart';

/// Outgoing transfer orchestration, Direct 5GHz -> Router LAN fallback,
/// bidirectional host-role flip, and sender progress notifications.
extension _TransferCubitSend on TransferCubit {
  Future<void> _sendDataImpl({List<String>? paths}) async {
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

    String targetDeviceName = 'the other device';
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

  Future<void> _sendToPeerImpl(UnifiedPeer peer, {List<String>? paths}) async {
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

  Future<void> _retryLastSendImpl() async {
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
      'Sending files...',
      button: const NotificationButton(
        id: 'cancelSendingButton',
        text: 'Cancel Sending',
      ),
    );
    if (mySendToken != _sendSessionToken || isClosed) return;

    _safeEmit(state.copyWith(clearSelection: true));

    bool directSessionStarted = false;
    try {
      await _syncTransferIsolation(sending: true);
      final identity = _localIdentity ?? await _identityService.loadOrCreate();
      _localIdentity = identity;
      final localCaps = _effectiveLocalRadioCapabilities();

      peer = _peerRegistry.getByPeerId(peer.peerId) ?? peer;
      if (_hostCooldownTracker.isPeerLacking5gHost(peer.peerId) &&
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
        _activeDirectExpectedFpPrefix = peer.fingerprintPrefix
            ?.trim()
            .toLowerCase();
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
          final bool securityBlocked =
              directError is HandshakeException ||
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

      await TransferHistoryRecorder.recordSend(
        paths: itemsToSend,
        phase: TransferPhase.done,
      );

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

      await TransferHistoryRecorder.recordSend(
        paths: itemsToSend,
        phase: terminalPhase,
      );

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
            errorMessage:
                terminalPhase == TransferPhase.failed && !state.showProgressView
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
    _safeEmit(
      state.copyWith(
        model: model,
        isDirectLinkConnecting: clearDirectSetup ? false : null,
        clearDirectLinkStatus: clearDirectSetup,
      ),
    );
    if (Platform.isAndroid && state.isTransferring) {
      final now = DateTime.now();
      final bool isSendingBusy = model.phase == TransferPhase.sending;
      final bool shouldThrottle =
          isSendingBusy &&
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
        (peer.platform == PeerPlatform.android &&
            peer.caps.directClientCapable);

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
      _safeEmit(state.copyWith(directLinkStatus: waitingPeerStatus));

      final String? reverseToken = useReverseConnect
          ? generateTransferSessionId()
          : null;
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
              if (signaled && echoedReqId != null && echoedReqId.isNotEmpty) {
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
              dispatchJoinHost(boundPort, reverseTransferSeq: capturedSeq),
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
        _safeEmit(state.copyWith(directLinkStatus: waitingPeerStatus));
        final int targetPeerPort = peer.port > 0
            ? peer.port
            : AppConstants.transferPort;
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

    Future<bool> tryHostRoleFlipFallback(Object err) async {
      final errStr = err.toString();
      final bool isUnsupported = errStr.contains('direct5gUnsupported');
      final bool isHostFailed = errStr.contains('directHostFailed');
      if (plan.shouldLocalHostDirectGroup ||
          !((isUnsupported && currentLocalCanHost5g) ||
              (isHostFailed && localCanHostGroup()))) {
        return false;
      }
      _hostCooldownTracker.markPeerLacking5gHost(
        peer.peerId,
        isUnsupported: isUnsupported,
      );
      useReverseConnect = SmartLinkEvaluator.resolveUseReverseConnect(
        localHostsGo: true,
        localPlatform: localCaps.localPlatform,
        peerPlatform: peer.platform,
      );
      await runLocalHostDirectTransfer(allowFallbackToPeer: false);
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
    _safeEmit(
      state.copyWith(
        isDirectLinkConnecting: true,
        directLinkStatus:
            'Setting up fast direct connection with ${peer.name}...',
      ),
    );

    Future<
      ({DirectClientConnection conn, String? fallbackHostIp, int targetPort})
    >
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
      final String clientConnectStatus =
          'Connecting directly to ${peer.name}...';
      _safeEmit(state.copyWith(directLinkStatus: clientConnectStatus));
      onWifiSwitched();
      final clientConn = await _directBridge.connectDirectClient(
        ssid: ssid,
        psk: psk,
        frequencyMhz: freqMhz,
        expectedGatewayIp: hostIp,
      );
      checkSendActive();
      if (clientConn == null) {
        throw "Could not connect to ${peer.name}'s direct Wi-Fi.";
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
        if (await tryHostRoleFlipFallback(reverseHostFallbackError ?? e)) {
          return;
        }
        rethrow;
      }
    }

    late final ({
      DirectClientConnection conn,
      String? fallbackHostIp,
      int targetPort,
    })
    joined;
    try {
      joined = await requestAndJoinPeerHost(listenPort: _activeListenPort);
    } catch (e) {
      checkSendActive();
      if (await tryHostRoleFlipFallback(e)) return;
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

  void _cancelSendingImpl({String? reason}) {
    _sendSessionToken++;
    _sender.cancel(reason: reason);
    _clearPendingHostReady(failError: reason ?? 'Transfer Cancelled');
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
          status: reason ?? 'Transfer Cancelled',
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
}
