import 'dart:io';
import 'dart:ui';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/app_colors.dart';
import '../../../core/responsive_utils.dart';
import '../../../cubits/transfer_cubit.dart';
import '../../../cubits/transfer_state.dart';

/// Full-viewport glassmorphic loading overlay shown while external or picked
/// files are being inspected/staged.
class HomeLoadingOverlay extends StatelessWidget {
  const HomeLoadingOverlay({super.key});

  @override
  Widget build(BuildContext context) {
    return BlocSelector<TransferCubit, TransferState, bool>(
      selector: (state) => state.isAddingFiles,
      builder: (context, isAddingFiles) {
        if (!isAddingFiles) return const SizedBox.shrink();
        final bool isDesktopOS =
            Platform.isWindows || Platform.isMacOS || Platform.isLinux;
        final double overlayScale = isDesktopOS ? context.desktopScale : 1.0;
        return Positioned.fill(
          child: RepaintBoundary(
            child: ClipRect(
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 8, sigmaY: 8),
                child: Container(
                  color: AppColors.background.withAlpha(180),
                  alignment: Alignment.center,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const CircularProgressIndicator(
                        color: AppColors.primary,
                        strokeWidth: 3,
                      ),
                      SizedBox(
                        height: 24.rh(isDesktopOS, desktopScale: overlayScale),
                      ),
                      Text(
                        'Processing files...',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 16.rx(
                            isDesktopOS,
                            desktopScale: overlayScale,
                          ),
                          fontWeight: FontWeight.w600,
                          letterSpacing: 1.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
