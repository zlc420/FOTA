#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter_windows.h>
#include <windows.h>
#include <shellapi.h>

#include <string>
#include <vector>

#include "flutter_window.h"
#include "utils.h"

namespace {

constexpr ULONG_PTR kCopyDataShareFilesMagic = 0x464F5441;  // 'FOTA'
constexpr size_t kMaxCliSharedFiles = 20;

bool HasAutostartFlag() {
  int argc = 0;
  LPWSTR* argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (argv == nullptr) {
    return false;
  }
  bool found = false;
  for (int i = 1; i < argc; ++i) {
    const wchar_t* arg = argv[i];
    if (arg != nullptr && ::_wcsicmp(arg, L"--autostart") == 0) {
      found = true;
      break;
    }
  }
  ::LocalFree(argv);
  return found;
}

std::vector<std::string> CollectCliSharedFilesUtf8() {
  std::vector<std::string> files;
  int argc = 0;
  LPWSTR* argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (argv == nullptr) {
    return files;
  }
  for (int i = 1; i < argc && files.size() < kMaxCliSharedFiles; ++i) {
    const wchar_t* arg = argv[i];
    // Skip flags (including --autostart) so they are never forwarded via WM_COPYDATA.
    if (arg == nullptr || arg[0] == L'\0' || arg[0] == L'-') {
      continue;
    }
    DWORD needed = ::GetFullPathNameW(arg, 0, nullptr, nullptr);
    std::wstring resolved;
    if (needed > 1) {
      std::vector<wchar_t> buffer(static_cast<size_t>(needed), L'\0');
      DWORD written =
          ::GetFullPathNameW(arg, needed, buffer.data(), nullptr);
      if (written > 0 && written < needed) {
        resolved.assign(buffer.data(), static_cast<size_t>(written));
      }
    }
    const wchar_t* candidate = resolved.empty() ? arg : resolved.c_str();
    WIN32_FILE_ATTRIBUTE_DATA attr = {};
    if (::GetFileAttributesExW(candidate, GetFileExInfoStandard, &attr) &&
        (attr.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
      std::string utf8 = Utf8FromUtf16(candidate);
      if (!utf8.empty()) {
        files.push_back(std::move(utf8));
      }
    }
  }
  ::LocalFree(argv);
  return files;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  const bool start_hidden_autostart = HasAutostartFlag();
  std::vector<std::string> cli_shared_files = CollectCliSharedFilesUtf8();

  // Single-instance guard: launching FOTA again (for example from the desktop
  // shortcut or Explorer "Send to -> FOTA" while the first instance is hidden
  // in the tray) must not start a second process that competes for the LAN
  // HTTP/UDP ports. Forward any shared file paths via WM_COPYDATA and surface
  // the existing window.
  // "FOTA" localized title encoded via explicit UTF-16 code units so the Win32
  // title bar and single-instance lookup never suffer code-page mojibake.
  constexpr wchar_t kWindowTitle[] = L"FOTA \u9694\u7A7A\u4F20\u9001";

  HANDLE single_instance_mutex = ::CreateMutexW(
      nullptr, TRUE, L"Local\\FOTA_ClipboardSync_SingleInstance_v1");
  if (single_instance_mutex != nullptr &&
      ::GetLastError() == ERROR_ALREADY_EXISTS) {
    if (start_hidden_autostart && cli_shared_files.empty()) {
      ::CloseHandle(single_instance_mutex);
      return EXIT_SUCCESS;
    }
    const UINT activate_message =
        ::RegisterWindowMessageW(L"FOTA_ACTIVATE_EXISTING_INSTANCE_v1");
    std::string payload;
    for (size_t i = 0; i < cli_shared_files.size(); ++i) {
      if (i > 0) {
        payload.push_back('\n');
      }
      payload.append(cli_shared_files[i]);
    }

    bool took_ownership = false;
    bool delivered = false;
    // Wait up to ~6s for a still-starting primary instance to register its
    // window and accept WM_COPYDATA; if that instance exits and releases the
    // mutex meanwhile, take ownership and run as the primary instance so
    // shared files are never dropped.
    for (int attempt = 0; attempt < 60; ++attempt) {
      HWND existing =
          ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", kWindowTitle);
      if (existing != nullptr) {
        DWORD existing_pid = 0;
        ::GetWindowThreadProcessId(existing, &existing_pid);
        if (existing_pid != 0) {
          ::AllowSetForegroundWindow(existing_pid);
        }
        if (!payload.empty()) {
          COPYDATASTRUCT cds = {};
          cds.dwData = kCopyDataShareFilesMagic;
          cds.cbData = static_cast<DWORD>(payload.size());
          cds.lpData = payload.data();
          DWORD_PTR send_result = 0;
          LRESULT lr = ::SendMessageTimeoutW(
              existing, WM_COPYDATA, 0, reinterpret_cast<LPARAM>(&cds),
              SMTO_ABORTIFHUNG | SMTO_BLOCK, 3000, &send_result);
          if (lr != 0 && send_result == TRUE) {
            if (activate_message != 0) {
              ::PostMessageW(existing, activate_message, 0, 0);
            }
            delivered = true;
            break;
          }
        } else {
          if (activate_message != 0) {
            ::PostMessageW(existing, activate_message, 0, 0);
          }
          delivered = true;
          break;
        }
      }

      DWORD wait_rc = ::WaitForSingleObject(single_instance_mutex, 100);
      if (wait_rc == WAIT_OBJECT_0 || wait_rc == WAIT_ABANDONED) {
        took_ownership = true;
        break;
      }
    }

    if (!took_ownership) {
      ::CloseHandle(single_instance_mutex);
      return delivered ? EXIT_SUCCESS : EXIT_FAILURE;
    }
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

    int logical_left = 0;
    if (work_area.left > 0) {
      logical_left = static_cast<int>(
          (static_cast<double>(work_area.left) / scale) + 0.999999);
    }
    int logical_top = 0;
    if (work_area.top > 0) {
      logical_top = static_cast<int>(
          (static_cast<double>(work_area.top) / scale) + 0.999999);
    }
    int max_logical_right =
        static_cast<int>(static_cast<double>(work_area.right) / scale);
    int max_logical_bottom =
        static_cast<int>(static_cast<double>(work_area.bottom) / scale);
    int logical_w = max_logical_right - logical_left;
    int logical_h = max_logical_bottom - logical_top;

    if (logical_w > 0 && static_cast<int>(win_width) > logical_w) {
      win_width = static_cast<unsigned int>(logical_w);
    }
    if (logical_h > 0) {
      int target_h = (logical_h > 64) ? (logical_h - 32) : logical_h;
      if (target_h > 760) {
        target_h = 760;
      }
      if (target_h > logical_h) {
        target_h = logical_h;
      }
      if (target_h > 0) {
        win_height = static_cast<unsigned int>(target_h);
      }
    }

    int cx = logical_left + (logical_w - static_cast<int>(win_width)) / 2;
    int cy = logical_top + (logical_h - static_cast<int>(win_height)) / 2;
    if (cx < logical_left) {
      cx = logical_left;
    }
    if (cy < logical_top) {
      cy = logical_top;
    }
    origin_x = static_cast<unsigned int>(cx > 0 ? cx : 0);
    origin_y = static_cast<unsigned int>(cy > 0 ? cy : 0);
  }

  FlutterWindow window(project);
  if (start_hidden_autostart && cli_shared_files.empty()) {
    window.SetStartHidden(true);
  }
  if (!cli_shared_files.empty()) {
    window.EnqueueInitialSharedFiles(std::move(cli_shared_files));
  }
  Win32Window::Point origin(origin_x, origin_y);
  Win32Window::Size size(win_width, win_height);
  if (!window.Create(kWindowTitle, origin, size)) {
    ::CoUninitialize();
    if (single_instance_mutex != nullptr) {
      ::CloseHandle(single_instance_mutex);
    }
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  if (single_instance_mutex != nullptr) {
    ::CloseHandle(single_instance_mutex);
  }
  return EXIT_SUCCESS;
}
