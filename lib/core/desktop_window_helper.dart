import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:window_manager/window_manager.dart';

/// Bridges desktop window lifecycle actions to `window_manager` 0.7+'s
/// non-deprecated `nativeapi` [Window] / [WindowManager] API while staying
/// safe in headless unit/widget tests where native libraries are absent.
class DesktopWindowHelper {
  DesktopWindowHelper._();

  static Window? _cachedWindow;
  static bool _geometryConfigured = false;
  static bool _windowShown = false;

  static bool get _isDesktop =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  /// Resolves the app's native desktop [Window], caching the first resolved
  /// handle so background/minimized restore calls still work on Windows when
  /// `GetActiveWindow()` returns null.
  static Window? _resolveWindow() {
    if (!_isDesktop) return null;
    try {
      final current = WindowManager.instance.getCurrent();
      if (current != null) {
        _cachedWindow = current;
        return current;
      }
      if (_cachedWindow != null) {
        return _cachedWindow;
      }
      final all = WindowManager.instance.getAll();
      if (all.isNotEmpty) {
        _cachedWindow = all.first;
        return _cachedWindow;
      }
    } catch (_) {}
    return _cachedWindow;
  }

  /// Applies startup window geometry, hidden title bar, and minimum size.
  /// Set [showImmediately] to `false` when calling before `runApp()` so the
  /// native HWND stays hidden until Flutter paints its first frame.
  static bool configureStartupWindow({
    required Size size,
    required Size minimumSize,
    required String title,
    required Color backgroundColor,
    bool center = true,
    bool skipTaskbar = false,
    bool showImmediately = false,
  }) {
    if (!_isDesktop) return true;
    final window = _resolveWindow();
    if (window == null) return false;

    try {
      if (!_geometryConfigured) {
        window.titleBarStyle = TitleBarStyle.hidden;
        window.title = title;
        window.backgroundColor = backgroundColor.toNative();
        window.isVisibleInTaskbar = !skipTaskbar;
        window.setSize(size.toNative(), false);
        window.minimumSize = minimumSize.toNative();
        if (center) {
          window.center();
        }
        _geometryConfigured = true;
      }
      if (showImmediately && !_windowShown) {
        window.show();
        window.focus();
        _windowShown = true;
      }
      return showImmediately ? _windowShown : _geometryConfigured;
    } catch (_) {
      return false;
    }
  }

  /// Shows and focuses the native desktop window after the first Flutter frame
  /// has painted, also applying startup geometry if the HWND wasn't ready
  /// before `runApp()`.
  static void scheduleStartupConfiguration({
    required Size size,
    required Size minimumSize,
    required String title,
    required Color backgroundColor,
    bool center = true,
    bool skipTaskbar = false,
  }) {
    if (!_isDesktop) return;
    bool tryShow() => configureStartupWindow(
      size: size,
      minimumSize: minimumSize,
      title: title,
      backgroundColor: backgroundColor,
      center: center,
      skipTaskbar: skipTaskbar,
      showImmediately: true,
    );

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (tryShow()) return;
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 50), () {
          tryShow();
        }),
      );
    });
  }

  /// Focuses the desktop window after native modal dialogs close (Inv-8).
  static Future<void> focus() async {
    final window = _resolveWindow();
    if (window == null) return;
    try {
      window.focus();
    } catch (_) {}
  }

  /// Restores (if minimized) and brings the desktop window to the foreground,
  /// using a brief always-on-top pulse to bypass Windows focus-stealing locks.
  static Future<void> bringToFront() async {
    final window = _resolveWindow();
    if (window == null) return;
    try {
      if (window.isMinimized) {
        window.restore();
      }
      // Bypass Windows Focus Stealing Prevention
      window.isAlwaysOnTop = true;
      window.show();
      window.focus();
      await Future.delayed(const Duration(milliseconds: 100));
      window.isAlwaysOnTop = false;
    } catch (_) {}
  }
}
