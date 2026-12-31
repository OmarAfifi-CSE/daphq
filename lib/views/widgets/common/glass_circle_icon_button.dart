import 'package:material_ui/material_ui.dart';

import '../../../core/app_colors.dart';

/// Translucent glowing circular icon button used in the mobile top AppBar.
class GlassCircleIconButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;
  final double diameter;
  final double iconSize;

  const GlassCircleIconButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    required this.diameter,
    required this.iconSize,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      width: diameter,
      height: diameter,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: AppColors.primary.withAlpha(25),
        border: Border.all(color: AppColors.primary.withAlpha(90), width: 1.0),
        boxShadow: [
          BoxShadow(
            color: AppColors.primary.withAlpha(15),
            blurRadius: 8,
            spreadRadius: 1,
          ),
        ],
      ),
      child: IconButton(
        padding: EdgeInsets.zero,
        onPressed: onPressed,
        icon: Icon(
          icon,
          color: AppColors.primaryLight.withAlpha(220),
          size: iconSize,
        ),
        tooltip: tooltip,
      ),
    );
  }
}
