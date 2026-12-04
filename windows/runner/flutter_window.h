#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <ole2.h>

#include <memory>

#include "win32_window.h"

// A window that hosts a Flutter view with native frameless window controls,
// OLE file drag-and-drop, clipboard image paste, and Win32 DPAPI helpers.
class FlutterWindow : public Win32Window {
 public:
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

  flutter::DartProject project_;
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      window_channel_;
  IDropTarget* drop_target_ = nullptr;
  HWND drop_parent_hwnd_ = nullptr;
  HWND drop_child_hwnd_ = nullptr;
  bool drag_active_ = false;
  bool last_maximized_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
