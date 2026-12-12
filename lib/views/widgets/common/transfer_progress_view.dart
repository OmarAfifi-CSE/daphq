import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../../cubits/transfer_cubit.dart';
import '../../../cubits/transfer_state.dart';
import '../../../core/app_colors.dart';
import '../../../core/responsive_utils.dart';
import '../../../models/transfer_model.dart';
import 'animated_press_button.dart';
import 'custom_snackbar.dart';
import 'direct_transfer_tip_dialog.dart';

class TransferProgressView extends StatefulWidget {
  final bool isDesktop;

  const TransferProgressView({super.key, this.isDesktop = false});

  @override
  State<TransferProgressView> createState() => _TransferProgressViewState();
}

class _TransferProgressViewState extends State<TransferProgressView> {
  int _slowCount = 0;
  int _fastCount = 0;
  bool _showSlowSpeedBanner = false;

  bool _isDirect5gRoute(String? routeLabel) {
    if (routeLabel == null) return false;
    final lower = routeLabel.toLowerCase();
    return (lower.contains('direct 5ghz') || lower.contains('direct hotspot')) &&
        !lower.contains('fallback');
  }

  bool _isDirectRoute(String? routeLabel) {
    if (routeLabel == null) return false;
    final lower = routeLabel.toLowerCase();
    return lower.contains('direct') && !lower.contains('fallback');
  }

  ({bool isDone, bool isFailed}) _classifyTransferStatus(
    TransferModel model,
    TransferState state,
  ) {
    switch (model.phase) {
      case TransferPhase.done:
        return (isDone: true, isFailed: false);
      case TransferPhase.failed:
      case TransferPhase.cancelled:
        return (isDone: false, isFailed: true);
      case TransferPhase.analyzing:
      case TransferPhase.waitingAuth:
      case TransferPhase.receiving:
      case TransferPhase.sending:
      case TransferPhase.finalizing:
        return (
          isDone: false,
          isFailed: !(state.isTransferring || state.isReceivingActive),
        );
      case TransferPhase.idle:
        final status = model.status.toLowerCase();
        final bool isDone =
            status.contains("complete") || status.contains("success");
        final bool isFailed =
            (!(state.isTransferring || state.isReceivingActive) && !isDone) ||
            status.contains("error") ||
            status.contains("failed") ||
            status.contains("cancelled") ||
            status.contains("rejected") ||
            status.contains("stopped") ||
            status.contains("timeout") ||
            status.contains("refused") ||
            status.contains("not found") ||
            status.contains("unreachable");
        return (isDone: isDone, isFailed: isFailed);
    }
  }

