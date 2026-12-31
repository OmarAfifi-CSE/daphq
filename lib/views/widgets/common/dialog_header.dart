import 'package:material_ui/material_ui.dart';

import '../../../core/app_colors.dart';

/// Shared modal header row combining an accented rounded icon badge, primary
/// title, optional subtitle, and optional trailing close button.
class DialogHeader extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final Color accentColor;
  final Color? iconColor;
  final double iconSize;
  final double iconPadding;
  final double iconBorderRadius;
  final double titleFontSize;
  final double subtitleFontSize;
  final double gap;
  final VoidCallback? onClose;

  const DialogHeader({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.accentColor = AppColors.primary,
    this.iconColor,
    this.iconSize = 22,
    this.iconPadding = 10,
    this.iconBorderRadius = 12,
    this.titleFontSize = 18,
    this.subtitleFontSize = 12.5,
    this.gap = 14,
    this.onClose,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          padding: EdgeInsets.all(iconPadding),
          decoration: BoxDecoration(
            color: accentColor.withAlpha(18),
            borderRadius: BorderRadius.circular(iconBorderRadius),
          ),
          child: Icon(
            icon,
            color: iconColor ?? AppColors.primaryLight,
            size: iconSize,
          ),
        ),
        SizedBox(width: gap),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: titleFontSize,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (subtitle != null && subtitle!.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  subtitle!,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: subtitleFontSize,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (onClose != null)
          IconButton(
            onPressed: onClose,
            icon: const Icon(Icons.close_rounded, color: AppColors.textMuted),
          ),
      ],
    );
  }
}
