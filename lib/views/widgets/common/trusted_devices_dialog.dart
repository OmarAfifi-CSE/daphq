import 'dart:ui';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../../../core/app_colors.dart';
import '../../../core/responsive_utils.dart';
import '../../../cubits/transfer_cubit.dart';
import '../../../cubits/transfer_state.dart';
import '../../../fabric/peer_models.dart';
import '../../../security/trusted_devices_service.dart';

/// Displays pinned TLS peers so users can inspect live status, clean up older
/// keys from previous installs, or revoke trust.
class TrustedDevicesDialog extends StatelessWidget {
  final bool isDesktop;

  const TrustedDevicesDialog({super.key, required this.isDesktop});

  static Future<void> show(
    BuildContext context, {
    required bool isDesktop,
  }) async {
    if (isDesktop) {
      return showDialog(
        context: context,
        builder: (_) => const TrustedDevicesDialog(isDesktop: true),
      );
    }
    return showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => const TrustedDevicesDialog(isDesktop: false),
    );
  }

  static bool _isTrustedPeerOnline(
    TrustedDevice device,
    List<UnifiedPeer> peers,
  ) {
    final fpLower = device.certFingerprint.trim().toLowerCase();
    for (final peer in peers) {
      if (peer.peerId == device.peerId) {
        final peerFp = peer.certFingerprint?.trim().toLowerCase();
        if (peerFp == null || peerFp.isEmpty || peerFp == fpLower) {
          return true;
        }
      }
    }
    return false;
  }

  static String _deviceGroupKey(TrustedDevice d) {
    final normName = d.displayName.trim().toLowerCase();
    if (normName.isEmpty || normName == 'unknown device') return '';
    final normPlatform = d.platform.trim().toLowerCase();
    return '$normName|$normPlatform';
  }

  @override
  Widget build(BuildContext context) {
    final double scale = isDesktop ? context.desktopScale : 1.0;

    final Widget content = ClipRRect(
      borderRadius: isDesktop
          ? BorderRadius.circular(20.rr(true, desktopScale: scale))
          : const BorderRadius.vertical(top: Radius.circular(24)),
      child: BackdropFilter(
        filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
        child: Container(
          constraints: BoxConstraints(
            maxWidth: isDesktop ? 440 : 500,
            maxHeight: MediaQuery.sizeOf(context).height * 0.78,
          ),
          padding: EdgeInsets.all(20.rr(isDesktop, desktopScale: scale)),
          decoration: BoxDecoration(
            color: AppColors.dialogBackground.withAlpha(240),
            borderRadius: isDesktop
                ? BorderRadius.circular(20.rr(true, desktopScale: scale))
                : const BorderRadius.vertical(top: Radius.circular(24)),
            border: Border.all(color: Colors.white.withAlpha(14)),
          ),
          child: SafeArea(
            top: false,
            bottom: !isDesktop,
            child: LayoutBuilder(
              builder: (context, innerConstraints) {
                final bool tightHeight = innerConstraints.maxHeight < 260;

                Widget buildBodyBlock() =>
                    BlocBuilder<TransferCubit, TransferState>(
                      buildWhen: (previous, current) =>
                          previous.trustedDevices != current.trustedDevices ||
                          previous.unifiedPeers != current.unifiedPeers,
                      builder: (context, state) {
                        final rawDevices = state.trustedDevices;
                        if (rawDevices.isEmpty) {
                          return const _EmptyTrustedDevicesCard();
                        }

                        final onlineIds = <String>{
                          for (final d in rawDevices)
                            if (_isTrustedPeerOnline(d, state.unifiedPeers))
                              d.peerId,
                        };

                        // Prioritize currently online peers, then most recently used.
                        final devices = List<TrustedDevice>.from(rawDevices)
                          ..sort((a, b) {
                            final aOnline = onlineIds.contains(a.peerId);
                            final bOnline = onlineIds.contains(b.peerId);
                            if (aOnline != bOnline) return aOnline ? -1 : 1;
                            return b.lastSeen.compareTo(a.lastSeen);
                          });

                        // Identify stale duplicate entries sharing the same device name
                        // and platform (e.g. left behind after an app reinstall).
                        final primaryByGroup = <String, String>{};
                        final groupCounts = <String, int>{};
                        for (final d in devices) {
                          final key = _deviceGroupKey(d);
                          if (key.isEmpty) continue;
                          groupCounts[key] = (groupCounts[key] ?? 0) + 1;
                          primaryByGroup.putIfAbsent(key, () => d.peerId);
                        }
                        final staleDuplicateIds = <String>[
                          for (final d in devices)
                            if (_deviceGroupKey(d).isNotEmpty &&
                                (groupCounts[_deviceGroupKey(d)] ?? 0) > 1 &&
                                primaryByGroup[_deviceGroupKey(d)] !=
                                    d.peerId &&
                                !onlineIds.contains(d.peerId))
                              d.peerId,
                        ];
                        final staleSet = staleDuplicateIds.toSet();

                        final listWidget = ListView.separated(
                          shrinkWrap: true,
                          physics: tightHeight
                              ? const NeverScrollableScrollPhysics()
                              : null,
                          itemCount: devices.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 8),
                          itemBuilder: (context, index) {
                            final device = devices[index];
                            return _TrustedDeviceCard(
                              device: device,
                              isOnline: onlineIds.contains(device.peerId),
                              isStale: staleSet.contains(device.peerId),
                              onRevoke: () => context
                                  .read<TransferCubit>()
                                  .revokeTrustedDevice(device.peerId),
                            );
                          },
                        );

                        return Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (tightHeight)
                              listWidget
                            else
                              Flexible(child: listWidget),
                            if (staleDuplicateIds.isNotEmpty) ...[
                              const SizedBox(height: 12),
                              _StaleKeysCleanupBanner(
                                staleCount: staleDuplicateIds.length,
                                onCleanup: () => context
                                    .read<TransferCubit>()
                                    .revokeTrustedDevices(staleDuplicateIds),
                              ),
                            ],
                          ],
                        );
                      },
                    );

                final dialogColumn = Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _TrustedDevicesHeader(isDesktop: isDesktop, scale: scale),
                    const SizedBox(height: 14),
                    if (tightHeight)
                      buildBodyBlock()
                    else
                      Flexible(child: buildBodyBlock()),
                  ],
                );

                return tightHeight
                    ? SingleChildScrollView(child: dialogColumn)
                    : dialogColumn;
              },
            ),
          ),
        ),
      ),
    );

    if (isDesktop) {
      return Dialog(backgroundColor: Colors.transparent, child: content);
    }
    return content;
  }
}

