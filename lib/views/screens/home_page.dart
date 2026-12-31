import 'dart:async';
import 'dart:io';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_ui/material_ui.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/app_colors.dart';
import '../../core/app_constants.dart';
import '../../core/responsive_utils.dart';
import '../../cubits/transfer_cubit.dart';
import '../../cubits/transfer_state.dart';
import '../../platform/android_permission_coordinator.dart';
import '../../services/update_service.dart';
import '../widgets/common/animated_background.dart';
import '../widgets/common/custom_snackbar.dart';
import '../widgets/dashboard/unified_dashboard.dart';
import '../widgets/dialogs/auth_dialog.dart';
import '../widgets/dialogs/update_dialog.dart';
import '../widgets/home/discovery_status_banner.dart';
import '../widgets/home/home_app_bar.dart';
import '../widgets/home/home_loading_overlay.dart';
import '../widgets/transfer/transfer_progress_view.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  DialogRoute<bool>? _authDialogRoute;
  AuthRequest? _activeAuthRequest;
  DateTime? _lastWindowsResumeRefresh;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_checkForUpdates());
      if (Platform.isWindows) {
        _lastWindowsResumeRefresh = DateTime.now();
      }
      final cubit = context.read<TransferCubit>();
      cubit.refreshCapabilities();
      if (Platform.isAndroid) {
        unawaited(
          StartupPermissionCoordinator.requestOnceAfterFirstFrame().then((_) {
            if (mounted && !cubit.isClosed) {
              cubit.refreshCapabilities();
            }
          }),
        );
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      if (Platform.isWindows) {
        final now = DateTime.now();
        final prev = _lastWindowsResumeRefresh;
        if (prev != null &&
            now.difference(prev) < const Duration(seconds: 5)) {
          return;
        }
        _lastWindowsResumeRefresh = now;
      }
      context.read<TransferCubit>().refreshCapabilities();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _authDialogRoute = null;
    _activeAuthRequest = null;
    super.dispose();
  }

  Future<void> _checkForUpdates() async {
    final release = await UpdateService.checkForRelease();
    if (release == null || !mounted) return;
    final bool isDesktopOS =
        Platform.isWindows || Platform.isMacOS || Platform.isLinux;
    await UpdateDialog.show(context, release: release, isDesktop: isDesktopOS);
  }

  void _handleFeedbackAndDialogs(BuildContext context, TransferState state) {
    final cubit = context.read<TransferCubit>();

    if (state.errorMessage != null) {
      CustomSnackBar.show(
        context,
        message: state.errorMessage!,
        duration: const Duration(seconds: 4),
      );
      cubit.clearFeedback();
    }

    if (state.showBatteryOptimizationSnackBar) {
      CustomSnackBar.show(
        context,
        message: 'Disable battery limits for speed & stable transfers.',
        duration: const Duration(seconds: 3),
        action: SnackBarAction(
          label: 'DISABLE',
          textColor: AppColors.primaryLight,
          onPressed: () => Permission.ignoreBatteryOptimizations.request(),
        ),
      );
      cubit.clearFeedback();
    }

    if (state.showStorageSettingsDialog) {
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => AlertDialog(
          scrollable: true,
          backgroundColor: AppColors.dialogBackground,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
          content: const Text(
            AppConstants.storagePermissionRequired,
            style: TextStyle(color: AppColors.textPrimary),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text(
                AppConstants.cancel,
                style: TextStyle(color: AppColors.textMuted),
              ),
            ),
            TextButton(
              onPressed: () {
                openAppSettings();
                Navigator.pop(dialogContext);
              },
              child: const Text(
                AppConstants.openSettings,
                style: TextStyle(color: AppColors.primary),
              ),
            ),
          ],
        ),
      );
      cubit.clearFeedback();
    }

    if (state.showNotificationWarningDialog) {
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => PopScope<bool>(
          canPop: true,
          onPopInvokedWithResult: (didPop, result) {
            if (didPop) {
              cubit.resolveNotificationWarning(result ?? false);
            }
          },
          child: AlertDialog(
            scrollable: true,
            backgroundColor: AppColors.dialogBackground,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            content: const Text(
              AppConstants.notificationPermissionWarning,
              style: TextStyle(color: AppColors.textPrimary),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: const Text(
                  AppConstants.proceedAnyway,
                  style: TextStyle(color: AppColors.textMuted),
                ),
              ),
              TextButton(
                onPressed: () {
                  openAppSettings();
                  Navigator.pop(dialogContext, false);
                },
                child: const Text(
                  AppConstants.openSettings,
                  style: TextStyle(color: AppColors.primary),
                ),
              ),
            ],
          ),
        ),
      );
      cubit.clearFeedback();
    }

    _syncAuthDialogRoute(context, cubit, state.authRequest);
  }

  void _syncAuthDialogRoute(
    BuildContext context,
    TransferCubit cubit,
    AuthRequest? req,
  ) {
    if (req == null && _activeAuthRequest != null) {
      final route = _authDialogRoute;
      _authDialogRoute = null;
      _activeAuthRequest = null;
      if (route != null && route.isActive && mounted) {
        Navigator.of(context, rootNavigator: true).removeRoute(route);
      }
      return;
    }

    if (req != null && !identical(_activeAuthRequest, req)) {
      final previousRoute = _authDialogRoute;
      if (previousRoute != null && previousRoute.isActive && mounted) {
        Navigator.of(context, rootNavigator: true).removeRoute(previousRoute);
      }
      bool trustPeer = false;
      bool replaceSameNamePeers = req.hasSameNameTrustedPeer;
      final route = createAuthDialogRoute(
        context: context,
        senderIp: req.senderIp,
        senderName: req.senderName,
        fileCount: req.fileCount,
        formattedSize: req.formattedSize,
        isTls: req.isTls,
        isFingerprintMismatch: req.isFingerprintMismatch,
        canTrustPeer:
            req.senderPeerId != null &&
            req.senderFingerprint != null &&
            !req.isFingerprintMismatch,
        hasSameNameTrustedPeer: req.hasSameNameTrustedPeer,
        onTrustChanged: (value) => trustPeer = value,
        onReplaceSameNameChanged: (value) => replaceSameNamePeers = value,
      );
      _activeAuthRequest = req;
      _authDialogRoute = route;
      Navigator.of(context, rootNavigator: true).push<bool>(route).then((
        accepted,
      ) {
        if (identical(_activeAuthRequest, req)) {
          _activeAuthRequest = null;
          _authDialogRoute = null;
          if (mounted) {
            cubit.resolveAuth(
              accepted ?? false,
              trustPeer: trustPeer,
              replaceSameNamePeers: trustPeer && replaceSameNamePeers,
            );
          }
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final bool isDesktopOS =
        Platform.isWindows || Platform.isLinux || Platform.isMacOS;

    final Widget scaffold = Scaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: Colors.transparent,
      appBar: buildHomeAppBar(context),
      body: Stack(
        children: [
          Container(color: AppColors.background),
          const RepaintBoundary(child: AnimatedBackground()),
          SafeArea(
            child: Column(
              children: [
                DiscoveryStatusBanner(
                  discoveryService: context.read<TransferCubit>().discovery,
                ),
                Expanded(
                  child: BlocSelector<
                    TransferCubit,
                    TransferState,
                    ({
                      bool showProgressView,
                      String? receiveFolder,
                      bool isAddingFiles,
                    })
                  >(
                    selector: (state) => (
                      showProgressView: state.showProgressView,
                      receiveFolder: state.receiveFolder,
                      isAddingFiles: state.isAddingFiles,
                    ),
                    builder: (context, viewState) {
                      return LayoutBuilder(
                        builder: (context, constraints) {
                          final double desktopScale = isDesktopOS
                              ? context.desktopScale
                              : 1.0;
                          final double maxDashWidth = 500.0 * desktopScale;

                          return Align(
                            alignment: Alignment.center,
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: maxDashWidth,
                              ),
                              child: SingleChildScrollView(
                                key: isDesktopOS
                                    ? ValueKey(
                                        'desktop_scroll_${viewState.showProgressView}_${viewState.receiveFolder ?? ""}_${viewState.isAddingFiles}',
                                      )
                                    : null,
                                physics: isDesktopOS
                                    ? const ClampingScrollPhysics()
                                    : const BouncingScrollPhysics(),
                                padding: isDesktopOS
                                    ? EdgeInsets.fromLTRB(
                                        20.0,
                                        20.0,
                                        20.0,
                                        constraints.maxWidth < 640
                                            ? 120.0
                                            : 20.0,
                                      )
                                    : EdgeInsets.fromLTRB(
                                        20.w,
                                        10.w,
                                        20.w,
                                        20.w,
                                      ),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    AnimatedSwitcher(
                                      duration: const Duration(
                                        milliseconds: 300,
                                      ),
                                      switchInCurve: Curves.easeInOutCubic,
                                      switchOutCurve: Curves.easeInOutCubic,
                                      child: viewState.showProgressView
                                          ? _animatedEntry(
                                              key: const ValueKey(
                                                'progress_view',
                                              ),
                                              child: TransferProgressView(
                                                isDesktop: isDesktopOS,
                                              ),
                                            )
                                          : _animatedEntry(
                                              key: const ValueKey(
                                                'unified_dashboard',
                                              ),
                                              child: UnifiedDashboard(
                                                isDesktop: isDesktopOS,
                                              ),
                                            ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          );
                        },
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          const HomeLoadingOverlay(),
        ],
      ),
      floatingActionButton: isDesktopOS
          ? const HomeDesktopQuickActions()
          : null,
    );

    return GestureDetector(
      onTap: () => FocusScope.of(context).unfocus(),
      child: BlocListener<TransferCubit, TransferState>(
        listenWhen: (previous, current) =>
            previous.authRequest != current.authRequest ||
            (previous.errorMessage != current.errorMessage &&
                current.errorMessage != null) ||
            (previous.showStorageSettingsDialog !=
                    current.showStorageSettingsDialog &&
                current.showStorageSettingsDialog) ||
            (previous.showNotificationWarningDialog !=
                    current.showNotificationWarningDialog &&
                current.showNotificationWarningDialog) ||
            (previous.showBatteryOptimizationSnackBar !=
                    current.showBatteryOptimizationSnackBar &&
                current.showBatteryOptimizationSnackBar),
        listener: _handleFeedbackAndDialogs,
        child: BlocSelector<
          TransferCubit,
          TransferState,
          ({bool showProgressView, bool isTransferring, bool isReceivingActive})
        >(
          selector: (state) => (
            showProgressView: state.showProgressView,
            isTransferring: state.isTransferring,
            isReceivingActive: state.isReceivingActive,
          ),
          builder: (context, popState) {
            return PopScope(
              canPop:
                  !popState.showProgressView ||
                  popState.isTransferring ||
                  popState.isReceivingActive,
              onPopInvokedWithResult: (didPop, result) {
                if (didPop) return;
                if (popState.showProgressView &&
                    !popState.isTransferring &&
                    !popState.isReceivingActive) {
                  context.read<TransferCubit>().dismissProgress();
                }
              },
              child: scaffold,
            );
          },
        ),
      ),
    );
  }

  Widget _animatedEntry({Key? key, required Widget child}) {
    return TweenAnimationBuilder<double>(
      key: key,
      tween: Tween(begin: 0.0, end: 1.0),
      duration: const Duration(milliseconds: 500),
      curve: Curves.easeOutCubic,
      builder: (context, value, child) {
        return Opacity(
          opacity: value,
          child: Transform.translate(
            offset: Offset(0, 20 * (1 - value)),
            child: child,
          ),
        );
      },
      child: child,
    );
  }
}
