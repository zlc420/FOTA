#include "flutter_window.h"

#include <windows.h>
#include <commdlg.h>
#include <objbase.h>
#include <objidl.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>

#include <flutter/standard_method_codec.h>

#include <cstdint>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"
#include "utils.h"

namespace {

constexpr char kPlatformChannelName[] = "com.fota.fota_app/platform";
constexpr UINT kTrayCallbackMessage = WM_APP + 101;
constexpr UINT kTrayIconId = 1;
constexpr int kQuickSendHotkeyId = 1001;
constexpr UINT_PTR kMenuOpenId = 2001;
constexpr UINT_PTR kMenuQuickSendId = 2002;
constexpr UINT_PTR kMenuQuitId = 2003;
constexpr ULONG_PTR kCopyDataShareFilesMagic = 0x464F5441;  // 'FOTA'
constexpr size_t kMaxBatchFiles = 20;
constexpr int64_t kMaxFileBytes = 20LL * 1024LL * 1024LL;  // 20 MiB

std::wstring Utf16FromUtf8(const std::string& utf8) {
  if (utf8.empty()) {
    return std::wstring();
  }
  int target_len = ::MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
      static_cast<int>(utf8.size()), nullptr, 0);
  if (target_len <= 0) {
    return std::wstring();
  }
  std::wstring out(static_cast<size_t>(target_len), L'\0');
  int converted = ::MultiByteToWideChar(
      CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
      static_cast<int>(utf8.size()), out.data(), target_len);
  if (converted <= 0) {
    return std::wstring();
  }
  return out;
}

std::string ResolveDefaultReceiveDirUtf8() {
  PWSTR downloads_raw = nullptr;
  HRESULT hr = ::SHGetKnownFolderPath(FOLDERID_Downloads, KF_FLAG_DEFAULT,
                                      nullptr, &downloads_raw);
  if (SUCCEEDED(hr) && downloads_raw != nullptr) {
    std::wstring path(downloads_raw);
    ::CoTaskMemFree(downloads_raw);
    if (!path.empty()) {
      path += L"\\FOTA";
      return Utf8FromUtf16(path.c_str());
    }
  }

  PWSTR local_app_data = nullptr;
  hr = ::SHGetKnownFolderPath(FOLDERID_LocalAppData, KF_FLAG_DEFAULT, nullptr,
                              &local_app_data);
  if (SUCCEEDED(hr) && local_app_data != nullptr) {
    std::wstring path(local_app_data);
    ::CoTaskMemFree(local_app_data);
    if (!path.empty()) {
      path += L"\\FOTA\\Received";
      return Utf8FromUtf16(path.c_str());
    }
  }
  return std::string();
}

std::wstring ExtractBaseFileName(const std::wstring& full_path) {
  size_t pos = full_path.find_last_of(L"\\/");
  if (pos == std::wstring::npos) {
    return full_path;
  }
  return full_path.substr(pos + 1);
}