class _TrustedDevicesHeader extends StatelessWidget {
  final bool isDesktop;
  final double scale;

  const _TrustedDevicesHeader({required this.isDesktop, required this.scale});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          padding: EdgeInsets.all(8.rr(isDesktop, desktopScale: scale)),
          decoration: BoxDecoration(
            color: AppColors.success.withAlpha(22),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(
            Icons.verified_user_rounded,
            color: AppColors.success,
            size: 20.rx(isDesktop, desktopScale: scale),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                "Trusted Devices",
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 17.rx(isDesktop, desktopScale: scale),
                  fontWeight: FontWeight.w700,
                ),
              ),
              Text(
                "Auto-accept transfers verified via TLS 1.3 key pinning",
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: AppColors.textMuted,
                  fontSize: 11.rx(isDesktop, desktopScale: scale),
                ),
              ),
            ],
          ),
        ),
        IconButton(
          onPressed: () => Navigator.of(context).pop(),
          icon: const Icon(Icons.close_rounded, color: AppColors.textMuted),
        ),
      ],
    );
  }
}

class _EmptyTrustedDevicesCard extends StatelessWidget {
  const _EmptyTrustedDevicesCard();

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 16),
        decoration: BoxDecoration(
          color: Colors.white.withAlpha(6),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.white.withAlpha(10)),
        ),
        child: const Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.shield_outlined, color: AppColors.textMuted, size: 32),
            SizedBox(height: 10),
            Text(
              "No trusted devices yet",
              style: TextStyle(
                color: AppColors.textPrimary,
                fontWeight: FontWeight.w600,
                fontSize: 14,
              ),
            ),
            SizedBox(height: 4),
            Text(
              'Check "Trust this device" when accepting a transfer to enable instant zero-prompt transfers.',
              textAlign: TextAlign.center,
              style: TextStyle(color: AppColors.textMuted, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }
}

class _TrustedDeviceCard extends StatelessWidget {
  final TrustedDevice device;
  final bool isOnline;
  final bool isStale;
  final VoidCallback onRevoke;

  const _TrustedDeviceCard({
    required this.device,
    required this.isOnline,
    required this.isStale,
    required this.onRevoke,
  });

  @override
  Widget build(BuildContext context) {
    final isWin = device.platform.toLowerCase().contains('windows');
    final shortFp = device.certFingerprint.length >= 12
        ? '${device.certFingerprint.substring(0, 12).toUpperCase()}...'
        : device.certFingerprint;
    final lastUsed = device.formattedLastSeen;
    final metaText = lastUsed.isNotEmpty
        ? 'Last used $lastUsed • Key: $shortFp'
        : 'Key: $shortFp';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: Colors.white.withAlpha(8),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isOnline
              ? AppColors.success.withAlpha(85)
              : isStale
              ? AppColors.warning.withAlpha(45)
              : AppColors.success.withAlpha(35),
        ),
      ),
      child: Row(
        children: [
          Icon(
            isWin ? Icons.laptop_windows_rounded : Icons.phone_android_rounded,
            color: isStale ? AppColors.textMuted : AppColors.primaryLight,
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        device.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: isStale
                              ? AppColors.textSecondary
                              : AppColors.textPrimary,
                          fontWeight: FontWeight.w600,
                          fontSize: 13,
                        ),
                      ),
                    ),
                    if (isOnline) ...[
                      const SizedBox(width: 6),
                      const _StatusBadge(
                        label: 'Active now',
                        color: AppColors.success,
                      ),
                    ] else if (isStale) ...[
                      const SizedBox(width: 6),
                      const _StatusBadge(
                        label: 'Older key',
                        color: AppColors.warning,
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  metaText,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: onRevoke,
            child: const Text(
              "Revoke",
              style: TextStyle(
                color: AppColors.danger,
                fontWeight: FontWeight.w600,
                fontSize: 12,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StaleKeysCleanupBanner extends StatelessWidget {
  final int staleCount;
  final VoidCallback onCleanup;

  const _StaleKeysCleanupBanner({
    required this.staleCount,
    required this.onCleanup,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: AppColors.warning.withAlpha(14),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.warning.withAlpha(45)),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.cleaning_services_rounded,
            color: AppColors.warning,
            size: 16,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '$staleCount older ${staleCount == 1 ? 'key' : 'keys'} from previous installs',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 11.5,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: onCleanup,
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: Text(
              'Remove ${staleCount == 1 ? 'older' : 'all $staleCount'}',
              style: const TextStyle(
                color: AppColors.warning,
                fontWeight: FontWeight.w700,
                fontSize: 12,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  final String label;
  final Color color;

  const _StatusBadge({required this.label, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withAlpha(24),
        borderRadius: BorderRadius.circular(99),
        border: Border.all(color: color.withAlpha(75)),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 10,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}
