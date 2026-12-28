#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <ole2.h>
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

  // Single-instance guard: focus existing window instead of opening a duplicate
  // process that would compete on the local SQLite database.
  HANDLE single_instance_mutex = ::CreateMutexW(
      nullptr, TRUE, L"Local\\SimpleScheduleSingleInstanceMutex");
  if (single_instance_mutex != nullptr &&
      ::GetLastError() == ERROR_ALREADY_EXISTS) {
    HWND existing = ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW",
                                  L"\u7B80\u8BFE\u8868");
    if (existing != nullptr) {
      // WIN-02: Route wakeup through FlutterWindow::RestoreFromTray so
      // maximized state is restored and temporary tray icons are cleaned up.
      ::PostMessageW(existing, FlutterWindow::kWmRestoreFromTray, 0, 0);
      ::SetForegroundWindow(existing);
    }
    ::CloseHandle(single_instance_mutex);
    return EXIT_SUCCESS;
  }

  // Initialize OLE/COM so plugins and Win32 IDropTarget drag-and-drop work.
  // Pair OleInitialize / OleUninitialize strictly across every exit path.
  const HRESULT ole_hr = ::OleInitialize(nullptr);
  struct OleScope {
    bool initialized;
    ~OleScope() {
      if (initialized) {
        ::OleUninitialize();
      }
    }
  } ole_scope{SUCCEEDED(ole_hr)};

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 780);
  if (!window.Create(L"\u7B80\u8BFE\u8868", origin, size)) {
    if (single_instance_mutex != nullptr) {
      ::ReleaseMutex(single_instance_mutex);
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

  if (single_instance_mutex != nullptr) {
    ::ReleaseMutex(single_instance_mutex);
    ::CloseHandle(single_instance_mutex);
  }
  return EXIT_SUCCESS;
}
