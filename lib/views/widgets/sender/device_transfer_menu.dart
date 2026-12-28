import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../../cubits/transfer_cubit.dart';
import '../../../cubits/transfer_state.dart';
import '../../../core/app_colors.dart';
import '../../../core/responsive_utils.dart';
import '../../../core/file_utils.dart';
import '../../../fabric/direct_native_bridge.dart';
import '../../../fabric/peer_models.dart';
import '../../../fabric/smart_link_evaluator.dart';
import '../common/animated_press_button.dart';
import '../common/unified_add_button.dart';

class DeviceTransferMenu extends StatefulWidget {
  final String ip;
  final String name;
  final bool isDesktop;
  final UnifiedPeer? peer;
  final ScrollController? scrollController;

  const DeviceTransferMenu({
    super.key,
    required this.ip,
    required this.name,
    required this.isDesktop,
    this.peer,
    this.scrollController,
  });

  static void show(
    BuildContext context,
    String ip,
    String name,
    bool isDesktop, {
    UnifiedPeer? peer,
  }) {
    if (isDesktop) {
      showDialog(
        context: context,
        builder: (context) => Dialog(
          backgroundColor: AppColors.dialogBackground,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          child: Container(
            width: (MediaQuery.sizeOf(context).width - 80.0)
                .clamp(0.0, 420.0)
                .toDouble(),
            height: (MediaQuery.sizeOf(context).height - 48.0)
                .clamp(0.0, 520.0)
                .toDouble(),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: Colors.white.withAlpha(10)),
            ),
            child: DeviceTransferMenu(
              ip: ip,
              name: name,
              isDesktop: true,
              peer: peer,
            ),
          ),
        ),
      );
    } else {
      showModalBottomSheet(
        context: context,
        backgroundColor: AppColors.dialogBackground,
        isScrollControlled: true,
        useSafeArea: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(25)),
        ),
        builder: (context) => SafeArea(
          top: false,
          child: DraggableScrollableSheet(
            initialChildSize: 0.6,
            minChildSize: 0.4,
            maxChildSize: 0.9,
            expand: false,
            builder: (context, scrollController) => DeviceTransferMenu(
              ip: ip,
              name: name,
              isDesktop: false,
              peer: peer,
              scrollController: scrollController,
            ),
          ),
        ),
      );
    }
  }

  static ({String label, IconData icon, Color color, bool isUnreachable})
  _resolveRouteBadge(UnifiedPeer targetPeer, TransferState state) {
    final localCaps =
        state.localRadioCapabilities ??
        LocalRadioCapabilities.fallbackForPlatform(
          DirectNativeBridge.currentPlatform(),
        );
    final plan = const SmartLinkEvaluator().planTransfer(
      peer: targetPeer,
      localCaps: localCaps,
      localPeerId: state.localPeerId ?? '',
    );

    if (plan.reason == 'Direct Hotspot') {
      return (
        label: 'Direct Hotspot • Full Speed',
        icon: Icons.bolt_rounded,
        color: AppColors.success,
        isUnreachable: false,
      );
    }

    if (plan.reason == 'High-Speed LAN') {
      return (
        label: 'High-Speed LAN • Encrypted',
        icon: Icons.bolt_rounded,
        color: AppColors.success,
        isUnreachable: false,
      );
    }

    switch (plan.strategy) {
      case LinkExecutionStrategy.lanTriggeredDirectP2p:
        return (
          label: 'Direct 5GHz Wi-Fi • Auto',
          icon: Icons.bolt_rounded,
          color: AppColors.success,
          isUnreachable: false,
        );
      case LinkExecutionStrategy.bleTriggeredDirectP2p:
        return (
          label: 'Offline Direct Wi-Fi',
          icon: Icons.bolt_rounded,
          color: AppColors.success,
          isUnreachable: false,
        );
      case LinkExecutionStrategy.lanTlsDirect:
        return (
          label: 'Wi-Fi Network • Encrypted',
          icon: Icons.wifi_rounded,
          color: AppColors.primaryLight,
          isUnreachable: false,
        );
      case LinkExecutionStrategy.legacyPlainLan:
        return (
          label: 'Wi-Fi Network',
          icon: Icons.wifi_rounded,
          color: AppColors.textSecondary,
          isUnreachable: false,
        );
      case LinkExecutionStrategy.unreachable:
        return (
          label: plan.reason,
          icon: Icons.warning_amber_rounded,
          color: AppColors.discoveryFailed,
          isUnreachable: true,
        );
    }
  }

  @override
  State<DeviceTransferMenu> createState() => _DeviceTransferMenuState();
}