bool BuildSharedFileMapFromWidePath(const std::wstring& wide_path,
                                    flutter::EncodableMap* out_map,
                                    bool* out_too_large) {
  if (out_too_large != nullptr) {
    *out_too_large = false;
  }
  if (wide_path.empty() || out_map == nullptr) {
    return false;
  }
  WIN32_FILE_ATTRIBUTE_DATA attr = {};
  if (!::GetFileAttributesExW(wide_path.c_str(), GetFileExInfoStandard,
                              &attr) ||
      (attr.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
    return false;
  }
  ULARGE_INTEGER ul = {};
  ul.HighPart = attr.nFileSizeHigh;
  ul.LowPart = attr.nFileSizeLow;
  int64_t byte_size = static_cast<int64_t>(ul.QuadPart);
  if (byte_size < 0 || byte_size > kMaxFileBytes) {
    if (out_too_large != nullptr && byte_size > kMaxFileBytes) {
      *out_too_large = true;
    }
    return false;
  }
  std::wstring base_name = ExtractBaseFileName(wide_path);
  flutter::EncodableMap file_map;
  file_map[flutter::EncodableValue("path")] =
      flutter::EncodableValue(Utf8FromUtf16(wide_path.c_str()));
  file_map[flutter::EncodableValue("name")] =
      flutter::EncodableValue(Utf8FromUtf16(base_name.c_str()));
  file_map[flutter::EncodableValue("size")] =
      flutter::EncodableValue(byte_size);
  *out_map = std::move(file_map);
  return true;
}

std::string ResolveNativeComputerNameUtf8() {
  DWORD size = 0;
  ::GetComputerNameExW(ComputerNamePhysicalDnsHostname, nullptr, &size);
  if (size > 1) {
    std::vector<wchar_t> buf(size, L'\0');
    if (::GetComputerNameExW(ComputerNamePhysicalDnsHostname, buf.data(),
                             &size) &&
        buf[0] != L'\0') {
      return Utf8FromUtf16(buf.data());
    }
  }
  wchar_t fallback[MAX_COMPUTERNAME_LENGTH + 1] = {};
  DWORD fb_size = MAX_COMPUTERNAME_LENGTH + 1;
  if (::GetComputerNameW(fallback, &fb_size) && fallback[0] != L'\0') {
    return Utf8FromUtf16(fallback);
  }
  return std::string();
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project),
      bridge_state_(std::make_shared<BridgeSharedState>()) {}

FlutterWindow::~FlutterWindow() {}

void FlutterWindow::EnqueueInitialSharedFiles(
    std::vector<std::string> utf8_paths) {
  EnqueueSharedFilePathsUtf8(utf8_paths, /*notify_flutter=*/false);
}

void FlutterWindow::SetStartHidden(bool hidden) {
  start_hidden_ = hidden;
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  // Note: Win32Window::Create() invokes Destroy() -> OnDestroy() before OnCreate(),
  // so we must allocate a fresh live BridgeSharedState here for the new window.
  bridge_state_ = std::make_shared<BridgeSharedState>();
  is_quitting_ = false;

  RECT frame = GetClientArea();

  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetupPlatformChannel();
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  taskbar_created_message_ = ::RegisterWindowMessageW(L"TaskbarCreated");
  activate_instance_message_ =
      ::RegisterWindowMessageW(L"FOTA_ACTIVATE_EXISTING_INSTANCE_v1");
  AddTrayIcon();
  EnsureSendToShortcut();
  ::DragAcceptFiles(GetHandle(), TRUE);
  drag_accept_enabled_ = true;
  // Event-driven clipboard monitoring (WM_CLIPBOARDUPDATE) so copied text can
  // be synchronized to paired devices without polling.
  clipboard_listener_added_ =
      ::AddClipboardFormatListener(GetHandle()) != FALSE;

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    if (this->start_hidden_) {
      HWND hwnd = this->GetHandle();
      if (hwnd != nullptr) {
        ::ShowWindow(hwnd, SW_HIDE);
      }
    } else {
      this->Show();
    }
  });
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::SetupPlatformChannel() {
  platform_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), kPlatformChannelName,
          &flutter::StandardMethodCodec::GetInstance());

  platform_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const std::string& method = call.method_name();

        if (method == "getNativeDeviceName") {
          std::string name = ResolveNativeComputerNameUtf8();
          if (name.empty()) {
            result->Success(flutter::EncodableValue());
          } else {
            result->Success(flutter::EncodableValue(name));
          }
          return;
        }

        if (method == "configureDesktopIntegration") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args != nullptr) {
            auto tray_it =
                args->find(flutter::EncodableValue("minimizeToTray"));
            if (tray_it != args->end()) {
              if (const bool* val = std::get_if<bool>(&tray_it->second)) {
                minimize_to_tray_ = *val;
              }
            }
            auto hk_it =
                args->find(flutter::EncodableValue("enableGlobalHotkey"));
            if (hk_it != args->end()) {
              if (const bool* val = std::get_if<bool>(&hk_it->second)) {
                UpdateGlobalHotkey(*val);
              }
            }
          }
          result->Success(flutter::EncodableValue(true));
          return;
        }

        if (method == "configureAutoStart") {
          bool enabled = false;
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args != nullptr) {
            auto it = args->find(flutter::EncodableValue("enabled"));
            if (it != args->end()) {
              if (const bool* val = std::get_if<bool>(&it->second)) {
                enabled = *val;
              }
            }
          }
          bool ok = ConfigureWindowsAutoStart(enabled);
          result->Success(flutter::EncodableValue(ok));
          return;
        }

        if (method == "getDefaultReceiveDirectory") {
          std::string dir = ResolveDefaultReceiveDirUtf8();
          if (dir.empty()) {
            result->Success(flutter::EncodableValue());
          } else {
            result->Success(flutter::EncodableValue(dir));
          }
          return;
        }

        if (method == "exportReceivedFile") {
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args == nullptr) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          auto path_it = args->find(flutter::EncodableValue("sourcePath"));
          if (path_it == args->end()) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          const auto* utf8_path = std::get_if<std::string>(&path_it->second);
          if (utf8_path == nullptr || utf8_path->empty()) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          std::wstring wide_path = Utf16FromUtf8(*utf8_path);
          if (wide_path.empty()) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          WIN32_FILE_ATTRIBUTE_DATA attr = {};
          if (!::GetFileAttributesExW(wide_path.c_str(), GetFileExInfoStandard,
                                      &attr) ||
              (attr.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          PIDLIST_ABSOLUTE pidl = ::ILCreateFromPathW(wide_path.c_str());
          if (pidl == nullptr) {
            result->Success(flutter::EncodableValue(false));
            return;
          }
          HRESULT hr = ::SHOpenFolderAndSelectItems(pidl, 0, nullptr, 0);
          ::ILFree(pidl);
          result->Success(flutter::EncodableValue(SUCCEEDED(hr)));
          return;
        }

        if (method == "pickFile") {
          {
            std::lock_guard<std::mutex> lock(bridge_state_->mutex);
            if (!bridge_state_->alive) {
              result->Success(flutter::EncodableValue());
              return;
            }
            if (bridge_state_->file_dialog_open) {
              result->Error("BUSY", "File picker dialog is already open");
              return;
            }
            bridge_state_->file_dialog_open = true;
          }

          HWND owner_hwnd = GetHandle();
          auto state = bridge_state_;
          auto shared_result = std::shared_ptr<
              flutter::MethodResult<flutter::EncodableValue>>(
              std::move(result));

          std::thread([owner_hwnd, state, shared_result]() {
            HRESULT com_hr =
                ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

            std::vector<wchar_t> file_buf(32768, L'\0');
            OPENFILENAMEW ofn = {};
            ofn.lStructSize = sizeof(ofn);
            ofn.hwndOwner = owner_hwnd;
            ofn.lpstrFile = file_buf.data();
            ofn.nMaxFile = static_cast<DWORD>(file_buf.size());
            ofn.lpstrFilter =
                L"All Files (*.*)\0*.*\0Images (*.png;*.jpg;*.jpeg;*.webp;*.gif)\0*.png;*.jpg;*.jpeg;*.webp;*.gif\0";
            ofn.nFilterIndex = 1;
            ofn.Flags =
                OFN_PATHMUSTEXIST | OFN_FILEMUSTEXIST | OFN_NOCHANGEDIR;

            BOOL picked = ::GetOpenFileNameW(&ofn);

            flutter::EncodableValue response_val;
            bool size_exceeded = false;

            if (picked) {
              std::wstring chosen_path(file_buf.data());
              WIN32_FILE_ATTRIBUTE_DATA attr = {};
              if (::GetFileAttributesExW(chosen_path.c_str(),
                                         GetFileExInfoStandard, &attr) &&
                  (attr.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
                ULARGE_INTEGER ul = {};
                ul.HighPart = attr.nFileSizeHigh;
                ul.LowPart = attr.nFileSizeLow;
                int64_t byte_size = static_cast<int64_t>(ul.QuadPart);
                if (byte_size >= 0 && byte_size <= kMaxFileBytes) {
                  std::wstring base_name = ExtractBaseFileName(chosen_path);
                  flutter::EncodableMap file_map;
                  file_map[flutter::EncodableValue("path")] =
                      flutter::EncodableValue(
                          Utf8FromUtf16(chosen_path.c_str()));
                  file_map[flutter::EncodableValue("name")] =
                      flutter::EncodableValue(Utf8FromUtf16(base_name.c_str()));
                  file_map[flutter::EncodableValue("size")] =
                      flutter::EncodableValue(byte_size);
                  response_val = flutter::EncodableValue(file_map);
                } else {
                  size_exceeded = true;
                }
              }
            }

            if (SUCCEEDED(com_hr)) {
              ::CoUninitialize();
            }

            std::lock_guard<std::mutex> lock(state->mutex);
            state->file_dialog_open = false;
            if (state->alive) {
              if (size_exceeded) {
                shared_result->Error("FILE_TOO_LARGE",
                                     "Selected file exceeds 20 MiB limit");
              } else {
                shared_result->Success(response_val);
              }
            }
          }).detach();
          return;
        }

        if (method == "consumeSharedFiles") {
          flutter::EncodableList list;
          size_t too_large_count = 0;
          for (const auto& path : pending_shared_file_paths_) {
            flutter::EncodableMap file_map;
            bool too_large = false;
            if (BuildSharedFileMapFromWidePath(Utf16FromUtf8(path), &file_map,
                                               &too_large)) {
              list.emplace_back(std::move(file_map));
            } else if (too_large) {
              ++too_large_count;
            }
          }
          pending_shared_file_paths_.clear();
          if (too_large_count > 0 && platform_channel_) {
            std::string code =
                "FILE_TOO_LARGE:" + std::to_string(too_large_count);
            platform_channel_->InvokeMethod(
                "onShareIntakeRejected",
                std::make_unique<flutter::EncodableValue>(code));
          }
          result->Success(flutter::EncodableValue(list));
          return;
        }

        if (method == "consumeSharedFile") {
          while (!pending_shared_file_paths_.empty()) {
            std::string path = std::move(pending_shared_file_paths_.front());
            pending_shared_file_paths_.erase(
                pending_shared_file_paths_.begin());
            flutter::EncodableMap file_map;
            bool too_large = false;
            if (BuildSharedFileMapFromWidePath(Utf16FromUtf8(path), &file_map,
                                               &too_large)) {
              result->Success(flutter::EncodableValue(file_map));
              return;
            }
            if (too_large && platform_channel_) {
              platform_channel_->InvokeMethod(
                  "onShareIntakeRejected",
                  std::make_unique<flutter::EncodableValue>(
                      std::string("FILE_TOO_LARGE:1")));
            }
          }
          result->Success(flutter::EncodableValue());
          return;
        }

        if (method == "showMainWindow") {
          RestoreMainWindow();
          result->Success(flutter::EncodableValue(true));
          return;
        }

        result->NotImplemented();
      });

  if (!pending_shared_file_paths_.empty()) {
    platform_channel_->InvokeMethod(
        "onSharedFileAvailable", std::make_unique<flutter::EncodableValue>());
  }
}

