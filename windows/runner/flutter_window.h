#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <ole2.h>

#include <atomic>
#include <memory>

#include "win32_window.h"

// A window that hosts a Flutter view with native frameless window controls,
// OLE file drag-and-drop, clipboard image paste, and Win32 DPAPI helpers.
class FlutterWindow : public Win32Window {
 public:
  static constexpr UINT kWmRestoreFromTray = WM_APP + 102;

  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  void SetupWindowChannel();
  void RegisterFileDropTargets();
  void RevokeFileDropTargets();
  bool EnsureTrayIcon();
  void RemoveTrayIcon();
  bool ShowTrayNotificationWide(const std::wstring& title_w,
                                const std::wstring& body_w);
  bool ShowTrayNotification(const std::string& title_utf8,
                            const std::string& body_utf8);
  void RestoreFromTray();
  void ShowTrayContextMenu();

  flutter::DartProject project_;
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      window_channel_;
  IDropTarget* drop_target_parent_ = nullptr;
  IDropTarget* drop_target_child_ = nullptr;
  std::shared_ptr<std::atomic<bool>> drop_alive_ =
      std::make_shared<std::atomic<bool>>(true);
  HWND drop_parent_hwnd_ = nullptr;
  HWND drop_child_hwnd_ = nullptr;
  int drag_enter_count_ = 0;
  bool last_maximized_ = false;
  bool tray_icon_added_ = false;
  bool temporary_tray_icon_ = false;
  bool was_maximized_before_tray_ = false;
  bool minimize_to_tray_ = false;
  bool force_quit_ = false;
  bool tray_hide_hint_shown_ = false;
  UINT taskbar_created_msg_ = 0;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
