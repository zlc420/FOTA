#include "flutter_window.h"

#include <windows.h>
#include <commdlg.h>
#include <objbase.h>
#include <objidl.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <wincodec.h>

#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <cwchar>
#include <fstream>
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
constexpr UINT kDirPickerDoneMessage = WM_APP + 102;
constexpr UINT kFilePickerDoneMessage = WM_APP + 103;
constexpr UINT kTrayIconId = 1;
constexpr int kQuickSendHotkeyId = 1001;
constexpr UINT_PTR kMenuOpenId = 2001;
constexpr UINT_PTR kMenuQuickSendId = 2002;
constexpr UINT_PTR kMenuQuitId = 2003;
constexpr ULONG_PTR kCopyDataShareFilesMagic = 0x464F5441;  // 'FOTA'
constexpr size_t kMaxBatchFiles = 20;
constexpr int64_t kMaxFileBytes = 64LL * 1024LL * 1024LL * 1024LL;  // 64 GiB (LAN)
constexpr int64_t kMaxClipboardImageBytes = 64LL * 1024LL * 1024LL;  // 64 MiB in-memory PNG/DIB guard
constexpr DWORD kScreenIdleThresholdMs = 15000;
constexpr int kMaxTempRecursionDepth = 16;

struct DirPickerCompletion {
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  std::string chosen_utf8;
};

struct FilePickerCompletion {
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  flutter::EncodableValue response_val;
  bool size_exceeded = false;
};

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

std::wstring ResolveFotaTempCacheDirWide() {
  wchar_t temp_buf[MAX_PATH + 1] = {};
  DWORD len = ::GetTempPathW(static_cast<DWORD>(MAX_PATH + 1), temp_buf);
  if (len == 0 || len > static_cast<DWORD>(MAX_PATH)) {
    return std::wstring();
  }
  std::wstring dir(temp_buf, static_cast<size_t>(len));
  if (!dir.empty() && dir.back() != L'\\' && dir.back() != L'/') {
    dir.push_back(L'\\');
  }
  dir += L"FOTA";
  return dir;
}