void FlutterWindow::EnqueueSharedFilePathsUtf8(
    const std::vector<std::string>& utf8_paths, bool notify_flutter) {
  bool added_any = false;
  for (const auto& utf8_path : utf8_paths) {
    if (utf8_path.empty()) {
      continue;
    }
    std::wstring wide_path = Utf16FromUtf8(utf8_path);
    if (wide_path.empty()) {
      continue;
    }
    WIN32_FILE_ATTRIBUTE_DATA attr = {};
    if (!::GetFileAttributesExW(wide_path.c_str(), GetFileExInfoStandard,
                                &attr) ||
        (attr.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      continue;
    }
    if (pending_shared_file_paths_.size() >= kMaxBatchFiles) {
      pending_shared_file_paths_.erase(pending_shared_file_paths_.begin());
    }
    pending_shared_file_paths_.push_back(utf8_path);
    added_any = true;
  }
  if (added_any && notify_flutter && platform_channel_) {
    platform_channel_->InvokeMethod(
        "onSharedFileAvailable", std::make_unique<flutter::EncodableValue>());
  }
}

void FlutterWindow::EnsureSendToShortcut() {
  wchar_t exe_path[MAX_PATH] = {};
  DWORD exe_len = ::GetModuleFileNameW(nullptr, exe_path, MAX_PATH);
  if (exe_len == 0 || exe_len >= MAX_PATH) {
    return;
  }
  wchar_t sendto_dir[MAX_PATH] = {};
  if (FAILED(::SHGetFolderPathW(nullptr, CSIDL_SENDTO, nullptr,
                                SHGFP_TYPE_CURRENT, sendto_dir)) ||
      sendto_dir[0] == L'\0') {
    return;
  }
  std::wstring lnk_path(sendto_dir);
  // "\FOTA 隔空传送.lnk"
  lnk_path += L"\\FOTA \u9694\u7A7A\u4F20\u9001.lnk";

  IShellLinkW* shell_link = nullptr;
  HRESULT hr = ::CoCreateInstance(
      __uuidof(ShellLink), nullptr, CLSCTX_INPROC_SERVER,
      __uuidof(IShellLinkW), reinterpret_cast<void**>(&shell_link));
  if (FAILED(hr) || shell_link == nullptr) {
    return;
  }
  shell_link->SetPath(exe_path);
  std::wstring exe_wstr(exe_path);
  size_t slash = exe_wstr.find_last_of(L"\\/");
  if (slash != std::wstring::npos) {
    std::wstring work_dir = exe_wstr.substr(0, slash);
    shell_link->SetWorkingDirectory(work_dir.c_str());
  }
  // "通过 FOTA 隔空传送直接发送文件"
  shell_link->SetDescription(
      L"\u901A\u8FC7 FOTA \u9694\u7A7A\u4F20\u9001\u76F4\u63A5\u53D1\u9001\u6587\u4EF6");
  shell_link->SetIconLocation(exe_path, 0);

  IPersistFile* persist_file = nullptr;
  hr = shell_link->QueryInterface(
      __uuidof(IPersistFile), reinterpret_cast<void**>(&persist_file));
  if (SUCCEEDED(hr) && persist_file != nullptr) {
    persist_file->Save(lnk_path.c_str(), TRUE);
    persist_file->Release();
  }
  shell_link->Release();
}

bool FlutterWindow::ConfigureWindowsAutoStart(bool enable) {
  constexpr wchar_t kRunSubKey[] =
      L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
  constexpr wchar_t kRunValueName[] = L"FOTA";

  HKEY key = nullptr;
  LONG open_rc = ::RegCreateKeyExW(
      HKEY_CURRENT_USER, kRunSubKey, 0, nullptr, REG_OPTION_NON_VOLATILE,
      KEY_SET_VALUE, nullptr, &key, nullptr);
  if (open_rc != ERROR_SUCCESS || key == nullptr) {
    return false;
  }

  bool ok = false;
  if (enable) {
    std::vector<wchar_t> exe_buf(MAX_PATH, L'\0');
    DWORD exe_len = 0;
    for (;;) {
      exe_len = ::GetModuleFileNameW(
          nullptr, exe_buf.data(), static_cast<DWORD>(exe_buf.size()));
      if (exe_len == 0) {
        break;
      }
      if (exe_len < exe_buf.size() - 1) {
        break;
      }
      if (exe_buf.size() >= 32768) {
        exe_len = 0;
        break;
      }
      exe_buf.resize(exe_buf.size() * 2, L'\0');
    }
    if (exe_len > 0) {
      std::wstring cmd = L"\"";
      cmd.append(exe_buf.data(), static_cast<size_t>(exe_len));
      cmd.append(L"\" --autostart");
      const DWORD byte_len =
          static_cast<DWORD>((cmd.size() + 1) * sizeof(wchar_t));
      LONG set_rc = ::RegSetValueExW(
          key, kRunValueName, 0, REG_SZ,
          reinterpret_cast<const BYTE*>(cmd.c_str()), byte_len);
      ok = (set_rc == ERROR_SUCCESS);
    }
  } else {
    LONG del_rc = ::RegDeleteValueW(key, kRunValueName);
    ok = (del_rc == ERROR_SUCCESS || del_rc == ERROR_FILE_NOT_FOUND);
  }

  ::RegCloseKey(key);
  return ok;
}

void FlutterWindow::AddTrayIcon() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return;
  }

  NOTIFYICONDATAW nid = {};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  nid.uCallbackMessage = kTrayCallbackMessage;
  nid.hIcon = ::LoadIconW(::GetModuleHandleW(nullptr),
                          MAKEINTRESOURCEW(IDI_APP_ICON));
  if (nid.hIcon == nullptr) {
    nid.hIcon = ::LoadIconW(nullptr, IDI_APPLICATION);
  }
  // "FOTA 隔空传送"
  wcscpy_s(nid.szTip, L"FOTA \u9694\u7A7A\u4F20\u9001");

  if (::Shell_NotifyIconW(tray_added_ ? NIM_MODIFY : NIM_ADD, &nid)) {
    tray_added_ = true;
  }
}