  Widget _buildButtonLabel({
    required IconData icon,
    required Color iconColor,
    required String label,
    required TextStyle labelStyle,
    required double iconSize,
    required double spacing,
  }) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: iconColor, size: iconSize),
        SizedBox(width: spacing),
        Flexible(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(label, maxLines: 1, style: labelStyle),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final scale = widget.isDesktop ? context.desktopScale : 1.0;
    final isDesktop = widget.isDesktop;

    return BlocListener<TransferCubit, TransferState>(
      listenWhen: (previous, current) {
        return previous.model.speed != current.model.speed ||
            previous.model.transferred != current.model.transferred ||
            previous.model.progress != current.model.progress ||
            previous.model.phase != current.model.phase ||
            previous.model.routeLabel != current.model.routeLabel ||
            previous.isTransferring != current.isTransferring ||
            previous.isReceivingActive != current.isReceivingActive;
      },
      listener: (context, state) {
        final model = state.model;
        final (:isDone, :isFailed) = _classifyTransferStatus(model, state);

        final bool isTransferringBytes =
            (state.isTransferring || state.isReceivingActive) &&
            !isDone &&
            !isFailed &&
            (model.phase == TransferPhase.sending ||
                model.phase == TransferPhase.receiving) &&
            model.transferred > 0;

        if (!isTransferringBytes || _isDirect5gRoute(model.routeLabel)) {
          if (_showSlowSpeedBanner) {
            setState(() {
              _showSlowSpeedBanner = false;
            });
          }
          _slowCount = 0;
          _fastCount = 0;
          return;
        }

        // Monitor speed for sustained 3 seconds (6 frames of 500ms)
        if (model.speed < 2.0) {
          _fastCount = 0;
          _slowCount++;
          if (_slowCount >= 6) {
            if (!_showSlowSpeedBanner) {
              setState(() {
                _showSlowSpeedBanner = true;
              });
            }
          }
        } else {
          _slowCount = 0;
          _fastCount++;
          if (_fastCount >= 6) {
            if (_showSlowSpeedBanner) {
              setState(() {
                _showSlowSpeedBanner = false;
              });
            }
          }
        }
      },
      child: BlocBuilder<TransferCubit, TransferState>(
        buildWhen: (previous, current) {
          final p = previous.model;
          final c = current.model;
          return p.progress != c.progress ||
              p.speed != c.speed ||
              p.status != c.status ||
              p.phase != c.phase ||
              p.avgSpeed != c.avgSpeed ||
              p.totalTime != c.totalTime ||
              p.transferred != c.transferred ||
              p.totalSize != c.totalSize ||
              p.fileName != c.fileName ||
              p.analyzeCount != c.analyzeCount ||
              p.routeLabel != c.routeLabel ||
              previous.isTransferring != current.isTransferring ||
              previous.isReceiving != current.isReceiving ||
              previous.isReceivingActive != current.isReceivingActive ||
              previous.isDirectLinkConnecting !=
                  current.isDirectLinkConnecting ||
              previous.directLinkStatus != current.directLinkStatus ||
              previous.isLastTransferIncoming !=
                  current.isLastTransferIncoming ||
              previous.canRetryLastSend != current.canRetryLastSend ||
              previous.showProgressView != current.showProgressView;
        },
        builder: (context, state) {
          final model = state.model;
          final bool hasProgress =
              model.totalSize > 0 ||
              model.progress > 0 ||
              model.analyzeCount != null;
          final (:isDone, :isFailed) = _classifyTransferStatus(model, state);

          return AnimatedSize(
            duration: const Duration(milliseconds: 350),
            alignment: Alignment.topCenter,
            child: Container(
              padding: EdgeInsets.all(22.0.rw(isDesktop, desktopScale: scale)),
              decoration: BoxDecoration(
                color: AppColors.cardOverlay,
                borderRadius: BorderRadius.circular(
                  22.0.rr(isDesktop, desktopScale: scale),
                ),
                border: Border.all(color: AppColors.cardBorder),
                boxShadow: [
                  BoxShadow(
                    color: AppColors.primary.withAlpha(isDone ? 15 : 8),
                    blurRadius: 30,
                    offset: const Offset(0, 10),
                  ),
                ],
              ),
              child: Column(
                children: [
                  // 1. Status Header
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final double headerWidth = constraints.maxWidth.isFinite
                          ? constraints.maxWidth
                          : MediaQuery.sizeOf(context).width;
                      final bool showDirectSetupStatus =
                          !isDone &&
                          !isFailed &&
                          state.isDirectLinkConnecting &&
                          state.directLinkStatus != null &&
                          state.directLinkStatus!.trim().isNotEmpty &&
                          (model.phase == TransferPhase.idle ||
                              (model.phase == TransferPhase.analyzing &&
                                  model.analyzeCount == null) ||
                              (model.phase == TransferPhase.waitingAuth &&
                                  !model.status.contains(' to accept')));
                      final String displayStatus = showDirectSetupStatus
                          ? state.directLinkStatus!
                          : (model.status.isEmpty
                                ? "Ready & Waiting"
                                : model.status);
                      return Container(
                        width: headerWidth,
                        alignment: Alignment.center,
                        child: Text(
                          displayStatus,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: _getStatusColor(
                              isDone: isDone,
                              isFailed: isFailed,
                            ),
                            fontSize: 18.0.rx(isDesktop, desktopScale: scale),
                            fontWeight: FontWeight.w700,
                            letterSpacing: 0.3,
                          ),
                        ),
                      );
                    },
                  ),
                  SizedBox(height: 10.0.rh(isDesktop, desktopScale: scale)),

                  if (!isFailed &&
                      model.routeLabel != null &&
                      model.routeLabel!.trim().isNotEmpty) ...[
                    Builder(
                      builder: (context) {
                        final bool isDirect = _isDirectRoute(
                          model.routeLabel,
                        );
                        final Color accent = isDirect
                            ? AppColors.success
                            : AppColors.primaryLight;
                        return Container(
                          padding: EdgeInsets.symmetric(
                            horizontal: 10.0.rw(isDesktop, desktopScale: scale),
                            vertical: 4.0.rh(isDesktop, desktopScale: scale),
                          ),
                          decoration: BoxDecoration(
                            color: accent.withAlpha(20),
                            borderRadius: BorderRadius.circular(
                              20.0.rr(isDesktop, desktopScale: scale),
                            ),
                            border: Border.all(color: accent.withAlpha(75)),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                isDirect
                                    ? Icons.bolt_rounded
                                    : Icons.wifi_rounded,
                                size: 13.0.rx(isDesktop, desktopScale: scale),
                                color: accent,
                              ),
                              SizedBox(
                                width: 5.0.rw(isDesktop, desktopScale: scale),
                              ),
                              Flexible(
                                child: Text(
                                  model.routeLabel!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: accent,
                                    fontSize: 11.0.rx(
                                      isDesktop,
                                      desktopScale: scale,
                                    ),
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                    SizedBox(height: 10.0.rh(isDesktop, desktopScale: scale)),
                  ],

                  // 2. Speed Display — or File Count during analyze phase
                  if (model.analyzeCount != null)
                    TweenAnimationBuilder<double>(
                      tween: Tween<double>(begin: 0, end: 1),
                      duration: const Duration(milliseconds: 800),
                      curve: Curves.easeInOut,
                      builder: (context, value, _) {
                        final label = model.analyzeCount! == 0
                            ? "..."
                            : "${_formatCount(model.analyzeCount!)} files";
                        return FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            label,
                            maxLines: 1,
                            style: TextStyle(
                              color: AppColors.textPrimary.withAlpha(
                                (180 + (75 * value)).toInt(),
                              ),
                              fontSize: 38.0.rx(isDesktop, desktopScale: scale),
                              fontWeight: FontWeight.bold,
                              shadows: [
                                Shadow(
                                  color: AppColors.primary.withAlpha(120),
                                  blurRadius: 20,
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    )
                  else
                    _SpeedDisplay(speed: model.speed, isDesktop: isDesktop),

                  // 3. Avg Speed & Time Info / Estimated Time
                  if (model.avgSpeed != null || model.totalTime != null)
                    Padding(
                      padding: EdgeInsets.only(
                        top: 5.0.rh(isDesktop, desktopScale: scale),
                      ),
                      child: Text(
                        "${model.avgSpeed != null ? "Avg: ${model.avgSpeed} MB/s" : ""}${model.avgSpeed != null && model.totalTime != null ? " | " : ""}${_formatCompletedTime(model.totalTime)}",
                        style: TextStyle(
                          color: AppColors.success.withAlpha(200),
                          fontSize: 15.0.rx(isDesktop, desktopScale: scale),
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    )
                  else if (hasProgress &&
                      !isDone &&
                      !isFailed &&
                      model.speed > 0)
                    Padding(
                      padding: EdgeInsets.only(
                        top: 5.0.rh(isDesktop, desktopScale: scale),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.timer_outlined,
                            color: AppColors.primaryLight,
                            size: 16.0.rx(isDesktop, desktopScale: scale),
                          ),
                          SizedBox(
                            width: 6.0.rw(isDesktop, desktopScale: scale),
                          ),
                          Flexible(
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                "Est. time: ${_formatEstimatedTime((model.totalSize - model.transferred) / model.speed)}",
                                maxLines: 1,
                                style: TextStyle(
                                  color: AppColors.primaryLight,
                                  fontSize: 15.0.rx(
                                    isDesktop,
                                    desktopScale: scale,
                                  ),
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),

                  model.analyzeCount != null || hasProgress
                      ? SizedBox(
                          height: 15.0.rh(isDesktop, desktopScale: scale),
                        )
                      : SizedBox(
                          height: 20.0.rh(isDesktop, desktopScale: scale),
                        ),

                  // 4. Compact Progress Section
                  if (hasProgress) ...[
                    // File Name
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        model.fileName.isEmpty
                            ? "Preparing transfer..."
                            : model.fileName,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontSize: 14.0.rx(isDesktop, desktopScale: scale),
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                    SizedBox(height: 8.0.rh(isDesktop, desktopScale: scale)),

                    // The Progress Bar
                    if (model.analyzeCount != null)
                      _AnalyzePulseBar(isDesktop: isDesktop)
                    else
                      _GlowingProgressBar(
                        progress: model.progress,
                        isDesktop: isDesktop,
                        isDone: isDone,
                        isFailed: isFailed,
                      ),
                    SizedBox(height: 8.0.rh(isDesktop, desktopScale: scale)),

                    // Progress Stats
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(
                              isDone
                                  ? "Transfer Complete"
                                  : (isFailed
                                        ? ((model.phase ==
                                                      TransferPhase.cancelled ||
                                                  model.status
                                                      .toLowerCase()
                                                      .contains('cancel'))
                                              ? "Transfer Cancelled"
                                              : "Transfer Failed")
                                        : "${(model.progress * 100).toInt()}% complete"),
                              maxLines: 1,
                              style: TextStyle(
                                color: isDone
                                    ? AppColors.success
                                    : (isFailed
                                          ? AppColors.danger
                                          : AppColors.primaryLight),
                                fontSize: 12.0.rx(
                                  isDesktop,
                                  desktopScale: scale,
                                ),
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                        SizedBox(width: 8.0.rw(isDesktop, desktopScale: scale)),
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerRight,
                            child: Text(
                              "${_formatSize(model.transferred)}${model.totalSize > 0 ? " / ${_formatSize(model.totalSize)}" : ""}",
                              maxLines: 1,
                              style: TextStyle(
                                color: AppColors.textMuted,
                                fontSize: 12.0.rx(
                                  isDesktop,
                                  desktopScale: scale,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],

                  // Smart Connection Quality / Speed Alert Banner
                  if (_showSlowSpeedBanner &&
                      !_isDirect5gRoute(model.routeLabel)) ...[
                      SizedBox(height: 12.0.rh(isDesktop, desktopScale: scale)),
                      Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: () => DirectTransferTipDialog.show(
                            context,
                            isDesktop: isDesktop,
                          ),
                          borderRadius: BorderRadius.circular(
                            12.rr(isDesktop, desktopScale: scale),
                          ),
                          child: Container(
                            padding: EdgeInsets.symmetric(
                              horizontal: 12.0.rw(
                                isDesktop,
                                desktopScale: scale,
                              ),
                              vertical: 10.0.rh(isDesktop, desktopScale: scale),
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.primary.withAlpha(12),
                              borderRadius: BorderRadius.circular(
                                12.rr(isDesktop, desktopScale: scale),
                              ),
                              border: Border.all(
                                color: AppColors.primary.withAlpha(25),
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  Icons.bolt_rounded,
                                  color: AppColors.primaryLight,
                                  size: 18.0.rx(isDesktop, desktopScale: scale),
                                ),
                                SizedBox(
                                  width: 8.0.rw(isDesktop, desktopScale: scale),
                                ),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        "Slow speed? Get 10x faster speed now!",
                                        style: TextStyle(
                                          color: AppColors.textPrimary,
                                          fontSize: 12.0.rx(
                                            isDesktop,
                                            desktopScale: scale,
                                          ),
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                      SizedBox(
                                        height: 2.0.rh(
                                          isDesktop,
                                          desktopScale: scale,
                                        ),
                                      ),
                                      Text(
                                        "Tap to learn how to bypass router throttling.",
                                        style: TextStyle(
                                          color: AppColors.textSecondary,
                                          fontSize: 10.5.rx(
                                            isDesktop,
                                            desktopScale: scale,
                                          ),
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                Icon(
                                  Icons.keyboard_arrow_right_rounded,
                                  color: AppColors.primaryLight,
                                  size: 18.0.rx(isDesktop, desktopScale: scale),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],

                    // Action Buttons
                    SizedBox(height: 18.0.rh(isDesktop, desktopScale: scale)),
                    (isDone || isFailed)
                        ? (isDesktop
                              ? Row(
                                  children: [
                                    if (state.isLastTransferIncoming &&
                                        isDone) ...[
                                      Expanded(
                                        child: AnimatedPressButton(
                                          isDesktop: isDesktop,
                                          onPressed: () => context
                                              .read<TransferCubit>()
                                              .openReceivedFolder(),
                                          gradientColors: const [
                                            AppColors.primary,
                                            AppColors.primaryLight,
                                          ],
                                          child: _buildButtonLabel(
                                            icon: Icons.folder_open_rounded,
                                            iconColor: Colors.white,
                                            label: "Open Folder",
                                            labelStyle: TextStyle(
                                              color: Colors.white,
                                              fontSize: 13.0.rx(
                                                isDesktop,
                                                desktopScale: scale,
                                              ),
                                              fontWeight: FontWeight.bold,
                                            ),
                                            iconSize: 18.0.rx(
                                              isDesktop,
                                              desktopScale: scale,
                                            ),
                                            spacing: 6.rw(
                                              isDesktop,
                                              desktopScale: scale,
                                            ),
                                          ),
                                        ),
                                      ),
                                      SizedBox(
                                        width: 10.rw(
                                          isDesktop,
                                          desktopScale: scale,
                                        ),
                                      ),
                                    ],
                                    if (isFailed &&
                                        !state.isLastTransferIncoming &&
                                        state.canRetryLastSend) ...[
                                      Expanded(
                                        child: AnimatedPressButton(
                                          isDesktop: isDesktop,
                                          onPressed: () => context
                                              .read<TransferCubit>()
                                              .retryLastSend(),
                                          gradientColors: const [
                                            AppColors.primary,
                                            AppColors.primaryLight,
                                          ],
                                          child: _buildButtonLabel(
                                            icon: Icons.refresh_rounded,
                                            iconColor: Colors.white,
                                            label: "Retry",
                                            labelStyle: TextStyle(
                                              color: Colors.white,
                                              fontSize: 13.0.rx(
                                                isDesktop,
                                                desktopScale: scale,
                                              ),
                                              fontWeight: FontWeight.bold,
                                            ),
                                            iconSize: 18.0.rx(
                                              isDesktop,
                                              desktopScale: scale,
                                            ),
                                            spacing: 6.rw(
                                              isDesktop,
                                              desktopScale: scale,
                                            ),
                                          ),
                                        ),
                                      ),
                                      SizedBox(
                                        width: 10.rw(
                                          isDesktop,
                                          desktopScale: scale,
                                        ),
                                      ),
                                    ],
                                    Expanded(
                                      child: AnimatedPressButton(
                                        isDesktop: isDesktop,
                                        onPressed: () => context
                                            .read<TransferCubit>()
                                            .dismissProgress(),
                                        gradientColors: isDone
                                            ? const [
                                                AppColors.success,
                                                AppColors.successLight,
                                              ]
                                            : [
                                                Colors.white.withAlpha(15),
                                                Colors.white.withAlpha(8),
                                              ],
                                        child: _buildButtonLabel(
                                          icon:
                                              Icons.check_circle_outline_rounded,
                                          iconColor: isDone
                                              ? Colors.black87
                                              : AppColors.textSecondary,
                                          label: isDone ? "Done" : "Dismiss",
                                          labelStyle: TextStyle(
                                            color: isDone
                                                ? Colors.black87
                                                : AppColors.textPrimary,
                                            fontSize: 13.0.rx(
                                              isDesktop,
                                              desktopScale: scale,
                                            ),
                                            fontWeight: FontWeight.bold,
                                          ),
                                          iconSize: 18.0.rx(
                                            isDesktop,
                                            desktopScale: scale,
                                          ),
                                          spacing: 6.rw(
                                            isDesktop,
                                            desktopScale: scale,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                )
                              : Column(
                                  children: [
                                    if (state.isLastTransferIncoming &&
                                        isDone) ...[
                                      AnimatedPressButton(
                                        isDesktop: isDesktop,
                                        onPressed: () => context
                                            .read<TransferCubit>()
                                            .openReceivedFolder(),
                                        gradientColors: const [
                                          AppColors.primary,
                                          AppColors.primaryLight,
                                        ],
                                        child: _buildButtonLabel(
                                          icon: Icons.folder_open_rounded,
                                          iconColor: Colors.white,
                                          label: "Open Folder",
                                          labelStyle: TextStyle(
                                            color: Colors.white,
                                            fontSize: 13.0.rx(
                                              isDesktop,
                                              desktopScale: scale,
                                            ),
                                            fontWeight: FontWeight.bold,
                                          ),
                                          iconSize: 18.0.rx(
                                            isDesktop,
                                            desktopScale: scale,
                                          ),
                                          spacing: 6.rw(
                                            isDesktop,
                                            desktopScale: scale,
                                          ),
                                        ),
                                      ),
                                      SizedBox(
                                        height: 10.rh(
                                          isDesktop,
                                          desktopScale: scale,
                                        ),
                                      ),
                                    ],
                                    if (isFailed &&
                                        !state.isLastTransferIncoming &&
                                        state.canRetryLastSend) ...[
                                      AnimatedPressButton(
                                        isDesktop: isDesktop,
                                        onPressed: () => context
                                            .read<TransferCubit>()
                                            .retryLastSend(),
                                        gradientColors: const [
                                          AppColors.primary,
                                          AppColors.primaryLight,
                                        ],
                                        child: _buildButtonLabel(
                                          icon: Icons.refresh_rounded,
                                          iconColor: Colors.white,
                                          label: "Retry",
                                          labelStyle: TextStyle(
                                            color: Colors.white,
                                            fontSize: 13.0.rx(
                                              isDesktop,
                                              desktopScale: scale,
                                            ),
                                            fontWeight: FontWeight.bold,
                                          ),
                                          iconSize: 18.0.rx(
                                            isDesktop,
                                            desktopScale: scale,
                                          ),
                                          spacing: 6.rw(
                                            isDesktop,
                                            desktopScale: scale,
                                          ),
                                        ),
                                      ),
                                      SizedBox(
                                        height: 10.rh(
                                          isDesktop,
                                          desktopScale: scale,
                                        ),
                                      ),
                                    ],
                                    AnimatedPressButton(
                                      isDesktop: isDesktop,
                                      onPressed: () => context
                                          .read<TransferCubit>()
                                          .dismissProgress(),
                                      gradientColors: isDone
                                          ? const [
                                              AppColors.success,
                                              AppColors.successLight,
                                            ]
                                          : [
                                              Colors.white.withAlpha(15),
                                              Colors.white.withAlpha(8),
                                            ],
                                      child: _buildButtonLabel(
                                        icon:
                                            Icons.check_circle_outline_rounded,
                                        iconColor: isDone
                                            ? Colors.black87
                                            : AppColors.textSecondary,
                                        label: isDone ? "Done" : "Dismiss",
                                        labelStyle: TextStyle(
                                          color: isDone
                                              ? Colors.black87
                                              : AppColors.textPrimary,
                                          fontSize: 13.0.rx(
                                            isDesktop,
                                            desktopScale: scale,
                                          ),
                                          fontWeight: FontWeight.bold,
                                        ),
                                        iconSize: 18.0.rx(
                                          isDesktop,
                                          desktopScale: scale,
                                        ),
                                        spacing: 6.rw(
                                          isDesktop,
                                          desktopScale: scale,
                                        ),
                                      ),
                                    ),
                                  ],
                                ))
                        : ((state.isTransferring || state.isReceivingActive)
                              ? AnimatedPressButton(
                                  isDesktop: isDesktop,
                                  onPressed: () {
                                    CustomSnackBar.hide();
                                    if (state.isTransferring) {
                                      context
                                          .read<TransferCubit>()
                                          .cancelSending();
                                    } else {
                                      context
                                          .read<TransferCubit>()
                                          .cancelReceiving();
                                    }
                                  },
                                  gradientColors: const [
                                    AppColors.danger,
                                    AppColors.dangerLight,
                                  ],
                                  child: _buildButtonLabel(
                                    icon: Icons.cancel_rounded,
                                    iconColor: Colors.white,
                                    label: state.isTransferring
                                        ? "Cancel Transfer"
                                        : "Cancel Receiving",
                                    labelStyle: TextStyle(
                                      color: Colors.white,
                                      fontSize: 14.0.rx(
                                        isDesktop,
                                        desktopScale: scale,
                                      ),
                                      fontWeight: FontWeight.bold,
                                    ),
                                    iconSize: 18.0.rx(
                                      isDesktop,
                                      desktopScale: scale,
                                    ),
                                    spacing: 8.rw(
                                      isDesktop,
                                      desktopScale: scale,
                                    ),
                                  ),
                                )
                              : const SizedBox.shrink()),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  String _formatCount(int count) {
    if (count >= 1000000) return "${(count / 1000000).toStringAsFixed(1)}M";
    if (count >= 1000) return "${(count / 1000).toStringAsFixed(1)}K";
    return count.toString();
  }

  Color _getStatusColor({required bool isDone, required bool isFailed}) {
    if (isDone) return AppColors.success;
    if (isFailed) return AppColors.danger;
    return AppColors.primary;
  }

  String _formatSize(double mb) {
    if (mb >= 1024) {
      return "${(mb / 1024).toStringAsFixed(2)} GB";
    }
    return "${mb.toStringAsFixed(1)} MB";
  }

  String _formatCompletedTime(String? totalTimeStr) {
    if (totalTimeStr == null) return "";
    double? seconds = double.tryParse(totalTimeStr);
    if (seconds == null) return "Time: ${totalTimeStr}s";

    if (seconds >= 60) {
      int minutes = (seconds / 60).floor();
      int remainingSeconds = (seconds % 60).toInt();
      return "Time: ${minutes}m ${remainingSeconds}s";
    }
    return "Time: ${seconds.toStringAsFixed(1)}s";
  }

  String _formatEstimatedTime(double secondsRemaining) {
    if (secondsRemaining.isInfinite ||
        secondsRemaining.isNaN ||
        secondsRemaining < 0) {
      return "Calculating...";
    }
    if (secondsRemaining < 60) {
      return "${secondsRemaining.toInt()}s";
    } else if (secondsRemaining < 3600) {
      final int minutes = (secondsRemaining / 60).toInt();
      final int seconds = (secondsRemaining % 60).toInt();
      return "${minutes}m ${seconds}s";
    } else {
      final int hours = (secondsRemaining / 3600).toInt();
      final int minutes = ((secondsRemaining % 3600) / 60).toInt();
      return "${hours}h ${minutes}m";
    }
  }
}

/// Speed display with text glow that intensifies with higher speed.
class _SpeedDisplay extends StatelessWidget {
  final double speed;
  final bool isDesktop;

  const _SpeedDisplay({required this.speed, required this.isDesktop});

  @override
  Widget build(BuildContext context) {
    final scale = isDesktop ? context.desktopScale : 1.0;
    return TweenAnimationBuilder<double>(
      tween: Tween<double>(begin: 0, end: speed),
      duration: const Duration(milliseconds: 500),
      curve: Curves.easeOutCubic,
      builder: (context, value, child) {
        final glowIntensity = (value * 3).clamp(0.0, 200.0).toInt();
        return FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            "${value.toStringAsFixed(1)} MB/s",
            maxLines: 1,
            style: TextStyle(
              color: AppColors.textPrimary,
              fontSize: 38.0.rx(isDesktop, desktopScale: scale),
              fontWeight: FontWeight.bold,
              shadows: [
                Shadow(
                  color: AppColors.primary.withAlpha(glowIntensity),
                  blurRadius: 20 + (value * 0.5).clamp(0, 15),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Glowing progress bar with particle effect at leading edge.
class _GlowingProgressBar extends StatelessWidget {
  final double progress;
  final bool isDesktop;
  final bool isDone;
  final bool isFailed;

  const _GlowingProgressBar({
    required this.progress,
    required this.isDesktop,
    required this.isDone,
    required this.isFailed,
  });

  @override
  Widget build(BuildContext context) {
    final scale = isDesktop ? context.desktopScale : 1.0;
    final colors = isDone
        ? [AppColors.success, AppColors.successLight]
        : (isFailed
              ? [AppColors.danger, AppColors.dangerLight]
              : [AppColors.primary, AppColors.primaryLight]);

    final barHeight = 6.rh(isDesktop, desktopScale: scale);
    final barRadius = 4.rr(isDesktop, desktopScale: scale);

    return LayoutBuilder(
      builder: (context, constraints) {
        final double trackWidth = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        final double progressWidth = trackWidth * progress.clamp(0.0, 1.0);
        return Stack(
          clipBehavior: Clip.none,
          children: [
            Container(
              height: barHeight,
              width: trackWidth,
              decoration: BoxDecoration(
                color: Colors.white.withAlpha(8),
                borderRadius: BorderRadius.circular(barRadius),
              ),
            ),
            AnimatedContainer(
              duration: const Duration(milliseconds: 400),
              curve: Curves.easeInOut,
              height: barHeight,
              width: progressWidth,
              constraints: BoxConstraints(
                minWidth: progress > 0 ? barHeight : 0,
              ),
              decoration: BoxDecoration(
                gradient: LinearGradient(colors: colors),
                borderRadius: BorderRadius.circular(barRadius),
                boxShadow: [
                  BoxShadow(
                    color: colors.first.withAlpha(100),
                    blurRadius: 12.rr(isDesktop, desktopScale: scale),
                    offset: Offset(0, 2.rh(isDesktop, desktopScale: scale)),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

/// Indeterminate sliding-pulse progress bar shown during the analyze phase.
class _AnalyzePulseBar extends StatefulWidget {
  final bool isDesktop;
  const _AnalyzePulseBar({required this.isDesktop});

  @override
  State<_AnalyzePulseBar> createState() => _AnalyzePulseBarState();
}

class _AnalyzePulseBarState extends State<_AnalyzePulseBar>
    with SingleTickerProviderStateMixin {
  late AnimationController _ctrl;
  late Animation<double> _anim;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat();
    _anim = CurvedAnimation(parent: _ctrl, curve: Curves.easeInOut);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDesktop = widget.isDesktop;
    final scale = isDesktop ? context.desktopScale : 1.0;
    final barHeight = 6.rh(isDesktop, desktopScale: scale);
    final barRadius = 4.rr(isDesktop, desktopScale: scale);
    final pulseWidth = 80.0.rw(isDesktop, desktopScale: scale);

    return LayoutBuilder(
      builder: (context, constraints) {
        final double totalWidth = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        return RepaintBoundary(
          child: AnimatedBuilder(
            animation: _anim,
            builder: (context, _) {
              final offset =
                  _anim.value * (totalWidth + pulseWidth) - pulseWidth;
              return ClipRRect(
                borderRadius: BorderRadius.circular(barRadius),
                child: Stack(
                  children: [
                    Container(
                      height: barHeight,
                      width: totalWidth,
                      color: Colors.white.withAlpha(8),
                    ),
                  Positioned(
                    left: offset,
                    child: Container(
                      height: barHeight,
                      width: pulseWidth,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          colors: [
                            AppColors.primary.withAlpha(0),
                            AppColors.primary,
                            AppColors.primaryLight,
                            AppColors.primary.withAlpha(0),
                          ],
                        ),
                        borderRadius: BorderRadius.circular(barRadius),
                        boxShadow: [
                          BoxShadow(
                            color: AppColors.primary.withAlpha(120),
                            blurRadius: 10.rr(isDesktop, desktopScale: scale),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      );
    },
  );
  }
}
