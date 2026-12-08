#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>

#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "win32_window.h"

// Hosts the Flutter view and provides native Windows integration:
// - System tray icon (`Shell_NotifyIconW`) & minimize-to-tray on close
// - Global clipboard quick-send hotkey (`Ctrl+Alt+S`)
// - Native file picker (`GetOpenFileNameW`) & Downloads directory resolution
// - Clipboard change notifications (`AddClipboardFormatListener`) and
//   single-instance activation / `WM_COPYDATA` file forwarding
// - Explorer drag-and-drop (`WM_DROPFILES`) and `SendTo` shortcut registration
class FlutterWindow : public Win32Window {
 public:
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

  void EnqueueInitialSharedFiles(std::vector<std::string> utf8_paths);
  void SetStartHidden(bool hidden);

 protected:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  struct BridgeSharedState {
    std::mutex mutex;
    bool alive = true;
    bool file_dialog_open = false;
  };

  void SetupPlatformChannel();
  void EnqueueSharedFilePathsUtf8(const std::vector<std::string>& utf8_paths,
                                  bool notify_flutter);
  void EnsureSendToShortcut();
  bool ConfigureWindowsAutoStart(bool enable);
  void AddTrayIcon();
  void RemoveTrayIcon();
  void RestoreMainWindow();
  void ShowTrayContextMenu();
  void UpdateGlobalHotkey(bool enable);

  flutter::DartProject project_;
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      platform_channel_;
  std::shared_ptr<BridgeSharedState> bridge_state_;
  std::vector<std::string> pending_shared_file_paths_;

  UINT taskbar_created_message_ = 0;
  UINT activate_instance_message_ = 0;
  bool clipboard_listener_added_ = false;
  bool drag_accept_enabled_ = false;
  bool tray_added_ = false;
  bool hotkey_registered_ = false;
  bool minimize_to_tray_ = true;
  bool start_hidden_ = false;
  bool is_quitting_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