void FlutterWindow::RemoveTrayIcon() {
  HWND hwnd = GetHandle();
  if (!tray_added_ || hwnd == nullptr) {
    return;
  }
  NOTIFYICONDATAW nid = {};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd;
  nid.uID = kTrayIconId;
  ::Shell_NotifyIconW(NIM_DELETE, &nid);
  tray_added_ = false;
}

void FlutterWindow::RestoreMainWindow() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return;
  }
  ::ShowWindow(hwnd, SW_SHOW);
  if (::IsIconic(hwnd)) {
    ::ShowWindow(hwnd, SW_RESTORE);
  }
  ::SetForegroundWindow(hwnd);
}

void FlutterWindow::ShowTrayContextMenu() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return;
  }

  HMENU menu = ::CreatePopupMenu();
  if (menu == nullptr) {
    return;
  }

  // "打开 FOTA 主界面"
  ::AppendMenuW(menu, MF_STRING, kMenuOpenId,
                L"\u6253\u5F00 FOTA \u4E3B\u754C\u9762");
  // "一键发送剪贴板 (Ctrl+Alt+S)" / "一键发送剪贴板"
  ::AppendMenuW(
      menu, MF_STRING, kMenuQuickSendId,
      hotkey_registered_
          ? L"\u4E00\u952E\u53D1\u9001\u526A\u8D34\u677F (Ctrl+Alt+S)"
          : L"\u4E00\u952E\u53D1\u9001\u526A\u8D34\u677F");
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  // "退出 FOTA"
  ::AppendMenuW(menu, MF_STRING, kMenuQuitId, L"\u9000\u51FA FOTA");

  POINT pt = {};
  ::GetCursorPos(&pt);
  ::SetForegroundWindow(hwnd);

  int selected = static_cast<int>(::TrackPopupMenu(
      menu,
      TPM_RIGHTBUTTON | TPM_BOTTOMALIGN | TPM_RETURNCMD | TPM_NONOTIFY,
      pt.x, pt.y, 0, hwnd, nullptr));
  ::PostMessageW(hwnd, WM_NULL, 0, 0);
  ::DestroyMenu(menu);

  if (selected == static_cast<int>(kMenuOpenId)) {
    RestoreMainWindow();
  } else if (selected == static_cast<int>(kMenuQuickSendId)) {
    if (platform_channel_) {
      platform_channel_->InvokeMethod(
          "onTrayQuickSend", std::make_unique<flutter::EncodableValue>());
    }
  } else if (selected == static_cast<int>(kMenuQuitId)) {
    is_quitting_ = true;
    UpdateGlobalHotkey(false);
    RemoveTrayIcon();
    ::DestroyWindow(hwnd);
  }
}

