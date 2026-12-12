#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter_windows.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  // Match AppConstants.windowWidth x windowHeight centered on the primary work area
  // in logical pixels (Win32Window::Create scales origin and size by monitor DPI).
  constexpr unsigned int kInitialWidth = 1100;
  constexpr unsigned int kInitialHeight = 700;
  unsigned int origin_x = 10;
  unsigned int origin_y = 10;
  RECT work_area{};
  if (::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work_area, 0)) {
    const POINT pt{work_area.left, work_area.top};
    HMONITOR monitor = ::MonitorFromPoint(pt, MONITOR_DEFAULTTOPRIMARY);
    const UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
    const double scale = dpi > 0 ? (dpi / 96.0) : 1.0;
    const double logical_left = work_area.left / scale;
    const double logical_top = work_area.top / scale;
    const double logical_w = (work_area.right - work_area.left) / scale;
    const double logical_h = (work_area.bottom - work_area.top) / scale;
    const double centered_x =
        logical_left + ((logical_w > kInitialWidth) ? (logical_w - kInitialWidth) / 2.0 : 0.0);
    const double centered_y =
        logical_top + ((logical_h > kInitialHeight) ? (logical_h - kInitialHeight) / 2.0 : 0.0);
    if (centered_x > 0.0) origin_x = static_cast<unsigned int>(centered_x);
    if (centered_y > 0.0) origin_y = static_cast<unsigned int>(centered_y);
  }
  Win32Window::Point origin(origin_x, origin_y);
  Win32Window::Size size(kInitialWidth, kInitialHeight);
  if (!window.Create(L"Daphq", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
