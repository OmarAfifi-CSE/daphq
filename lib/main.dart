import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:material_ui/material_ui.dart';

import 'core/app_colors.dart';
import 'core/app_constants.dart';
import 'cubits/transfer_cubit.dart';
import 'platform/android_share_intake_service.dart';
import 'platform/desktop_integration_service.dart';
import 'platform/desktop_window_helper.dart';
import 'views/screens/home_page.dart';

void main(List<String> args) async {
  // Check for single instance immediately on Windows.
  if (Platform.isWindows) {
    final bool isPrimary = await DesktopIntegrationService.handleSingleInstance(
      args,
    );
    if (!isPrimary) return; // Kill the secondary process before UI init.
  }

  WidgetsFlutterBinding.ensureInitialized();

  await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);

  if (Platform.isAndroid) {
    FlutterForegroundTask.initCommunicationPort();
  }

  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(systemNavigationBarColor: AppColors.background),
  );

  if (Platform.isAndroid) {
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: AppConstants.notificationChannelId,
        channelName: AppConstants.notificationChannelName,
        channelDescription: AppConstants.notificationChannelDesc,
        channelImportance: NotificationChannelImportance.LOW,
        priority: NotificationPriority.LOW,
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: true,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.once(),
        autoRunOnBoot: false,
        allowWakeLock: true,
        allowWifiLock: true,
        stopWithTask: false,
      ),
    );
  }

  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    DesktopWindowHelper.configureStartupWindow(
      size: const Size(AppConstants.windowWidth, AppConstants.windowHeight),
      minimumSize: const Size(
        AppConstants.windowMinWidth,
        AppConstants.windowMinHeight,
      ),
      center: true,
      backgroundColor: Colors.transparent,
      skipTaskbar: false,
      title: 'Daphq',
      showImmediately: false,
    );
  }

  runApp(const DaphqApp());

  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    DesktopWindowHelper.scheduleStartupConfiguration(
      size: const Size(AppConstants.windowWidth, AppConstants.windowHeight),
      minimumSize: const Size(
        AppConstants.windowMinWidth,
        AppConstants.windowMinHeight,
      ),
      center: true,
      backgroundColor: Colors.transparent,
      skipTaskbar: false,
      title: 'Daphq',
    );
  }

  // Add initial args if any.
  if (args.isNotEmpty && Platform.isWindows) {
    Future.delayed(const Duration(milliseconds: 500), () {
      DesktopIntegrationService.addInitialArgs(args);
    });
  }
}

class DaphqApp extends StatelessWidget {
  const DaphqApp({super.key});

  @override
  Widget build(BuildContext context) {
    final Size baseSize =
        (Platform.isWindows || Platform.isLinux || Platform.isMacOS)
        ? const Size(AppConstants.windowWidth, AppConstants.windowHeight)
        : const Size(360, 690);

    return ScreenUtilInit(
      designSize: baseSize,
      minTextAdapt: true,
      splitScreenMode: true,
      builder: (context, child) {
        return BlocProvider(
          create: (_) => TransferCubit(),
          child: MaterialApp(
            title: 'Daphq',
            debugShowCheckedModeBanner: false,
            scrollBehavior: const MaterialScrollBehavior().copyWith(
              dragDevices: const {
                PointerDeviceKind.touch,
                PointerDeviceKind.mouse,
                PointerDeviceKind.stylus,
                PointerDeviceKind.trackpad,
                PointerDeviceKind.unknown,
              },
            ),
            theme: ThemeData(
              brightness: Brightness.dark,
              scaffoldBackgroundColor: AppColors.background,
              primaryColor: AppColors.primary,
              colorScheme: const ColorScheme.dark(
                primary: AppColors.primary,
                surface: AppColors.appBarBackground,
              ),
              textSelectionTheme: TextSelectionThemeData(
                cursorColor: AppColors.primary,
                selectionColor: AppColors.primary.withAlpha(100),
                selectionHandleColor: AppColors.primary,
              ),
              splashFactory: InkSparkle.splashFactory,
              useMaterial3: true,
              visualDensity: VisualDensity.adaptivePlatformDensity,
              fontFamily: 'Roboto',
            ),
            home: const _AppInit(child: HomePage()),
          ),
        );
      },
    );
  }
}

class _AppInit extends StatefulWidget {
  final Widget child;
  const _AppInit({required this.child});

  @override
  State<_AppInit> createState() => _AppInitState();
}

class _AppInitState extends State<_AppInit> {
  StreamSubscription<List<String>>? _externalFilesSubscription;

  @override
  void initState() {
    super.initState();
    final cubit = context.read<TransferCubit>();
    unawaited(
      AndroidShareIntakeService.init(
        onPathsReceived: (paths) =>
            cubit.addSelectedPaths(paths, showLoading: false),
        onAddingChanged: cubit.setExternalShareAdding,
        onCopyError: cubit.reportShareCopyError,
        isClosed: () => cubit.isClosed,
      ),
    );

    _externalFilesSubscription = DesktopIntegrationService.fileStream.listen((
      paths,
    ) {
      if (mounted) {
        context.read<TransferCubit>().addExternalFiles(paths);
      }
    });
    DesktopIntegrationService.flushPendingArgs();
  }

  @override
  void dispose() {
    _externalFilesSubscription?.cancel();
    if (Platform.isAndroid) {
      unawaited(AndroidShareIntakeService.dispose());
    }
    if (Platform.isWindows) {
      DesktopIntegrationService.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
