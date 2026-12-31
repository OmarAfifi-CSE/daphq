import 'package:material_ui/material_ui.dart';

/// Minimal geometric vector-style laptop/phone device glyph rendered on radar
/// nodes without raster asset overhead.
class SleekDeviceIcon extends StatelessWidget {
  final bool isLaptop;
  final Color color;
  final double size;

  const SleekDeviceIcon({
    super.key,
    required this.isLaptop,
    required this.color,
    required this.size,
  });

  @override
  Widget build(BuildContext context) {
    if (isLaptop) {
      return SizedBox(
        width: size * 1.35,
        height: size,
        child: Stack(
          alignment: Alignment.center,
          children: [
            Positioned(
              top: size * 0.08,
              child: Container(
                width: size * 1.05,
                height: size * 0.65,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: color, width: 1.2),
                  color: color.withAlpha(10),
                ),
              ),
            ),
            Positioned(
              top: size * 0.14,
              child: Container(
                width: 1.5,
                height: 1.5,
                decoration: BoxDecoration(shape: BoxShape.circle, color: color),
              ),
            ),
            Positioned(
              bottom: size * 0.12,
              child: Container(
                width: size * 1.32,
                height: 1.8,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(1),
                  color: color,
                  boxShadow: [
                    BoxShadow(color: color.withAlpha(60), blurRadius: 1.0),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    }

    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        alignment: Alignment.center,
        children: [
          Container(
            width: size * 0.56,
            height: size * 0.94,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(5),
              border: Border.all(color: color, width: 1.2),
              color: color.withAlpha(10),
            ),
          ),
          Positioned(
            top: size * 0.12,
            child: Container(
              width: size * 0.14,
              height: 1.2,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(0.5),
                color: color,
              ),
            ),
          ),
          Positioned(
            bottom: size * 0.08,
            child: Container(
              width: size * 0.22,
              height: 1.2,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(0.5),
                color: color.withAlpha(80),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