int64_t ComputeDirectoryBytesWin32(const std::wstring& dir, int depth) {
  if (dir.empty() || depth > kMaxTempRecursionDepth) {
    return 0;
  }
  DWORD attrs = ::GetFileAttributesW(dir.c_str());
  if (attrs == INVALID_FILE_ATTRIBUTES ||
      (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0 ||
      (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
    return 0;
  }

  std::wstring pattern = dir + L"\\*";
  WIN32_FIND_DATAW fd = {};
  HANDLE hfind = ::FindFirstFileW(pattern.c_str(), &fd);
  if (hfind == INVALID_HANDLE_VALUE) {
    return 0;
  }

  int64_t total = 0;
  do {
    if (std::wcscmp(fd.cFileName, L".") == 0 ||
        std::wcscmp(fd.cFileName, L"..") == 0) {
      continue;
    }
    if ((fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
      continue;
    }
    std::wstring child = dir + L"\\" + fd.cFileName;
    if ((fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      total += ComputeDirectoryBytesWin32(child, depth + 1);
    } else {
      ULARGE_INTEGER ul = {};
      ul.HighPart = fd.nFileSizeHigh;
      ul.LowPart = fd.nFileSizeLow;
      total += static_cast<int64_t>(ul.QuadPart);
    }
  } while (::FindNextFileW(hfind, &fd));

  ::FindClose(hfind);
  return total;
}

int64_t ClearDirectoryWin32(const std::wstring& dir, int depth,
                            bool remove_self) {
  if (dir.empty() || depth > kMaxTempRecursionDepth) {
    return 0;
  }
  DWORD attrs = ::GetFileAttributesW(dir.c_str());
  if (attrs == INVALID_FILE_ATTRIBUTES ||
      (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0 ||
      (attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
    return 0;
  }

  std::wstring pattern = dir + L"\\*";
  WIN32_FIND_DATAW fd = {};
  HANDLE hfind = ::FindFirstFileW(pattern.c_str(), &fd);
  if (hfind == INVALID_HANDLE_VALUE) {
    return 0;
  }

  int64_t freed = 0;
  do {
    if (std::wcscmp(fd.cFileName, L".") == 0 ||
        std::wcscmp(fd.cFileName, L"..") == 0) {
      continue;
    }
    if ((fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
      continue;
    }
    std::wstring child = dir + L"\\" + fd.cFileName;
    if ((fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
      freed += ClearDirectoryWin32(child, depth + 1, /*remove_self=*/true);
    } else {
      ULARGE_INTEGER ul = {};
      ul.HighPart = fd.nFileSizeHigh;
      ul.LowPart = fd.nFileSizeLow;
      int64_t file_bytes = static_cast<int64_t>(ul.QuadPart);
      if (::DeleteFileW(child.c_str()) != FALSE) {
        freed += file_bytes;
      }
    }
  } while (::FindNextFileW(hfind, &fd));

  ::FindClose(hfind);
  if (remove_self) {
    ::RemoveDirectoryW(dir.c_str());
  }
  return freed;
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

        if (method == "isUserScreenIdle") {
          LASTINPUTINFO lii = {};
          lii.cbSize = static_cast<UINT>(sizeof(LASTINPUTINFO));
          bool idle = false;
          if (::GetLastInputInfo(&lii) != FALSE) {
            DWORD elapsed = ::GetTickCount() - lii.dwTime;
            idle = elapsed > kScreenIdleThresholdMs;
          }
          result->Success(flutter::EncodableValue(idle));
          return;
        }

        if (method == "isMainWindowVisible") {
          HWND hwnd = GetHandle();
          bool visible = (hwnd != nullptr) &&
                         (::IsWindowVisible(hwnd) != FALSE) &&
                         (::IsIconic(hwnd) == FALSE);
          result->Success(flutter::EncodableValue(visible));
          return;
        }

        if (method == "showTransferNotification") {
          std::string id;
          std::string title;
          std::string body;
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args != nullptr) {
            auto id_it = args->find(flutter::EncodableValue("id"));
            if (id_it != args->end()) {
              if (const auto* val = std::get_if<std::string>(&id_it->second)) {
                id = *val;
              }
            }
            auto title_it = args->find(flutter::EncodableValue("title"));
            if (title_it != args->end()) {
              if (const auto* val =
                      std::get_if<std::string>(&title_it->second)) {
                title = *val;
              }
            }
            auto body_it = args->find(flutter::EncodableValue("body"));
            if (body_it != args->end()) {
              if (const auto* val =
                      std::get_if<std::string>(&body_it->second)) {
                body = *val;
              }
            }
          }
          bool ok = ShowTransferNotification(id, title, body);
          result->Success(flutter::EncodableValue(ok));
          return;
        }

        if (method == "consumeNotificationTap") {
          if (pending_notification_id_.empty()) {
            result->Success(flutter::EncodableValue());
          } else {
            std::string id = std::move(pending_notification_id_);
            pending_notification_id_.clear();
            result->Success(flutter::EncodableValue(id));
          }
          return;
        }

        if (method == "pickReceiveDirectory") {
          {
            std::lock_guard<std::mutex> lock(bridge_state_->mutex);
            if (!bridge_state_->alive) {
              result->Success(flutter::EncodableValue());
              return;
            }
            if (bridge_state_->file_dialog_open) {
              result->Error("BUSY", "File or directory picker is already open");
              return;
            }
            bridge_state_->file_dialog_open = true;
          }

          HWND owner_hwnd = GetHandle();
          auto state = bridge_state_;
          flutter::MethodResult<flutter::EncodableValue>* raw_result =
              result.release();

          std::thread([owner_hwnd, state, raw_result]() {
            HRESULT com_hr =
                ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
            std::string chosen_utf8;

            if (SUCCEEDED(com_hr)) {
              IFileOpenDialog* dialog = nullptr;
              HRESULT hr = ::CoCreateInstance(
                  CLSID_FileOpenDialog, nullptr, CLSCTX_INPROC_SERVER,
                  IID_PPV_ARGS(&dialog));
              if (SUCCEEDED(hr) && dialog != nullptr) {
                DWORD options = 0;
                if (SUCCEEDED(dialog->GetOptions(&options))) {
                  dialog->SetOptions(options | FOS_PICKFOLDERS |
                                     FOS_FORCEFILESYSTEM | FOS_NOCHANGEDIR);
                }
                if (SUCCEEDED(dialog->Show(owner_hwnd))) {
                  IShellItem* item = nullptr;
                  if (SUCCEEDED(dialog->GetResult(&item)) && item != nullptr) {
                    PWSTR psz_path = nullptr;
                    if (SUCCEEDED(item->GetDisplayName(SIGDN_FILESYSPATH,
                                                       &psz_path)) &&
                        psz_path != nullptr) {
                      chosen_utf8 = Utf8FromUtf16(psz_path);
                      ::CoTaskMemFree(psz_path);
                    }
                    item->Release();
                  }
                }
                dialog->Release();
              }
              ::CoUninitialize();
            }

            auto* completion = new DirPickerCompletion();
            completion->result.reset(raw_result);
            completion->chosen_utf8 = std::move(chosen_utf8);

            bool should_post = false;
            {
              std::lock_guard<std::mutex> lock(state->mutex);
              state->file_dialog_open = false;
              should_post = state->alive && (owner_hwnd != nullptr);
            }

            if (should_post) {
              if (::PostMessageW(owner_hwnd, kDirPickerDoneMessage, 0,
                                 reinterpret_cast<LPARAM>(completion)) ==
                  FALSE) {
                delete completion;
              }
            } else {
              delete completion;
            }
          }).detach();
          return;
        }

        if (method == "describeReceiveDirectory") {
          std::string custom;
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args != nullptr) {
            auto it = args->find(flutter::EncodableValue("custom"));
            if (it != args->end()) {
              if (const auto* val = std::get_if<std::string>(&it->second)) {
                custom = *val;
              }
            }
          }
          if (!custom.empty()) {
            std::wstring wide_custom = Utf16FromUtf8(custom);
            DWORD attrs = wide_custom.empty()
                              ? INVALID_FILE_ATTRIBUTES
                              : ::GetFileAttributesW(wide_custom.c_str());
            if (attrs != INVALID_FILE_ATTRIBUTES &&
                (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
              result->Success(flutter::EncodableValue(custom));
              return;
            }
          }
          result->Success(
              flutter::EncodableValue(ResolveDefaultReceiveDirUtf8()));
          return;
        }

        if (method == "mirrorToCustomDirectory") {
          result->Success(flutter::EncodableValue());
          return;
        }

        if (method == "getNativeTempCacheBytes") {
          int64_t bytes =
              ComputeDirectoryBytesWin32(ResolveFotaTempCacheDirWide(), 0);
          result->Success(flutter::EncodableValue(bytes));
          return;
        }

        if (method == "clearNativeTempCache") {
          int64_t freed = ClearDirectoryWin32(ResolveFotaTempCacheDirWide(), 0,
                                              /*remove_self=*/false);
          result->Success(flutter::EncodableValue(freed));
          return;
        }

        if (method == "writeFileToClipboard") {
          std::string path;
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args != nullptr) {
            auto it = args->find(flutter::EncodableValue("path"));
            if (it != args->end()) {
              if (const auto* val = std::get_if<std::string>(&it->second)) {
                path = *val;
              }
            }
          }
          bool ok = !path.empty() && WriteFileToClipboard(path);
          result->Success(flutter::EncodableValue(ok));
          return;
        }

        if (method == "readClipboardPayload") {
          bool materialize_file = true;
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args != nullptr) {
            auto it = args->find(flutter::EncodableValue("materializeFile"));
            if (it != args->end()) {
              if (const auto* val = std::get_if<bool>(&it->second)) {
                materialize_file = *val;
              }
            }
          }
          result->Success(ReadClipboardPayload(materialize_file));
          return;
        }

        if (method == "pickFile") {
          bool image_only = false;
          const auto* args =
              std::get_if<flutter::EncodableMap>(call.arguments());
          if (args != nullptr) {
            auto kind_it = args->find(flutter::EncodableValue("kind"));
            if (kind_it != args->end()) {
              if (const auto* val =
                      std::get_if<std::string>(&kind_it->second)) {
                image_only = (*val == "image");
              }
            }
          }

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
          flutter::MethodResult<flutter::EncodableValue>* raw_result =
              result.release();

          std::thread([owner_hwnd, state, raw_result, image_only]() {
            HRESULT com_hr =
                ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

            std::vector<wchar_t> file_buf(32768, L'\0');
            OPENFILENAMEW ofn = {};
            ofn.lStructSize = sizeof(ofn);
            ofn.hwndOwner = owner_hwnd;
            ofn.lpstrFile = file_buf.data();
            ofn.nMaxFile = static_cast<DWORD>(file_buf.size());
            if (image_only) {
              // "图片文件 (*.png;*.jpg;*.jpeg;*.gif;*.webp;*.bmp;*.heic)" / "所有文件 (*.*)"
              ofn.lpstrFilter =
                  L"\u56FE\u7247\u6587\u4EF6 (*.png;*.jpg;*.jpeg;*.gif;*.webp;*.bmp;*.heic)\0"
                  L"*.png;*.jpg;*.jpeg;*.gif;*.webp;*.bmp;*.heic\0"
                  L"\u6240\u6709\u6587\u4EF6 (*.*)\0*.*\0";
            } else {
              ofn.lpstrFilter =
                  L"All Files (*.*)\0*.*\0"
                  L"Images (*.png;*.jpg;*.jpeg;*.gif;*.webp;*.bmp;*.heic)\0"
                  L"*.png;*.jpg;*.jpeg;*.gif;*.webp;*.bmp;*.heic\0";
            }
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

            auto* completion = new FilePickerCompletion();
            completion->result.reset(raw_result);
            completion->response_val = std::move(response_val);
            completion->size_exceeded = size_exceeded;

            bool should_post = false;
            {
              std::lock_guard<std::mutex> lock(state->mutex);
              state->file_dialog_open = false;
              should_post = state->alive && (owner_hwnd != nullptr);
            }

            if (should_post) {
              if (::PostMessageW(owner_hwnd, kFilePickerDoneMessage, 0,
                                 reinterpret_cast<LPARAM>(completion)) ==
                  FALSE) {
                delete completion;
              }
            } else {
              delete completion;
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

bool FlutterWindow::ShowTransferNotification(const std::string& id,
                                             const std::string& title,
                                             const std::string& body) {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return false;
  }
  if (!tray_added_) {
    AddTrayIcon();
  }
  if (!tray_added_) {
    return false;
  }

  std::wstring wtitle = Utf16FromUtf8(title);
  std::wstring wbody = Utf16FromUtf8(body);

  NOTIFYICONDATAW nid = {};
  nid.cbSize = sizeof(nid);
  nid.hWnd = hwnd;
  nid.uID = kTrayIconId;
  nid.uFlags = NIF_INFO;
  nid.dwInfoFlags = NIIF_INFO;
  wcsncpy_s(nid.szInfoTitle, wtitle.c_str(), _TRUNCATE);
  wcsncpy_s(nid.szInfo, wbody.c_str(), _TRUNCATE);

  BOOL ok = ::Shell_NotifyIconW(NIM_MODIFY, &nid);
  if (ok != FALSE) {
    last_notification_id_ = id;
    return true;
  }
  return false;
}

bool FlutterWindow::WriteFileToClipboard(const std::string& utf8_path) {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr || utf8_path.empty()) {
    return false;
  }
  std::wstring wide_path = Utf16FromUtf8(utf8_path);
  if (wide_path.empty()) {
    return false;
  }

  DWORD attrs = ::GetFileAttributesW(wide_path.c_str());
  if (attrs == INVALID_FILE_ATTRIBUTES ||
      (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
    return false;
  }

  bool opened = false;
  for (int attempt = 0; attempt < 5; ++attempt) {
    if (::OpenClipboard(hwnd) != FALSE) {
      opened = true;
      break;
    }
    if (attempt < 4) {
      ::Sleep(20);
    }
  }
  if (!opened) {
    return false;
  }

  if (::EmptyClipboard() == FALSE) {
    ::CloseClipboard();
    return false;
  }

  const size_t path_len = wide_path.size();
  const size_t total_bytes =
      sizeof(DROPFILES) + (path_len + 2) * sizeof(wchar_t);
  HGLOBAL hdrop = ::GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, total_bytes);
  if (hdrop == nullptr) {
    ::CloseClipboard();
    return false;
  }

  void* locked = ::GlobalLock(hdrop);
  if (locked == nullptr) {
    ::GlobalFree(hdrop);
    ::CloseClipboard();
    return false;
  }

  auto* df = static_cast<DROPFILES*>(locked);
  df->pFiles = static_cast<DWORD>(sizeof(DROPFILES));
  df->fWide = TRUE;
  auto* dest_chars = reinterpret_cast<wchar_t*>(
      static_cast<uint8_t*>(locked) + sizeof(DROPFILES));
  std::memcpy(dest_chars, wide_path.c_str(), path_len * sizeof(wchar_t));
  dest_chars[path_len] = L'\0';
  dest_chars[path_len + 1] = L'\0';
  ::GlobalUnlock(hdrop);

  if (::SetClipboardData(CF_HDROP, hdrop) == nullptr) {
    ::GlobalFree(hdrop);
    ::CloseClipboard();
    return false;
  }

  UINT drop_effect_fmt =
      ::RegisterClipboardFormatW(CFSTR_PREFERREDDROPEFFECT);
  if (drop_effect_fmt != 0) {
    HGLOBAL heffect =
        ::GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, sizeof(DWORD));
    if (heffect != nullptr) {
      void* eff_ptr = ::GlobalLock(heffect);
      if (eff_ptr != nullptr) {
        *static_cast<DWORD*>(eff_ptr) = DROPEFFECT_COPY;
        ::GlobalUnlock(heffect);
        if (::SetClipboardData(drop_effect_fmt, heffect) == nullptr) {
          ::GlobalFree(heffect);
        }
      } else {
        ::GlobalFree(heffect);
      }
    }
  }

  // Mark clipboard as written by FOTA itself so auto-sync never loops back.
  UINT self_fmt = ::RegisterClipboardFormatW(L"FOTA_SELF_CLIPBOARD");
  if (self_fmt != 0) {
    HGLOBAL hself = ::GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, 1);
    if (hself != nullptr) {
      void* p = ::GlobalLock(hself);
      if (p != nullptr) {
        *static_cast<uint8_t*>(p) = 1;
        ::GlobalUnlock(hself);
        if (::SetClipboardData(self_fmt, hself) == nullptr) {
          ::GlobalFree(hself);
        }
      } else {
        ::GlobalFree(hself);
      }
    }
  }

  // For image files, also place CF_DIB (and raw PNG if .png) on the clipboard
  // so Ctrl+V works directly in WeChat, Word, Chrome, Paint, Photoshop, etc.
  auto dot_pos = wide_path.rfind(L'.');
  std::wstring lower_ext;
  if (dot_pos != std::wstring::npos) {
    lower_ext = wide_path.substr(dot_pos);
    for (auto& ch : lower_ext) {
      if (ch >= L'A' && ch <= L'Z') ch = static_cast<wchar_t>(ch - L'A' + L'a');
    }
  }
  const bool is_image =
      (lower_ext == L".png" || lower_ext == L".jpg" || lower_ext == L".jpeg" ||
       lower_ext == L".bmp" || lower_ext == L".gif" || lower_ext == L".webp");
  if (is_image) {
    if (lower_ext == L".png") {
      std::ifstream png_in(wide_path, std::ios::binary | std::ios::ate);
      if (png_in) {
        const auto png_size = png_in.tellg();
        if (png_size > 0 && png_size <= kMaxClipboardImageBytes) {
          png_in.seekg(0, std::ios::beg);
          UINT png_fmt = ::RegisterClipboardFormatW(L"PNG");
          if (png_fmt != 0) {
            HGLOBAL hpng = ::GlobalAlloc(GMEM_MOVEABLE, static_cast<SIZE_T>(png_size));
            if (hpng != nullptr) {
              void* ptr = ::GlobalLock(hpng);
              if (ptr != nullptr &&
                  png_in.read(static_cast<char*>(ptr), png_size)) {
                ::GlobalUnlock(hpng);
                if (::SetClipboardData(png_fmt, hpng) == nullptr) {
                  ::GlobalFree(hpng);
                }
              } else {
                if (ptr != nullptr) ::GlobalUnlock(hpng);
                ::GlobalFree(hpng);
              }
            }
          }
        }
      }
    }

    // Decode image to 32bpp bottom-up CF_DIB via WIC.
    IWICImagingFactory* wic = nullptr;
    if (SUCCEEDED(::CoCreateInstance(CLSID_WICImagingFactory, nullptr,
                                     CLSCTX_INPROC_SERVER,
                                     IID_PPV_ARGS(&wic))) &&
        wic != nullptr) {
      IWICBitmapDecoder* decoder = nullptr;
      IWICBitmapFrameDecode* frame = nullptr;
      IWICFormatConverter* converter = nullptr;
      if (SUCCEEDED(wic->CreateDecoderFromFilename(
              wide_path.c_str(), nullptr, GENERIC_READ,
              WICDecodeMetadataCacheOnDemand, &decoder)) &&
          decoder != nullptr &&
          SUCCEEDED(decoder->GetFrame(0, &frame)) && frame != nullptr &&
          SUCCEEDED(wic->CreateFormatConverter(&converter)) &&
          converter != nullptr &&
          SUCCEEDED(converter->Initialize(
              frame, GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone,
              nullptr, 0.0, WICBitmapPaletteTypeCustom))) {
        UINT w = 0, h = 0;
        if (SUCCEEDED(converter->GetSize(&w, &h)) && w > 0 && h > 0 &&
            w <= 8192 && h <= 8192) {
          const size_t stride = static_cast<size_t>(w) * 4;
          const size_t pixel_bytes = stride * static_cast<size_t>(h);
          std::vector<uint8_t> top_down(pixel_bytes);
          if (SUCCEEDED(converter->CopyPixels(
                  nullptr, static_cast<UINT>(stride),
                  static_cast<UINT>(pixel_bytes), top_down.data()))) {
            const size_t dib_size = sizeof(BITMAPINFOHEADER) + pixel_bytes;
            HGLOBAL hdib = ::GlobalAlloc(GMEM_MOVEABLE, dib_size);
            if (hdib != nullptr) {
              void* dib_ptr = ::GlobalLock(hdib);
              if (dib_ptr != nullptr) {
                auto* bih = static_cast<BITMAPINFOHEADER*>(dib_ptr);
                std::memset(bih, 0, sizeof(BITMAPINFOHEADER));
                bih->biSize = sizeof(BITMAPINFOHEADER);
                bih->biWidth = static_cast<LONG>(w);
                bih->biHeight = static_cast<LONG>(h);  // bottom-up DIB
                bih->biPlanes = 1;
                bih->biBitCount = 32;
                bih->biCompression = BI_RGB;
                bih->biSizeImage = static_cast<DWORD>(pixel_bytes);
                auto* dst = static_cast<uint8_t*>(dib_ptr) + sizeof(BITMAPINFOHEADER);
                for (UINT row = 0; row < h; ++row) {
                  std::memcpy(dst + static_cast<size_t>(row) * stride,
                              top_down.data() + static_cast<size_t>(h - 1 - row) * stride,
                              stride);
                }
                ::GlobalUnlock(hdib);
                if (::SetClipboardData(CF_DIB, hdib) == nullptr) {
                  ::GlobalFree(hdib);
                }
              } else {
                ::GlobalFree(hdib);
              }
            }
          }
        }
      }
      if (converter != nullptr) converter->Release();
      if (frame != nullptr) frame->Release();
      if (decoder != nullptr) decoder->Release();
      wic->Release();
    }
  }

  ::CloseClipboard();
  suppress_clipboard_until_ = static_cast<uint64_t>(::GetTickCount64()) + 600ULL;
  return true;
}

flutter::EncodableValue FlutterWindow::ReadClipboardPayload(
    bool materialize_file) {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return flutter::EncodableValue();
  }

  bool opened = false;
  for (int attempt = 0; attempt < 5; ++attempt) {
    if (::OpenClipboard(hwnd) != FALSE) {
      opened = true;
      break;
    }
    if (attempt < 4) {
      ::Sleep(20);
    }
  }
  if (!opened) {
    return flutter::EncodableValue();
  }

  UINT self_fmt = ::RegisterClipboardFormatW(L"FOTA_SELF_CLIPBOARD");
  if (self_fmt != 0 && ::IsClipboardFormatAvailable(self_fmt) != FALSE) {
    ::CloseClipboard();
    flutter::EncodableMap self_map;
    self_map[flutter::EncodableValue("type")] = flutter::EncodableValue("self");
    return flutter::EncodableValue(self_map);
  }

  UINT png_fmt = ::RegisterClipboardFormatW(L"PNG");
  const bool has_png = (png_fmt != 0 && ::IsClipboardFormatAvailable(png_fmt) != FALSE);
  const bool has_dib = (::IsClipboardFormatAvailable(CF_DIB) != FALSE);
  const bool has_hdrop = (::IsClipboardFormatAvailable(CF_HDROP) != FALSE);

  if (has_hdrop) {
    if (!materialize_file) {
      ::CloseClipboard();
      return flutter::EncodableValue();
    }
    HANDLE h = ::GetClipboardData(CF_HDROP);
    std::vector<std::wstring> copied_files;
    if (h != nullptr) {
      HDROP hdrop = static_cast<HDROP>(h);
      UINT count = ::DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
      UINT limit = count < static_cast<UINT>(kMaxBatchFiles)
                       ? count
                       : static_cast<UINT>(kMaxBatchFiles);
      for (UINT i = 0; i < limit; ++i) {
        UINT len = ::DragQueryFileW(hdrop, i, nullptr, 0);
        if (len > 0 && len < 32768) {
          std::vector<wchar_t> buf(len + 1, L'\0');
          if (::DragQueryFileW(hdrop, i, buf.data(), len + 1) > 0) {
            copied_files.emplace_back(buf.data());
          }
        }
      }
    }
    ::CloseClipboard();

    flutter::EncodableList encoded_files;
    for (const auto& file_path : copied_files) {
      WIN32_FILE_ATTRIBUTE_DATA attr = {};
      if (::GetFileAttributesExW(file_path.c_str(), GetFileExInfoStandard,
                                 &attr) &&
          (attr.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
        ULARGE_INTEGER ul = {};
        ul.HighPart = attr.nFileSizeHigh;
        ul.LowPart = attr.nFileSizeLow;
        int64_t byte_size = static_cast<int64_t>(ul.QuadPart);
        if (byte_size >= 0 && byte_size <= kMaxFileBytes) {
          std::wstring base_name = ExtractBaseFileName(file_path);
          flutter::EncodableMap file_map;
          file_map[flutter::EncodableValue("path")] =
              flutter::EncodableValue(Utf8FromUtf16(file_path.c_str()));
          file_map[flutter::EncodableValue("name")] =
              flutter::EncodableValue(Utf8FromUtf16(base_name.c_str()));
          file_map[flutter::EncodableValue("size")] =
              flutter::EncodableValue(byte_size);
          encoded_files.push_back(flutter::EncodableValue(file_map));
        }
      }
    }
    if (!encoded_files.empty()) {
      flutter::EncodableMap result_map;
      result_map[flutter::EncodableValue("type")] =
          flutter::EncodableValue("files");
      result_map[flutter::EncodableValue("files")] =
          flutter::EncodableValue(encoded_files);
      return flutter::EncodableValue(result_map);
    }
    return flutter::EncodableValue();
  }

  if (has_png || has_dib) {
    if (!materialize_file) {
      ::CloseClipboard();
      flutter::EncodableMap probe_map;
      probe_map[flutter::EncodableValue("type")] =
          flutter::EncodableValue("image_available");
      return flutter::EncodableValue(probe_map);
    }

    // Copy raw bytes out of clipboard before closing it.
    std::vector<uint8_t> raw_png;
    std::vector<uint8_t> raw_dib;
    if (has_png) {
      HANDLE h = ::GetClipboardData(png_fmt);
      if (h != nullptr) {
        SIZE_T sz = ::GlobalSize(h);
        if (sz > 0 && static_cast<int64_t>(sz) <= kMaxClipboardImageBytes) {
          void* ptr = ::GlobalLock(h);
          if (ptr != nullptr) {
            raw_png.assign(static_cast<uint8_t*>(ptr),
                           static_cast<uint8_t*>(ptr) + sz);
            ::GlobalUnlock(h);
          }
        }
      }
    }
    if (raw_png.empty() && has_dib) {
      HANDLE h = ::GetClipboardData(CF_DIB);
      if (h != nullptr) {
        SIZE_T sz = ::GlobalSize(h);
        if (sz >= sizeof(BITMAPINFOHEADER) && sz <= 64ULL * 1024ULL * 1024ULL) {
          void* ptr = ::GlobalLock(h);
          if (ptr != nullptr) {
            raw_dib.assign(static_cast<uint8_t*>(ptr),
                           static_cast<uint8_t*>(ptr) + sz);
            ::GlobalUnlock(h);
          }
        }
      }
    }
    ::CloseClipboard();

    wchar_t temp_root[MAX_PATH] = {};
    if (::GetTempPathW(MAX_PATH, temp_root) == 0) {
      return flutter::EncodableValue();
    }
    std::wstring dir_path = std::wstring(temp_root) + L"fota_clip_read";
    ::CreateDirectoryW(dir_path.c_str(), nullptr);
    const uint64_t tick = ::GetTickCount64();

    std::wstring out_path;
    std::string out_mime = "image/png";
    std::string out_name;

    if (!raw_png.empty()) {
      out_name = "screenshot_" + std::to_string(tick) + ".png";
      out_path = dir_path + L"\\" + Utf16FromUtf8(out_name);
      std::ofstream f(out_path, std::ios::binary | std::ios::trunc);
      if (!f || !f.write(reinterpret_cast<const char*>(raw_png.data()),
                         static_cast<std::streamsize>(raw_png.size()))) {
        return flutter::EncodableValue();
      }
    } else if (!raw_dib.empty()) {
      // Build in-memory BMP stream (14-byte BITMAPFILEHEADER + CF_DIB) and
      // encode to compact PNG via WIC (falling back to .bmp if WIC fails).
      const auto* bih = reinterpret_cast<const BITMAPINFOHEADER*>(raw_dib.data());
      DWORD palette_colors = bih->biClrUsed;
      if (palette_colors == 0 && bih->biBitCount <= 8) {
        palette_colors = 1u << bih->biBitCount;
      }
      DWORD masks_bytes =
          (bih->biSize == sizeof(BITMAPINFOHEADER) &&
           bih->biCompression == BI_BITFIELDS)
              ? 12u
              : 0u;
      DWORD pixel_offset =
          static_cast<DWORD>(sizeof(BITMAPFILEHEADER)) + bih->biSize +
          masks_bytes + palette_colors * sizeof(RGBQUAD);
      if (pixel_offset > sizeof(BITMAPFILEHEADER) + raw_dib.size()) {
        pixel_offset = static_cast<DWORD>(sizeof(BITMAPFILEHEADER)) + bih->biSize;
      }

      BITMAPFILEHEADER bfh = {};
      bfh.bfType = 0x4D42;  // 'BM'
      bfh.bfSize = static_cast<DWORD>(sizeof(BITMAPFILEHEADER) + raw_dib.size());
      bfh.bfOffBits = pixel_offset;

      const size_t bmp_total = sizeof(BITMAPFILEHEADER) + raw_dib.size();
      bool encoded_png = false;
      out_name = "screenshot_" + std::to_string(tick) + ".png";
      out_path = dir_path + L"\\" + Utf16FromUtf8(out_name);

      HGLOBAL hmem = ::GlobalAlloc(GMEM_MOVEABLE, bmp_total);
      if (hmem != nullptr) {
        void* mptr = ::GlobalLock(hmem);
        if (mptr != nullptr) {
          std::memcpy(mptr, &bfh, sizeof(BITMAPFILEHEADER));
          std::memcpy(static_cast<uint8_t*>(mptr) + sizeof(BITMAPFILEHEADER),
                      raw_dib.data(), raw_dib.size());
          ::GlobalUnlock(hmem);
          IStream* bmp_stream = nullptr;
          if (SUCCEEDED(::CreateStreamOnHGlobal(hmem, TRUE, &bmp_stream)) &&
              bmp_stream != nullptr) {
            IWICImagingFactory* wic = nullptr;
            IWICBitmapDecoder* decoder = nullptr;
            IWICBitmapFrameDecode* frame = nullptr;
            IWICStream* out_stream = nullptr;
            IWICBitmapEncoder* encoder = nullptr;
            IWICBitmapFrameEncode* enc_frame = nullptr;
            if (SUCCEEDED(::CoCreateInstance(CLSID_WICImagingFactory, nullptr,
                                             CLSCTX_INPROC_SERVER,
                                             IID_PPV_ARGS(&wic))) &&
                wic != nullptr &&
                SUCCEEDED(wic->CreateDecoderFromStream(
                    bmp_stream, nullptr, WICDecodeMetadataCacheOnDemand,
                    &decoder)) &&
                decoder != nullptr &&
                SUCCEEDED(decoder->GetFrame(0, &frame)) && frame != nullptr &&
                SUCCEEDED(wic->CreateStream(&out_stream)) &&
                out_stream != nullptr &&
                SUCCEEDED(out_stream->InitializeFromFilename(
                    out_path.c_str(), GENERIC_WRITE)) &&
                SUCCEEDED(wic->CreateEncoder(GUID_ContainerFormatPng, nullptr,
                                             &encoder)) &&
                encoder != nullptr &&
                SUCCEEDED(encoder->Initialize(out_stream,
                                              WICBitmapEncoderNoCache)) &&
                SUCCEEDED(encoder->CreateNewFrame(&enc_frame, nullptr)) &&
                enc_frame != nullptr &&
                SUCCEEDED(enc_frame->Initialize(nullptr)) &&
                SUCCEEDED(enc_frame->WriteSource(frame, nullptr)) &&
                SUCCEEDED(enc_frame->Commit()) &&
                SUCCEEDED(encoder->Commit())) {
              encoded_png = true;
            }
            if (enc_frame != nullptr) enc_frame->Release();
            if (encoder != nullptr) encoder->Release();
            if (out_stream != nullptr) out_stream->Release();
            if (frame != nullptr) frame->Release();
            if (decoder != nullptr) decoder->Release();
            if (wic != nullptr) wic->Release();
            bmp_stream->Release();
          } else {
            ::GlobalFree(hmem);
          }
        } else {
          ::GlobalFree(hmem);
        }
      }

      if (!encoded_png) {
        ::DeleteFileW(out_path.c_str());
        if (static_cast<int64_t>(bmp_total) > kMaxClipboardImageBytes) {
          return flutter::EncodableValue();
        }
        out_name = "screenshot_" + std::to_string(tick) + ".bmp";
        out_mime = "image/bmp";
        out_path = dir_path + L"\\" + Utf16FromUtf8(out_name);
        std::ofstream f(out_path, std::ios::binary | std::ios::trunc);
        if (!f ||
            !f.write(reinterpret_cast<const char*>(&bfh),
                     sizeof(BITMAPFILEHEADER)) ||
            !f.write(reinterpret_cast<const char*>(raw_dib.data()),
                     static_cast<std::streamsize>(raw_dib.size()))) {
          return flutter::EncodableValue();
        }
      }
    } else {
      return flutter::EncodableValue();
    }

    WIN32_FILE_ATTRIBUTE_DATA attr = {};
    if (!::GetFileAttributesExW(out_path.c_str(), GetFileExInfoStandard, &attr)) {
      return flutter::EncodableValue();
    }
    ULARGE_INTEGER ul = {};
    ul.HighPart = attr.nFileSizeHigh;
    ul.LowPart = attr.nFileSizeLow;
    int64_t byte_size = static_cast<int64_t>(ul.QuadPart);
    if (byte_size <= 0 || byte_size > kMaxClipboardImageBytes) {
      ::DeleteFileW(out_path.c_str());
      return flutter::EncodableValue();
    }

    flutter::EncodableMap file_map;
    file_map[flutter::EncodableValue("type")] = flutter::EncodableValue("file");
    file_map[flutter::EncodableValue("path")] =
        flutter::EncodableValue(Utf8FromUtf16(out_path.c_str()));
    file_map[flutter::EncodableValue("name")] =
        flutter::EncodableValue(out_name);
    file_map[flutter::EncodableValue("mimeType")] =
        flutter::EncodableValue(out_mime);
    file_map[flutter::EncodableValue("size")] =
        flutter::EncodableValue(byte_size);
    return flutter::EncodableValue(file_map);
  }

  ::CloseClipboard();
  return flutter::EncodableValue();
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
      ::KillTimer(hwnd, 0xF07A01);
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

  if (message == kDirPickerDoneMessage) {
    std::unique_ptr<DirPickerCompletion> completion(
        reinterpret_cast<DirPickerCompletion*>(lparam));
    bool alive = false;
    if (bridge_state_) {
      std::lock_guard<std::mutex> lock(bridge_state_->mutex);
      alive = bridge_state_->alive;
    }
    if (alive && completion && completion->result) {
      if (completion->chosen_utf8.empty()) {
        completion->result->Success(flutter::EncodableValue());
      } else {
        completion->result->Success(
            flutter::EncodableValue(completion->chosen_utf8));
      }
    }
    return 0;
  }

  if (message == kFilePickerDoneMessage) {
    std::unique_ptr<FilePickerCompletion> completion(
        reinterpret_cast<FilePickerCompletion*>(lparam));
    bool alive = false;
    if (bridge_state_) {
      std::lock_guard<std::mutex> lock(bridge_state_->mutex);
      alive = bridge_state_->alive;
    }
    if (alive && completion && completion->result) {
      if (completion->size_exceeded) {
        completion->result->Error("FILE_TOO_LARGE",
                                  "Selected file exceeds size limit");
      } else {
        completion->result->Success(completion->response_val);
      }
    }
    return 0;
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
    if (tray_event == NIN_BALLOONUSERCLICK) {
      RestoreMainWindow();
      if (!last_notification_id_.empty()) {
        std::string tapped_id = std::move(last_notification_id_);
        last_notification_id_.clear();
        if (platform_channel_) {
          flutter::EncodableMap payload;
          payload[flutter::EncodableValue("id")] =
              flutter::EncodableValue(tapped_id);
          platform_channel_->InvokeMethod(
              "onNotificationTapped",
              std::make_unique<flutter::EncodableValue>(payload));
        } else {
          pending_notification_id_ = std::move(tapped_id);
        }
      }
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

  constexpr UINT_PTR kClipboardDebounceTimerId = 0xF07A01;
  constexpr UINT kClipboardDebounceMs = 80;

  if (message == WM_CLIPBOARDUPDATE) {
    if (static_cast<uint64_t>(::GetTickCount64()) < suppress_clipboard_until_) {
      ::KillTimer(hwnd, kClipboardDebounceTimerId);
      return 0;
    }
    ::SetTimer(hwnd, kClipboardDebounceTimerId, kClipboardDebounceMs, nullptr);
    return 0;
  }

  if (message == WM_TIMER && wparam == kClipboardDebounceTimerId) {
    ::KillTimer(hwnd, kClipboardDebounceTimerId);
    if (static_cast<uint64_t>(::GetTickCount64()) < suppress_clipboard_until_) {
      return 0;
    }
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
