import 'dart:ui';

import 'package:material_ui/material_ui.dart';

import '../../../core/app_colors.dart';

/// Shared frosted-glass dialog shell with bounded constraints and GPU-isolated
/// `BackdropFilter`, eliminating duplicated dialog boilerplate across modals.
class GlassDialogShell extends StatelessWidget {
  final Widget child;
  final double borderRadius;
  final double blurSigma;
  final EdgeInsets insetPadding;
  final EdgeInsetsGeometry? padding;
  final BoxConstraints? constraints;
  final Color? backgroundColor;
  final Color? borderColor;
  final Color? shadowColor;
  final int shadowAlpha;

  const GlassDialogShell({
    super.key,
    required this.child,
    this.borderRadius = 20,
    this.blurSigma = 16,
    this.insetPadding = const EdgeInsets.symmetric(
      horizontal: 24,
      vertical: 40,
    ),
    this.padding,
    this.constraints,
    this.backgroundColor,
    this.borderColor,
    this.shadowColor,
    this.shadowAlpha = 12,
  });

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: insetPadding,
      child: RepaintBoundary(
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(borderRadius),
            boxShadow: [
              BoxShadow(
                color: (shadowColor ?? AppColors.primary).withAlpha(
                  shadowAlpha,
                ),
                blurRadius: 40,
                offset: const Offset(0, 10),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(borderRadius),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
              child: Container(
                constraints: constraints,
                padding: padding,
                decoration: BoxDecoration(
                  color:
                      backgroundColor ??
                      AppColors.dialogBackground.withAlpha(230),
                  borderRadius: BorderRadius.circular(borderRadius),
                  border: Border.all(
                    color: borderColor ?? Colors.white.withAlpha(12),
                  ),
                ),
                child: child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
