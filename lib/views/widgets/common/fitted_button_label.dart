import 'package:material_ui/material_ui.dart';

/// Shared icon + scale-down fitted single-line label row for buttons that must
/// never clip or overflow at 1.5x text scale or narrow desktop widths.
class FittedButtonLabel extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String label;
  final TextStyle labelStyle;
  final double iconSize;
  final double spacing;

  const FittedButtonLabel({
    super.key,
    required this.icon,
    required this.iconColor,
    required this.label,
    required this.labelStyle,
    required this.iconSize,
    required this.spacing,
  });

  @override
  Widget build(BuildContext context) {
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
}
