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
  static bool _startupConfigured = false;

  static bool get _isDesktop =>
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  /// Resolves the app's native desktop [Window], caching the first resolved
  /// handle so background/minimized restore calls still work on Windows when
  /// `GetActiveWindow()` returns null.
  static Window? resolveWindow() {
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

  /// Applies startup window geometry, hidden title bar, minimum size, and focus.
  /// Returns `true` once the native window has been configured.
  static bool configureStartupWindow({
    required Size size,
    required Size minimumSize,
    required String title,
    required Color backgroundColor,
    bool center = true,
    bool skipTaskbar = false,
  }) {
    if (!_isDesktop) return true;
    if (_startupConfigured) return true;
    final window = resolveWindow();
    if (window == null) return false;

    try {
      window.titleBarStyle = TitleBarStyle.hidden;
      window.title = title;
      window.backgroundColor = backgroundColor.toNative();
      window.isVisibleInTaskbar = !skipTaskbar;
      window.setSize(size.toNative(), false);
      window.minimumSize = minimumSize.toNative();
      if (center) {
        window.center();
      }
      window.show();
      window.focus();
      _startupConfigured = true;
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Ensures startup configuration runs even on runners (like Win32) whose
  /// native HWND becomes active only after the first Flutter frame.
  static void scheduleStartupConfiguration({
    required Size size,
    required Size minimumSize,
    required String title,
    required Color backgroundColor,
    bool center = true,
    bool skipTaskbar = false,
  }) {
    if (!_isDesktop) return;
    bool tryApply() => configureStartupWindow(
      size: size,
      minimumSize: minimumSize,
      title: title,
      backgroundColor: backgroundColor,
      center: center,
      skipTaskbar: skipTaskbar,
    );

    if (tryApply()) return;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (tryApply()) return;
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 50), () {
          tryApply();
        }),
      );
    });
  }

  /// Focuses the desktop window after native modal dialogs close (Inv-8).
  static Future<void> focus() async {
    final window = resolveWindow();
    if (window == null) return;
    try {
      window.focus();
    } catch (_) {}
  }

  /// Restores (if minimized) and brings the desktop window to the foreground,
  /// using a brief always-on-top pulse to bypass Windows focus-stealing locks.
  static Future<void> bringToFront() async {
    final window = resolveWindow();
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
