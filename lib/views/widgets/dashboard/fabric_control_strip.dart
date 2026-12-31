import 'package:material_ui/material_ui.dart';

import '../../../core/app_colors.dart';
import '../../../core/responsive_utils.dart';
import '../../../fabric/smart_link_evaluator.dart';

/// Displays active Direct 5GHz setup status, actionable OS radio warnings
/// (Wi-Fi / Location / Nearby permissions), and the Trusted Devices trigger.
class FabricControlStrip extends StatelessWidget {
  final bool isDesktop;
  final double scale;
  final LocalRadioCapabilities? capabilities;
  final int trustedCount;
  final bool isDirectLinkConnecting;
  final String? directLinkStatus;
  final VoidCallback onTapReadiness;
  final VoidCallback onOpenTrustedDevices;

  const FabricControlStrip({
    super.key,
    required this.isDesktop,
    required this.scale,
    required this.capabilities,
    required this.trustedCount,
    required this.isDirectLinkConnecting,
    required this.directLinkStatus,
    required this.onTapReadiness,
    required this.onOpenTrustedDevices,
  });

  ({IconData icon, String label, String tooltip, Color accent, bool highlighted})?
  _resolveActionableWarning(LocalRadioCapabilities? caps) {
    if (caps == null || !caps.wifiHardwarePresent) {
      return null;
    }
    if (caps.missingWifiPermission) {
      return (
        icon: Icons.security_rounded,
        label: 'Grant Wi-Fi Permission',
        tooltip:
            'Tap to grant Nearby Wi-Fi permission for direct Wi-Fi transfers.',
        accent: AppColors.warning,
        highlighted: true,
      );
    }
    if (!caps.wifiEnabled) {
      return (
        icon: Icons.wifi_off_rounded,
        label: 'Turn On Wi-Fi',
        tooltip: 'Wi-Fi is OFF. Turn Wi-Fi on for maximum direct speed.',
        accent: AppColors.warning,
        highlighted: true,
      );
    }
    if (!caps.locationServiceEnabled) {
      return (
        icon: Icons.location_off_rounded,
        label: 'Turn On Location',
        tooltip: 'Location service is required for direct Wi-Fi discovery.',
        accent: AppColors.warning,
        highlighted: true,
      );
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final warning = _resolveActionableWarning(capabilities);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        if (isDirectLinkConnecting || directLinkStatus != null) ...[
          Container(
            padding: EdgeInsets.symmetric(
              horizontal: 12.rw(isDesktop, desktopScale: scale),
              vertical: 6.rh(isDesktop, desktopScale: scale),
            ),
            decoration: BoxDecoration(
              color: AppColors.primary.withAlpha(24),
              borderRadius: BorderRadius.circular(
                20.rr(isDesktop, desktopScale: scale),
              ),
              border: Border.all(color: AppColors.primary.withAlpha(90)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (isDirectLinkConnecting) ...[
                  SizedBox(
                    width: 12.rx(isDesktop, desktopScale: scale),
                    height: 12.rx(isDesktop, desktopScale: scale),
                    child: const CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: AppColors.primaryLight,
                    ),
                  ),
                  SizedBox(width: 8.rw(isDesktop, desktopScale: scale)),
                ] else ...[
                  Icon(
                    Icons.bolt_rounded,
                    size: 13.rx(isDesktop, desktopScale: scale),
                    color: AppColors.primaryLight,
                  ),
                  SizedBox(width: 6.rw(isDesktop, desktopScale: scale)),
                ],
                Flexible(
                  child: Text(
                    directLinkStatus ?? 'Establishing 5GHz Direct Link...',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: AppColors.primaryLight,
                      fontSize: 11.rx(isDesktop, desktopScale: scale),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
          SizedBox(height: 10.rh(isDesktop, desktopScale: scale)),
        ],
        Wrap(
          spacing: 8.rw(isDesktop, desktopScale: scale),
          runSpacing: 8.rh(isDesktop, desktopScale: scale),
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (warning != null)
              Tooltip(
                message: warning.tooltip,
                child: _FabricActionChip(
                  isDesktop: isDesktop,
                  scale: scale,
                  icon: warning.icon,
                  label: warning.label,
                  accentColor: warning.accent,
                  highlighted: warning.highlighted,
                  onTap: onTapReadiness,
                ),
              ),
            _FabricActionChip(
              isDesktop: isDesktop,
              scale: scale,
              icon: Icons.verified_user_outlined,
              label: 'Trusted ($trustedCount)',
              accentColor: trustedCount > 0
                  ? AppColors.success
                  : AppColors.textSecondary,
              highlighted: trustedCount > 0,
              onTap: onOpenTrustedDevices,
            ),
          ],
        ),
      ],
    );
  }
}

class _FabricActionChip extends StatelessWidget {
  final bool isDesktop;
  final double scale;
  final IconData icon;
  final String label;
  final Color accentColor;
  final bool highlighted;
  final VoidCallback onTap;

  const _FabricActionChip({
    required this.isDesktop,
    required this.scale,
    required this.icon,
    required this.label,
    required this.accentColor,
    this.highlighted = false,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(
          10.rr(isDesktop, desktopScale: scale),
        ),
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: 10.rw(isDesktop, desktopScale: scale),
            vertical: 6.rh(isDesktop, desktopScale: scale),
          ),
          decoration: BoxDecoration(
            color: highlighted
                ? accentColor.withAlpha(20)
                : AppColors.surfaceElevated.withAlpha(200),
            borderRadius: BorderRadius.circular(
              10.rr(isDesktop, desktopScale: scale),
            ),
            border: Border.all(
              color: highlighted
                  ? accentColor.withAlpha(90)
                  : Colors.white.withAlpha(14),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 13.rx(isDesktop, desktopScale: scale),
                color: accentColor,
              ),
              SizedBox(width: 5.rw(isDesktop, desktopScale: scale)),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 10.5.rx(isDesktop, desktopScale: scale),
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
