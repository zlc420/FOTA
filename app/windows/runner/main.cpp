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

  // Match mobile phone portrait proportions (~412x760 logical px) centered in
  // the primary monitor's work area so Windows and Android share an identical UI.
  unsigned int win_width = 412;
  unsigned int win_height = 740;
  unsigned int origin_x = 80;
  unsigned int origin_y = 40;

  RECT work_area = {};
  if (::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work_area, 0)) {
    const POINT primary_pt = {work_area.left, work_area.top};
    HMONITOR monitor =
        ::MonitorFromPoint(primary_pt, MONITOR_DEFAULTTOPRIMARY);
    UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
    double scale = (dpi > 0) ? (static_cast<double>(dpi) / 96.0) : 1.0;

    int logical_left = static_cast<int>(work_area.left / scale);
    int logical_top = static_cast<int>(work_area.top / scale);
    int logical_w =
        static_cast<int>((work_area.right - work_area.left) / scale);
    int logical_h =
        static_cast<int>((work_area.bottom - work_area.top) / scale);

    int max_fit_h = (logical_h > 48) ? (logical_h - 32) : 680;
    int target_h = (max_fit_h < 760) ? max_fit_h : 760;
    if (target_h < 480) {
      target_h = 480;
    }
    win_height = static_cast<unsigned int>(target_h);

    int cx = logical_left + (logical_w - static_cast<int>(win_width)) / 2;
    int cy = logical_top + (logical_h - static_cast<int>(win_height)) / 2;
    origin_x = static_cast<unsigned int>(cx > 0 ? cx : 0);
    origin_y = static_cast<unsigned int>(cy > 0 ? cy : 0);
  }

  FlutterWindow window(project);
  Win32Window::Point origin(origin_x, origin_y);
  Win32Window::Size size(win_width, win_height);
  if (!window.Create(L"FOTA 隔空传送", origin, size)) {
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
