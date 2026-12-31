part of 'transfer_cubit.dart';

/// Connectivity, discovery startup, Android foreground/permissions, and
/// incoming receiver lifecycle helpers for [TransferCubit].
extension _TransferCubitReceive on TransferCubit {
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
          final hasLocalNet = await DiscoveryService.hasActiveLocalNetwork();
          if (!hasLocalNet &&
              !isClosed &&
              state.isTransferring &&
              !state.isDirectLinkConnecting &&
              !_isDirectTransferActive &&
              state.model.phase != TransferPhase.done) {
            cancelSending(reason: 'No network connection. Transfer cancelled.');
          }
        }
      }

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

  Future<void> _initDiscovery() async {
    String deviceName = 'Unknown Device';
    final deviceInfo = DeviceInfoPlugin();

    try {
      if (Platform.isAndroid) {
        final androidInfo = await deviceInfo.androidInfo;
        deviceName = '${androidInfo.manufacturer} ${androidInfo.model}';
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
    } catch (e) {
      debugPrint('TransferCubit: initializeFabric failed: $e');
    }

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

    final String? defaultPath = await ReceiveFolderStore.resolveInitialFolder();

    if (defaultPath != null && state.receiveFolder == null) {
      setReceiveFolder(defaultPath, saveToPrefs: false);
      startReceiver();
    }

    _safeEmit(state.copyWith(isLocatingFolder: false));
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

    final deviceInfo = DeviceInfoPlugin();
    final androidInfo = await deviceInfo.androidInfo;
    final sdkInt = androidInfo.version.sdkInt;

    if (sdkInt >= 30) {
      if (await Permission.manageExternalStorage.isGranted) {
        hasStorage = true;
      } else {
        final status = await Permission.manageExternalStorage.request();
        hasStorage = status.isGranted;
        storagePermanentlyDenied = status.isPermanentlyDenied;
      }
    } else {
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
                'Error: Storage permission is strictly required to transfer files.',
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
      final bool proceed = await completer.future;
      if (identical(_notifCompleter, completer)) {
        _notifCompleter = null;
      }
      if (!proceed) return false;
      showedWarning = true;
      _safeEmit(
        state.copyWith(
          errorMessage:
              'Warning: Transfer may stop if minimized without notifications.',
        ),
      );
    } else if (!notifStatus.isGranted &&
        notifStatus != PermissionStatus.permanentlyDenied) {
      return false;
    }

    // 2. Battery Optimization Check (Fire-and-forget Async)
    _triggerBatteryCheck(showedWarning);
    return true;
  }

  Future<void> _triggerBatteryCheck(bool showedWarning) async {
    final bool isIgnoring =
        await Permission.ignoreBatteryOptimizations.isGranted;
    if (!isIgnoring) {
      final delay = showedWarning
          ? const Duration(milliseconds: 4500)
          : const Duration(milliseconds: 500);
      await Future.delayed(delay);

      if (isClosed || (!state.isReceiving && !state.isTransferring)) {
        return;
      }

      _safeEmit(state.copyWith(showBatteryOptimizationSnackBar: true));
    }
  }

  Future<void> _startForegroundService(
    String title,
    String text, {
    NotificationButton? button,
  }) async {
    if (Platform.isAndroid) {
      final safeTitle = title.isEmpty ? AppConstants.appName : title;
      final safeText = text.isEmpty ? 'Running...' : text;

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

  void _restoreIdleReceiverNotification({
    bool serverFailed = false,
    bool skipUpdateWhenTransferring = false,
  }) {
    if (state.isReceiving && !serverFailed) {
      if (Platform.isAndroid &&
          (!skipUpdateWhenTransferring || !state.isTransferring)) {
        FlutterForegroundTask.updateService(
          notificationTitle: AppConstants.appName,
          notificationText: 'Waiting for incoming files...',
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

  void _setReceiveFolderImpl(String path, {bool saveToPrefs = true}) {
    _safeEmit(state.copyWith(receiveFolder: path));

    if (saveToPrefs) {
      unawaited(ReceiveFolderStore.saveFolder(path));
    }

    if (state.isReceiving && !state.isReceivingActive) {
      startReceiver();
    }
  }

  void _stopReceiverImpl({String? reason}) {
    _receiverSessionSeq++;
    _receiveCancelGeneration++;
    _receiver.stop(reason: reason);
    _hostedDirectSessionEpoch++;
    unawaited(_stopHostedDirectSession());
    discoveryService.triggerBroadcast(isOnline: false);
    _safeEmit(
      state.copyWith(
        isReceiving: false,
        isReceivingActive: false,
        clearFeedback: true,
        model: TransferModel(
          status: reason ?? 'Receiver Stopped',
          transferred: 0,
          totalSize: 0,
          progress: 0,
          fileName: '',
        ),
      ),
    );
    _stopForegroundService();
  }

  void _handleAuthDismissed() {
    _pendingAuthV2Request = null;
    if (state.authRequest != null) {
      _safeEmit(state.copyWith(clearAuthRequest: true));
    }
    if (_authCompleter != null && !_authCompleter!.isCompleted) {
      _authCompleter!.complete(false);
    }
  }

  void _handleReceiverModelUpdate(TransferModel model) {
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
    final String? capturedDirectLabel = allowDirectBadge
        ? (_activeDirectRouteLabel ?? 'Direct Wi-Fi')
        : null;

    _receiverUpdateChain = _receiverUpdateChain.then((_) async {
      if (isClosed) return;
      _lastReceiverPhase = phase;
      final bool isBusy =
          phase == TransferPhase.receiving || phase == TransferPhase.finalizing;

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

      if (finishedActiveReceive) {
        _pendingCancelledReceiveHistoryLog = false;
        await TransferHistoryRecorder.recordReceive(
          phase: phase,
          receivedMetadata: _receiver.lastReceivedMetadata,
          fallbackFileName: model.fileName,
          fallbackTotalSizeMB: model.totalSize,
          receiveFolder: state.receiveFolder,
        );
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
        _safeEmit(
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
        final shouldThrottle =
            isBusy &&
            _lastForegroundNotificationUpdate != null &&
            now.difference(_lastForegroundNotificationUpdate!).inMilliseconds <
                1500;
        if (!shouldThrottle) {
          _lastForegroundNotificationUpdate = now;
          final String title = isBusy
              ? 'Receiving: ${model.fileName}'
              : AppConstants.appName;
          final String text = isBusy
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

  Future<void> _startReceiverImpl() async {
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
        } catch (e) {
          debugPrint('TransferCubit: startReceiver identity error: $e');
        }
      }
      if (isClosed || myRxToken != _receiverSessionSeq) return;

      _safeEmit(state.copyWith(isReceiving: true));
      discoveryService.triggerBroadcast();
      if (!state.isTransferring) {
        await _startForegroundService(
          AppConstants.appName,
          'Waiting for incoming files...',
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

  Future<void> _resolveAuthImpl(
    bool accept, {
    bool trustPeer = false,
    bool replaceSameNamePeers = false,
  }) async {
    final ar = state.authRequest;
    final pendingReq =
        _pendingAuthV2Request ??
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
        platform:
            _peerRegistry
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
    _safeEmit(state.copyWith(clearAuthRequest: true));
  }

  void _resolveNotificationWarningImpl(bool proceed) {
    if (_notifCompleter != null && !_notifCompleter!.isCompleted) {
      _notifCompleter!.complete(proceed);
    }
    _safeEmit(state.copyWith(clearFeedback: true));
  }

  void _cancelReceivingImpl({String? reason}) {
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
          status: reason ?? 'Transfer Cancelled',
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
}