void FlutterWindow::UpdateGlobalHotkey(bool enable) {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return;
  }
  if (!enable) {
    if (hotkey_registered_) {
      ::UnregisterHotKey(hwnd, kQuickSendHotkeyId);
      hotkey_registered_ = false;
    }
    return;
  }
  if (!hotkey_registered_) {
    if (::RegisterHotKey(hwnd, kQuickSendHotkeyId,
                         MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, 'S')) {
      hotkey_registered_ = true;
    }
  }
}

void FlutterWindow::OnDestroy() {
  if (bridge_state_) {
    std::lock_guard<std::mutex> lock(bridge_state_->mutex);
    bridge_state_->alive = false;
  }
  UpdateGlobalHotkey(false);
  RemoveTrayIcon();
  HWND hwnd = GetHandle();
  if (drag_accept_enabled_) {
    if (hwnd != nullptr) {
      ::DragAcceptFiles(hwnd, FALSE);
    }
    drag_accept_enabled_ = false;
  }
  if (clipboard_listener_added_) {
    if (hwnd != nullptr) {
      ::RemoveClipboardFormatListener(hwnd);
    }
    clipboard_listener_added_ = false;
  }
  if (platform_channel_) {
    platform_channel_->SetMethodCallHandler(nullptr);
    platform_channel_.reset();
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_CLOSE && minimize_to_tray_ && !is_quitting_ &&
      tray_added_) {
    ::ShowWindow(hwnd, SW_HIDE);
    return 0;
  }

  if (message == WM_QUERYENDSESSION || message == WM_ENDSESSION) {
    is_quitting_ = true;
  }

  if (message == kTrayCallbackMessage) {
    UINT tray_event = LOWORD(lparam);
    if (tray_event == WM_LBUTTONUP || tray_event == WM_LBUTTONDBLCLK) {
      RestoreMainWindow();
      return 0;
    }
    if (tray_event == WM_RBUTTONUP || tray_event == WM_CONTEXTMENU) {
      ShowTrayContextMenu();
      return 0;
    }
  }

  if (message == WM_HOTKEY &&
      static_cast<int>(wparam) == kQuickSendHotkeyId) {
    if (platform_channel_) {
      platform_channel_->InvokeMethod(
          "onQuickSendHotkey", std::make_unique<flutter::EncodableValue>());
    }
    return 0;
  }

  if (message == WM_DROPFILES) {
    HDROP hdrop = reinterpret_cast<HDROP>(wparam);
    UINT count = ::DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
    if (count > static_cast<UINT>(kMaxBatchFiles)) {
      count = static_cast<UINT>(kMaxBatchFiles);
    }
    std::vector<std::string> dropped;
    dropped.reserve(count);
    for (UINT i = 0; i < count; ++i) {
      UINT len = ::DragQueryFileW(hdrop, i, nullptr, 0);
      if (len == 0) {
        continue;
      }
      std::wstring wpath(static_cast<size_t>(len) + 1, L'\0');
      UINT copied = ::DragQueryFileW(hdrop, i, wpath.data(), len + 1);
      if (copied > 0) {
        wpath.resize(copied);
        std::string utf8 = Utf8FromUtf16(wpath.c_str());
        if (!utf8.empty()) {
          dropped.push_back(std::move(utf8));
        }
      }
    }
    ::DragFinish(hdrop);
    if (!dropped.empty()) {
      EnqueueSharedFilePathsUtf8(dropped, /*notify_flutter=*/true);
    }
    return 0;
  }

  if (message == WM_COPYDATA) {
    const auto* cds = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
    if (cds != nullptr && cds->dwData == kCopyDataShareFilesMagic &&
        cds->lpData != nullptr && cds->cbData > 0 &&
        cds->cbData <= 64 * 1024) {
      std::string payload(static_cast<const char*>(cds->lpData),
                          static_cast<size_t>(cds->cbData));
      std::vector<std::string> forwarded;
      size_t start = 0;
      while (start < payload.size() && forwarded.size() < kMaxBatchFiles) {
        size_t nl = payload.find('\n', start);
        size_t end = (nl == std::string::npos) ? payload.size() : nl;
        if (end > start) {
          forwarded.push_back(payload.substr(start, end - start));
        }
        if (nl == std::string::npos) {
          break;
        }
        start = nl + 1;
      }
      if (!forwarded.empty()) {
        RestoreMainWindow();
        EnqueueSharedFilePathsUtf8(forwarded, /*notify_flutter=*/true);
      }
      return TRUE;
    }
  }

  if (activate_instance_message_ != 0 &&
      message == activate_instance_message_) {
    RestoreMainWindow();
    return 0;
  }

  if (message == WM_CLIPBOARDUPDATE) {
    if (platform_channel_) {
      platform_channel_->InvokeMethod(
          "onClipboardChanged", std::make_unique<flutter::EncodableValue>());
    }
    return 0;
  }

  if (taskbar_created_message_ != 0 && message == taskbar_created_message_) {
    tray_added_ = false;
    AddTrayIcon();
    return 0;
  }

  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
