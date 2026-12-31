import 'package:material_ui/material_ui.dart';

/// Compact translucent pill badge with optional leading icon, used consistently
/// across transfer routes, TLS badges, history statuses, and trusted peers.
class StatusPillBadge extends StatelessWidget {
  final String label;
  final Color color;
  final IconData? icon;
  final double iconSize;
  final double fontSize;
  final FontWeight fontWeight;
  final EdgeInsetsGeometry padding;
  final double borderRadius;
  final int backgroundAlpha;
  final int borderAlpha;
  final bool showBorder;
  final double iconGap;

  const StatusPillBadge({
    super.key,
    required this.label,
    required this.color,
    this.icon,
    this.iconSize = 12,
    this.fontSize = 10.5,
    this.fontWeight = FontWeight.w700,
    this.padding = const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    this.borderRadius = 99,
    this.backgroundAlpha = 22,
    this.borderAlpha = 75,
    this.showBorder = true,
    this.iconGap = 4,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: color.withAlpha(backgroundAlpha),
        borderRadius: BorderRadius.circular(borderRadius),
        border: showBorder ? Border.all(color: color.withAlpha(borderAlpha)) : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, color: color, size: iconSize),
            SizedBox(width: iconGap),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: color,
                fontSize: fontSize,
                fontWeight: fontWeight,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
