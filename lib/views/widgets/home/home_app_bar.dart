import 'dart:io';
import 'dart:ui';

import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

import '../../../core/app_colors.dart';
import '../../../core/app_constants.dart';
import '../common/glass_circle_icon_button.dart';
import '../dialogs/history_dialog.dart';
import '../dialogs/info_dialog.dart';

/// Platform-adaptive top chrome for [HomePage]: custom dark [WindowCaption] on
/// desktop and frosted glass [AppBar] with glowing circular actions on mobile.
PreferredSizeWidget buildHomeAppBar(BuildContext context) {
  final bool isDesktopOS =
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;
  if (isDesktopOS) {
    return PreferredSize(
      preferredSize: const Size.fromHeight(kWindowCaptionHeight),
      child: WindowCaption(
        brightness: Brightness.dark,
        backgroundColor: AppColors.appBarBackground,
        title: Row(
          children: [
            Image.asset(
              'assets/logo.png',
              width: 20,
              height: 20,
              filterQuality: FilterQuality.high,
              excludeFromSemantics: true,
            ),
            const SizedBox(width: 8),
            const Text(
              AppConstants.appName,
              style: TextStyle(
                color: AppColors.textPrimary,
                fontSize: 14,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.5,
              ),
            ),
          ],
        ),
      ),
    );
  }

  final double buttonSize = (38.w).clamp(34.0, 44.0).toDouble();
  return AppBar(
    scrolledUnderElevation: 0,
    leadingWidth: (60.w).clamp(54.0, 68.0).toDouble(),
    flexibleSpace: RepaintBoundary(
      child: ClipRect(
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 10, sigmaY: 10),
          child: Container(
            decoration: BoxDecoration(
              color: AppColors.background.withAlpha(140),
            ),
          ),
        ),
      ),
    ),
    leading: Padding(
      padding: EdgeInsets.only(left: 12.w),
      child: Center(
        child: GlassCircleIconButton(
          icon: Icons.info_outline_rounded,
          tooltip: 'How to use',
          diameter: buttonSize,
          iconSize: 18.sp,
          onPressed: () => InfoDialog.show(context),
        ),
      ),
    ),
    title: ShaderMask(
      shaderCallback: (bounds) => const LinearGradient(
        colors: [
          Color.fromARGB(255, 128, 217, 255),
          AppColors.primaryLight,
          AppColors.primary,
        ],
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
      ).createShader(bounds),
      child: Text(
        'DAPHQ',
        style: TextStyle(
          fontSize: 22.sp,
          fontWeight: FontWeight.w900,
          letterSpacing: 3.5,
          fontFamily: 'Roboto',
          color: Colors.white,
          shadows: [
            Shadow(
              color: AppColors.primary.withAlpha(100),
              blurRadius: 12,
              offset: const Offset(0, 1),
            ),
          ],
        ),
      ),
    ),
    centerTitle: true,
    elevation: 0,
    backgroundColor: Colors.transparent,
    actions: [
      Padding(
        padding: EdgeInsets.only(right: 12.w),
        child: Center(
          child: GlassCircleIconButton(
            icon: Icons.history_rounded,
            tooltip: 'Transfer History',
            diameter: buttonSize,
            iconSize: 18.sp,
            onPressed: () => HistoryDialog.show(context, isDesktop: false),
          ),
        ),
      ),
    ],
  );
}

/// Desktop corner quick-action buttons (History & How to use).
class HomeDesktopQuickActions extends StatelessWidget {
  const HomeDesktopQuickActions({super.key});

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        FloatingActionButton.small(
          heroTag: 'history_fab',
          onPressed: () => HistoryDialog.show(context, isDesktop: true),
          backgroundColor: AppColors.primary.withAlpha(20),
          elevation: 0,
          hoverElevation: 4,
          highlightElevation: 0,
          tooltip: 'Transfer History',
          child: Icon(
            Icons.history_rounded,
            color: AppColors.primaryLight.withAlpha(120),
            size: 20,
          ),
        ),
        const SizedBox(height: 8),
        FloatingActionButton.small(
          heroTag: 'info_fab',
          onPressed: () => InfoDialog.show(context),
          backgroundColor: AppColors.primary.withAlpha(20),
          elevation: 0,
          hoverElevation: 4,
          highlightElevation: 0,
          tooltip: 'How to use',
          child: Icon(
            Icons.info_outline_rounded,
            color: AppColors.primaryLight.withAlpha(120),
            size: 20,
          ),
        ),
      ],
    );
  }
}