class _DeviceTransferMenuState extends State<DeviceTransferMenu> {
  bool _peerWasInRegistry = false;

  @override
  void initState() {
    super.initState();
    final initialPeer = widget.peer;
    if (initialPeer != null) {
      final peers = context.read<TransferCubit>().state.unifiedPeers;
      if (peers.any((p) => p.peerId == initialPeer.peerId)) {
        _peerWasInRegistry = true;
      }
    }
  }

  Widget _buildHeaderTitle(
    String displayName,
    ({String label, IconData icon, Color color, bool isUnreachable})?
    routeBadge,
  ) {
    final isDesktop = widget.isDesktop;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          "Send to $displayName",
          style: TextStyle(
            color: AppColors.textPrimary,
            fontSize: 17.rx(isDesktop),
            fontWeight: FontWeight.w700,
          ),
          maxLines: routeBadge != null ? 1 : 2,
          overflow: TextOverflow.ellipsis,
        ),
        if (routeBadge != null) ...[
          SizedBox(height: 2.rh(isDesktop)),
          Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: EdgeInsets.only(top: 1.5.rh(isDesktop)),
                child: Icon(
                  routeBadge.icon,
                  color: routeBadge.color,
                  size: 12.rx(isDesktop),
                ),
              ),
              SizedBox(width: 4.rw(isDesktop)),
              Flexible(
                child: Text(
                  routeBadge.label,
                  maxLines: routeBadge.isUnreachable ? 2 : 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: routeBadge.color,
                    fontSize: 11.rx(isDesktop),
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final cubit = context.read<TransferCubit>();
    final isDesktop = widget.isDesktop;
    final peer = widget.peer;
    final ip = widget.ip;
    final name = widget.name;
    final scrollController = widget.scrollController;

    return BlocListener<TransferCubit, TransferState>(
      listenWhen: (previous, current) =>
          (!previous.isReceivingActive && current.isReceivingActive) ||
          (!previous.showProgressView && current.showProgressView),
      listener: (context, state) {
        // Safely dismiss only this sheet/dialog route when an incoming receive
        // starts or progress view opens so we never pop an AuthDialog above us.
        final route = ModalRoute.of(context);
        if (route != null && route.isActive) {
          Navigator.of(context).removeRoute(route);
        }
      },
      child: BlocBuilder<TransferCubit, TransferState>(
        buildWhen: (previous, current) =>
            previous.selectedPaths != current.selectedPaths ||
            previous.selectedPathsIsDir != current.selectedPathsIsDir ||
            previous.isTransferring != current.isTransferring ||
            previous.isReceivingActive != current.isReceivingActive ||
            previous.isAddingFiles != current.isAddingFiles ||
            previous.localRadioCapabilities != current.localRadioCapabilities ||
            previous.localPeerId != current.localPeerId ||
            (peer != null && previous.unifiedPeers != current.unifiedPeers),
        builder: (context, state) {
          UnifiedPeer? activePeer;
          bool isPeerOffline = false;
          if (peer != null) {
            for (final candidate in state.unifiedPeers) {
              if (candidate.peerId == peer.peerId) {
                activePeer = candidate;
                _peerWasInRegistry = true;
                break;
              }
            }
            if (activePeer == null) {
              if (_peerWasInRegistry || state.unifiedPeers.isNotEmpty) {
                isPeerOffline = true;
              } else {
                // Keep initial peer snapshot ONLY when opened directly in
                // standalone/unit tests that never populated unifiedPeers.
                activePeer = peer;
              }
            }
          }
          final String displayName = activePeer?.name ?? name;
          final ({
            String label,
            IconData icon,
            Color color,
            bool isUnreachable,
          })? routeBadge = isPeerOffline
              ? (
                  label: 'Device offline',
                  icon: Icons.portable_wifi_off_rounded,
                  color: AppColors.discoveryFailed,
                  isUnreachable: true,
                )
              : (activePeer == null
                    ? null
                    : DeviceTransferMenu._resolveRouteBadge(activePeer, state));
          final bool canSend =
              state.selectedPaths.isNotEmpty &&
              !state.isTransferring &&
              !state.isReceivingActive &&
              !state.isAddingFiles &&
              !isPeerOffline &&
              !(routeBadge?.isUnreachable ?? false);

          return LayoutBuilder(
            builder: (context, constraints) {
              final bool isNarrowDesktop =
                  isDesktop && constraints.maxWidth < 360;

              final Widget headerWidget =
                  (!isDesktop || isNarrowDesktop)
                  ? Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Container(
                              padding: EdgeInsets.all(8.rr(isDesktop)),
                              decoration: BoxDecoration(
                                color: AppColors.primary.withAlpha(15),
                                borderRadius: BorderRadius.circular(
                                  10.rr(isDesktop),
                                ),
                              ),
                              child: Icon(
                                Icons.send_rounded,
                                color: AppColors.primaryLight,
                                size: 18.rx(isDesktop),
                              ),
                            ),
                            SizedBox(width: 10.rw(isDesktop)),
                            Expanded(
                              child: _buildHeaderTitle(displayName, routeBadge),
                            ),
                            if (isDesktop)
                              IconButton(
                                icon: Icon(
                                  Icons.close,
                                  color: AppColors.textMuted,
                                  size: 20.rx(isDesktop),
                                ),
                                onPressed: () => Navigator.pop(context),
                              ),
                          ],
                        ),
                        if (state.selectedPaths.isNotEmpty) ...[
                          SizedBox(height: 8.rh(isDesktop)),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              onPressed: () => cubit.clearSelection(),
                              icon: Icon(
                                Icons.clear_all_rounded,
                                color: AppColors.danger,
                                size: 16.rx(isDesktop),
                              ),
                              label: Text(
                                "Clear All",
                                style: TextStyle(
                                  color: AppColors.danger,
                                  fontSize: 13.rx(isDesktop),
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              style: TextButton.styleFrom(
                                padding: EdgeInsets.zero,
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                            ),
                          ),
                        ],
                      ],
                    )
                  : Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Row(
                            children: [
                              Container(
                                padding: EdgeInsets.all(8.rr(isDesktop)),
                                decoration: BoxDecoration(
                                  color: AppColors.primary.withAlpha(15),
                                  borderRadius: BorderRadius.circular(
                                    10.rr(isDesktop),
                                  ),
                                ),
                                child: Icon(
                                  Icons.send_rounded,
                                  color: AppColors.primaryLight,
                                  size: 18.rx(isDesktop),
                                ),
                              ),
                              SizedBox(width: 10.rw(isDesktop)),
                              Expanded(
                                child: _buildHeaderTitle(
                                  displayName,
                                  routeBadge,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Row(
                          children: [
                            if (state.selectedPaths.isNotEmpty)
                              TextButton(
                                onPressed: () => cubit.clearSelection(),
                                child: Text(
                                  "Clear All",
                                  style: TextStyle(
                                    color: AppColors.danger,
                                    fontSize: 13.rx(isDesktop),
                                  ),
                                ),
                              ),
                            SizedBox(width: 8.rw(isDesktop)),
                            IconButton(
                              icon: Icon(
                                Icons.close,
                                color: AppColors.textMuted,
                                size: 20.rx(isDesktop),
                              ),
                              onPressed: () => Navigator.pop(context),
                            ),
                          ],
                        ),
                      ],
                    );

              Widget buildItemsSliver() {
                if (state.isAddingFiles) {
                  return SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                          vertical: 12.rh(isDesktop),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const CircularProgressIndicator(
                              valueColor: AlwaysStoppedAnimation<Color>(
                                AppColors.primaryLight,
                              ),
                            ),
                            SizedBox(height: 16.rh(isDesktop)),
                            Text(
                              "Processing files...",
                              style: TextStyle(
                                color: AppColors.textMuted,
                                fontSize: 14.rx(isDesktop),
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }
                if (state.selectedPaths.isEmpty) {
                  return SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                          vertical: 12.rh(isDesktop),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              padding: EdgeInsets.all(16.rr(isDesktop)),
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: AppColors.primary.withAlpha(8),
                              ),
                              child: Icon(
                                Icons.cloud_upload_outlined,
                                size: 40.rx(isDesktop),
                                color: AppColors.textMuted.withAlpha(60),
                              ),
                            ),
                            SizedBox(height: 12.rh(isDesktop)),
                            Text(
                              "No items selected yet",
                              style: TextStyle(
                                color: AppColors.textMuted,
                                fontSize: 14.rx(isDesktop),
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }
                return SliverList(
                  delegate: SliverChildBuilderDelegate(
                    (context, index) {
                      final path = state.selectedPaths[index];
                      final isDir = state.selectedPathsIsDir[path] ?? false;
                      final segments = path
                          .split(RegExp(r'[\\/]+'))
                          .where((s) => s.isNotEmpty)
                          .toList();
                      final itemName = segments.isNotEmpty
                          ? segments.last
                          : path.replaceAll(RegExp(r'[\\/]+$'), '');

                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ListTile(
                            contentPadding: EdgeInsets.symmetric(
                              horizontal: 4.rw(isDesktop),
                              vertical: 2.rh(isDesktop),
                            ),
                            leading: Container(
                              padding: EdgeInsets.all(10.rr(isDesktop)),
                              decoration: BoxDecoration(
                                color: AppColors.primary.withAlpha(15),
                                borderRadius: BorderRadius.circular(
                                  12.rr(isDesktop),
                                ),
                                border: Border.all(
                                  color: AppColors.primary.withAlpha(30),
                                ),
                              ),
                              child: Icon(
                                isDir
                                    ? Icons.folder_copy_rounded
                                    : FileUtils.getFileIcon(itemName),
                                color: AppColors.primary,
                                size: 18.rx(isDesktop),
                              ),
                            ),
                            title: Text(
                              itemName,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: AppColors.textPrimary,
                                fontSize: 13.rx(isDesktop),
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            trailing: IconButton(
                              icon: Icon(
                                Icons.close_rounded,
                                color: AppColors.textMuted,
                                size: 16.rx(isDesktop),
                              ),
                              onPressed: () => cubit.removeSelectedPath(path),
                            ),
                          ),
                          Divider(
                            color: Colors.white.withAlpha(6),
                            height: 1,
                          ),
                        ],
                      );
                    },
                    childCount: state.selectedPaths.length,
                  ),
                );
              }

              final String sendButtonLabel = isPeerOffline
                  ? "Device Offline"
                  : ((routeBadge?.isUnreachable ?? false)
                        ? "Unavailable"
                        : (state.selectedPaths.isEmpty
                              ? "Select Items to Send"
                              : "Send ${state.selectedPaths.length} ${state.selectedPaths.length == 1 ? 'Item' : 'Items'}"));

              final Widget sendButton = AnimatedPressButton(
                isDesktop: isDesktop,
                onPressed: !canSend
                    ? null
                    : () {
                        if (activePeer != null) {
                          cubit.sendToPeer(activePeer);
                        } else {
                          cubit.setTargetIp(ip);
                          cubit.sendData();
                        }
                        Navigator.pop(context);
                      },
                gradientColors: const [
                  AppColors.primary,
                  AppColors.primaryLight,
                ],
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      isPeerOffline
                          ? Icons.portable_wifi_off_rounded
                          : Icons.send_rounded,
                      color: Colors.white,
                      size: 18.rx(isDesktop),
                    ),
                    SizedBox(width: 10.rw(isDesktop)),
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          sendButtonLabel,
                          maxLines: 1,
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 15.rx(isDesktop),
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              );

              // Single persistent CustomScrollView keeps DraggableScrollableSheet's
              // scrollController attached continuously across all drag heights
              // while keeping the primary Send button pinned at the bottom.
              final double pad = 20.rr(isDesktop);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: CustomScrollView(
                      controller: scrollController,
                      slivers: [
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(pad, pad, pad, 0),
                          sliver: SliverToBoxAdapter(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                headerWidget,
                                Divider(
                                  color: Colors.white.withAlpha(8),
                                  height: 24,
                                ),
                                UnifiedAddButton(isDesktop: isDesktop),
                                SizedBox(height: 16.rh(isDesktop)),
                              ],
                            ),
                          ),
                        ),
                        SliverPadding(
                          padding: EdgeInsets.symmetric(horizontal: pad),
                          sliver: buildItemsSliver(),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.fromLTRB(pad, 12.rh(isDesktop), pad, pad),
                    child: sendButton,
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}
