#include "win32_window.h"

#include <cstdint>
#include <dwmapi.h>
#include <flutter_windows.h>

#include "resource.h"

namespace {

/// Window attribute that enables dark mode window decorations.
///
/// Redefined in case the developer's machine has a Windows SDK older than
/// version 10.0.22000.0.
/// See: https://docs.microsoft.com/windows/win32/api/dwmapi/ne-dwmapi-dwmwindowattribute
#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif

constexpr DWORD kDwmWindowCornerRound = 2;

constexpr const wchar_t kWindowClassName[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

/// Registry key for app theme preference.
///
/// A value of 0 indicates apps should use dark mode. A non-zero or missing
/// value indicates apps should use light mode.
constexpr const wchar_t kGetPreferredBrightnessRegKey[] =
  L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize";
constexpr const wchar_t kGetPreferredBrightnessRegValue[] = L"AppsUseLightTheme";

constexpr const wchar_t kWindowPlacementRegKey[] =
  L"Software\\SimpleSchedule\\WindowPlacement";

// The number of Win32Window objects that currently exist.
static int g_active_window_count = 0;

using EnableNonClientDpiScaling = BOOL __stdcall(HWND hwnd);
using GetSystemMetricsForDpiFn = int __stdcall(int nIndex, UINT dpi);

// Scale helper to convert logical scaler values to physical using passed in
// scale factor
int Scale(int source, double scale_factor) {
  return static_cast<int>(source * scale_factor);
}

int GetSystemMetricsForDpiSafe(int index, UINT dpi) {
  static const auto fn = []() -> GetSystemMetricsForDpiFn* {
    HMODULE user32 = ::GetModuleHandleA("User32.dll");
    if (!user32) return nullptr;
    return reinterpret_cast<GetSystemMetricsForDpiFn*>(
        ::GetProcAddress(user32, "GetSystemMetricsForDpi"));
  }();
  if (fn != nullptr && dpi > 0) {
    return fn(index, dpi);
  }
  return ::GetSystemMetrics(index);
}

// Dynamically loads the |EnableNonClientDpiScaling| from the User32 module.
// This API is only needed for PerMonitor V1 awareness mode.
void EnableFullDpiSupportIfAvailable(HWND hwnd) {
  HMODULE user32_module = LoadLibraryA("User32.dll");
  if (!user32_module) {
    return;
  }
  auto enable_non_client_dpi_scaling =
      reinterpret_cast<EnableNonClientDpiScaling*>(
          GetProcAddress(user32_module, "EnableNonClientDpiScaling"));
  if (enable_non_client_dpi_scaling != nullptr) {
    enable_non_client_dpi_scaling(hwnd);
  }
  FreeLibrary(user32_module);
}

}  // namespace

// Manages the Win32Window's window class registration.
class WindowClassRegistrar {
 public:
  ~WindowClassRegistrar() = default;

  // Returns the singleton registrar instance.
  static WindowClassRegistrar* GetInstance() {
    if (!instance_) {
      instance_ = new WindowClassRegistrar();
    }
    return instance_;
  }

  // Returns the name of the window class, registering the class if it hasn't
  // previously been registered.
  const wchar_t* GetWindowClass();

  // Unregisters the window class. Should only be called if there are no
  // instances of the window.
  void UnregisterWindowClass();

 private:
  WindowClassRegistrar() = default;

  static WindowClassRegistrar* instance_;

  bool class_registered_ = false;
};

WindowClassRegistrar* WindowClassRegistrar::instance_ = nullptr;

const wchar_t* WindowClassRegistrar::GetWindowClass() {
  if (!class_registered_) {
    WNDCLASS window_class{};
    window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
    window_class.lpszClassName = kWindowClassName;
    window_class.style = CS_HREDRAW | CS_VREDRAW;
    window_class.cbClsExtra = 0;
    window_class.cbWndExtra = 0;
    window_class.hInstance = GetModuleHandle(nullptr);
    window_class.hIcon =
        LoadIcon(window_class.hInstance, MAKEINTRESOURCE(IDI_APP_ICON));
    window_class.hbrBackground = 0;
    window_class.lpszMenuName = nullptr;
    window_class.lpfnWndProc = Win32Window::WndProc;
    RegisterClass(&window_class);
    class_registered_ = true;
  }
  return kWindowClassName;
}

void WindowClassRegistrar::UnregisterWindowClass() {
  UnregisterClass(kWindowClassName, nullptr);
  class_registered_ = false;
}

Win32Window::Win32Window() {
  ++g_active_window_count;
}

Win32Window::~Win32Window() {
  --g_active_window_count;
  Destroy();
}

bool Win32Window::Create(const std::wstring& title,
                         const Point& origin,
                         const Size& size) {
  Destroy();

  const wchar_t* window_class =
      WindowClassRegistrar::GetInstance()->GetWindowClass();

  RECT target_rect{};
  bool maximized = false;
  if (!LoadSavedWindowPlacement(&target_rect, &maximized)) {
    target_rect = ComputeCenteredWindowRect(static_cast<int>(size.width),
                                            static_cast<int>(size.height));
    maximized = false;
  }
  launch_maximized_ = maximized;

  const int width = target_rect.right - target_rect.left;
  const int height = target_rect.bottom - target_rect.top;

  HWND window = CreateWindow(
      window_class, title.c_str(), WS_OVERLAPPEDWINDOW,
      target_rect.left, target_rect.top, width, height,
      nullptr, nullptr, GetModuleHandle(nullptr), this);

  if (!window) {
    return false;
  }

  UpdateTheme(window);

  // Enable Windows 11 rounded corners + 1px top DWM frame extension
  // (keeps native shadow and Aero Snap while removing the white caption bar).
  const DWORD corner_pref = kDwmWindowCornerRound;
  DwmSetWindowAttribute(window, DWMWA_WINDOW_CORNER_PREFERENCE, &corner_pref,
                        sizeof(corner_pref));
  const MARGINS margins = {0, 0, 1, 0};
  DwmExtendFrameIntoClientArea(window, &margins);
  SetWindowPos(window, nullptr, 0, 0, 0, 0,
               SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                   SWP_NOACTIVATE);

  return OnCreate();
}

bool Win32Window::Show() {
  return ShowWindow(window_handle_,
                    launch_maximized_ ? SW_SHOWMAXIMIZED : SW_SHOWNORMAL);
}

void Win32Window::SaveWindowPlacement() {
  if (!window_handle_) return;
  // WIN-02: Skip overwriting saved placement while hidden in system tray so
  // Maximized=1 is preserved across tray exits.
  if (!::IsWindowVisible(window_handle_)) return;
  WINDOWPLACEMENT wp{};
  wp.length = sizeof(WINDOWPLACEMENT);
  if (!GetWindowPlacement(window_handle_, &wp)) return;

  // WIN-02: Convert GetWindowPlacement workspace coords to screen coords so
  // top/left taskbars do not shift window position on every restart.
  LONG offset_x = 0;
  LONG offset_y = 0;
  HMONITOR monitor = MonitorFromWindow(window_handle_, MONITOR_DEFAULTTONEAREST);
  if (monitor) {
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    if (GetMonitorInfo(monitor, &mi)) {
      offset_x = mi.rcWork.left - mi.rcMonitor.left;
      offset_y = mi.rcWork.top - mi.rcMonitor.top;
    }
  }

  HKEY key = nullptr;
  if (RegCreateKeyExW(HKEY_CURRENT_USER, kWindowPlacementRegKey, 0, nullptr, 0,
                      KEY_WRITE, nullptr, &key, nullptr) != ERROR_SUCCESS) {
    return;
  }

  const DWORD left = static_cast<DWORD>(wp.rcNormalPosition.left + offset_x);
  const DWORD top = static_cast<DWORD>(wp.rcNormalPosition.top + offset_y);
  const DWORD width =
      static_cast<DWORD>(wp.rcNormalPosition.right - wp.rcNormalPosition.left);
  const DWORD height =
      static_cast<DWORD>(wp.rcNormalPosition.bottom - wp.rcNormalPosition.top);
  const DWORD maximized = (wp.showCmd == SW_SHOWMAXIMIZED) ? 1 : 0;

  if (width >= 380 && height >= 540) {
    RegSetValueExW(key, L"Left", 0, REG_DWORD,
                   reinterpret_cast<const BYTE*>(&left), sizeof(left));
    RegSetValueExW(key, L"Top", 0, REG_DWORD,
                   reinterpret_cast<const BYTE*>(&top), sizeof(top));
    RegSetValueExW(key, L"Width", 0, REG_DWORD,
                   reinterpret_cast<const BYTE*>(&width), sizeof(width));
    RegSetValueExW(key, L"Height", 0, REG_DWORD,
                   reinterpret_cast<const BYTE*>(&height), sizeof(height));
    RegSetValueExW(key, L"Maximized", 0, REG_DWORD,
                   reinterpret_cast<const BYTE*>(&maximized),
                   sizeof(maximized));
  }
  RegCloseKey(key);
}

bool Win32Window::LoadSavedWindowPlacement(RECT* out_rect,
                                           bool* out_maximized) {
  if (!out_rect || !out_maximized) return false;
  HKEY key = nullptr;
  if (RegOpenKeyExW(HKEY_CURRENT_USER, kWindowPlacementRegKey, 0, KEY_READ,
                    &key) != ERROR_SUCCESS) {
    return false;
  }

  auto read_dword = [&](const wchar_t* name, DWORD* out) -> bool {
    DWORD size = sizeof(DWORD);
    return RegQueryValueExW(key, name, nullptr, nullptr,
                            reinterpret_cast<LPBYTE>(out),
                            &size) == ERROR_SUCCESS;
  };

  DWORD left_raw = 0, top_raw = 0, width_raw = 0, height_raw = 0, max_raw = 0;
  const bool ok = read_dword(L"Left", &left_raw) &&
                  read_dword(L"Top", &top_raw) &&
                  read_dword(L"Width", &width_raw) &&
                  read_dword(L"Height", &height_raw) &&
                  read_dword(L"Maximized", &max_raw);
  RegCloseKey(key);
  if (!ok) return false;

  const int64_t left64 = static_cast<int32_t>(left_raw);
  const int64_t top64 = static_cast<int32_t>(top_raw);
  const int64_t width64 = static_cast<uint32_t>(width_raw);
  const int64_t height64 = static_cast<uint32_t>(height_raw);
  if (width64 < 380 || height64 < 540 || width64 > 7680 || height64 > 4320 ||
      left64 < -32768 || left64 > 32768 || top64 < -32768 || top64 > 32768) {
    return false;
  }

  const LONG left = static_cast<LONG>(left64);
  const LONG top = static_cast<LONG>(top64);
  const LONG width = static_cast<LONG>(width64);
  const LONG height = static_cast<LONG>(height64);
  RECT candidate{
      left,
      top,
      static_cast<LONG>(left64 + width64),
      static_cast<LONG>(top64 + height64),
  };
  HMONITOR monitor = MonitorFromRect(&candidate, MONITOR_DEFAULTTONULL);
  if (!monitor) {
    return false;
  }

  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (GetMonitorInfo(monitor, &mi)) {
    const LONG work_w = mi.rcWork.right - mi.rcWork.left;
    const LONG work_h = mi.rcWork.bottom - mi.rcWork.top;
    const LONG clamped_w = (width > work_w) ? work_w : width;
    const LONG clamped_h = (height > work_h) ? work_h : height;
    LONG clamped_l = left;
    LONG clamped_t = top;
    if (clamped_l < mi.rcWork.left) clamped_l = mi.rcWork.left;
    if (clamped_t < mi.rcWork.top) clamped_t = mi.rcWork.top;
    if (clamped_l + clamped_w > mi.rcWork.right) {
      clamped_l = mi.rcWork.right - clamped_w;
    }
    if (clamped_t + clamped_h > mi.rcWork.bottom) {
      clamped_t = mi.rcWork.bottom - clamped_h;
    }
    candidate = {clamped_l, clamped_t, clamped_l + clamped_w,
                 clamped_t + clamped_h};
  }

  *out_rect = candidate;
  *out_maximized = (max_raw != 0);
  return true;
}

RECT Win32Window::ComputeCenteredWindowRect(int logical_width,
                                            int logical_height) {
  const POINT pt{0, 0};
  HMONITOR monitor = MonitorFromPoint(pt, MONITOR_DEFAULTTOPRIMARY);
  UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
  const double scale = dpi / 96.0;
  int phys_w = Scale(logical_width, scale);
  int phys_h = Scale(logical_height, scale);

  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (GetMonitorInfo(monitor, &mi)) {
    const int work_w = static_cast<int>(mi.rcWork.right - mi.rcWork.left);
    const int work_h = static_cast<int>(mi.rcWork.bottom - mi.rcWork.top);
    if (phys_w > work_w - 40) phys_w = work_w - 40;
    if (phys_h > work_h - 40) phys_h = work_h - 40;
    const int left = static_cast<int>(mi.rcWork.left) + (work_w - phys_w) / 2;
    const int top = static_cast<int>(mi.rcWork.top) + (work_h - phys_h) / 2;
    return RECT{left, top, left + phys_w, top + phys_h};
  }
  return RECT{80, 60, 80 + phys_w, 60 + phys_h};
}

// static
LRESULT CALLBACK Win32Window::WndProc(HWND const window,
                                      UINT const message,
                                      WPARAM const wparam,
                                      LPARAM const lparam) noexcept {
  if (message == WM_NCCREATE) {
    auto window_struct = reinterpret_cast<CREATESTRUCT*>(lparam);
    SetWindowLongPtr(window, GWLP_USERDATA,
                     reinterpret_cast<LONG_PTR>(window_struct->lpCreateParams));

    auto that = static_cast<Win32Window*>(window_struct->lpCreateParams);
    EnableFullDpiSupportIfAvailable(window);
    that->window_handle_ = window;
  } else if (Win32Window* that = GetThisFromHandle(window)) {
    return that->MessageHandler(window, message, wparam, lparam);
  }

  return DefWindowProc(window, message, wparam, lparam);
}

LRESULT
Win32Window::MessageHandler(HWND hwnd,
                            UINT const message,
                            WPARAM const wparam,
                            LPARAM const lparam) noexcept {
  switch (message) {
    case WM_NCCALCSIZE: {
      if (wparam == TRUE) {
        auto* params = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam);
        if (IsZoomed(hwnd)) {
          // Align maximized bounds strictly to the monitor work area.
          HMONITOR monitor =
              MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
          MONITORINFO mi{};
          mi.cbSize = sizeof(mi);
          if (GetMonitorInfo(monitor, &mi)) {
            params->rgrc[0] = mi.rcWork;
          }
        } else {
          // Keep native left/right/bottom resize borders while removing top caption.
          HMONITOR monitor =
              MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
          const UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
          const int border_x = GetSystemMetricsForDpiSafe(SM_CXFRAME, dpi) +
                               GetSystemMetricsForDpiSafe(SM_CXPADDEDBORDER, dpi);
          const int border_y = GetSystemMetricsForDpiSafe(SM_CYFRAME, dpi) +
                               GetSystemMetricsForDpiSafe(SM_CXPADDEDBORDER, dpi);
          params->rgrc[0].left += border_x;
          params->rgrc[0].right -= border_x;
          params->rgrc[0].bottom -= border_y;
        }
        return 0;
      }
      break;
    }

    case WM_GETMINMAXINFO: {
      auto* mmi = reinterpret_cast<MINMAXINFO*>(lparam);
      HMONITOR monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST);
      UINT dpi = FlutterDesktopGetDpiForMonitor(monitor);
      double scale_factor = dpi / 96.0;
      // Allow narrowing down to 380px to preview mobile layout live on Windows.
      mmi->ptMinTrackSize.x = Scale(380, scale_factor);
      mmi->ptMinTrackSize.y = Scale(540, scale_factor);
      return 0;
    }

    case WM_CLOSE:
      SaveWindowPlacement();
      break;

    case WM_DESTROY:
      SaveWindowPlacement();
      window_handle_ = nullptr;
      Destroy();
      if (quit_on_close_) {
        PostQuitMessage(0);
      }
      return 0;

    case WM_DPICHANGED: {
      auto newRectSize = reinterpret_cast<RECT*>(lparam);
      LONG newWidth = newRectSize->right - newRectSize->left;
      LONG newHeight = newRectSize->bottom - newRectSize->top;

      SetWindowPos(hwnd, nullptr, newRectSize->left, newRectSize->top, newWidth,
                   newHeight,
                   SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);

      return 0;
    }
    case WM_SIZE: {
      RECT rect = GetClientArea();
      if (child_content_ != nullptr) {
        // Size and position the child window.
        MoveWindow(child_content_, rect.left, rect.top, rect.right - rect.left,
                   rect.bottom - rect.top, TRUE);
      }
      return 0;
    }

    case WM_ACTIVATE:
      if (child_content_ != nullptr) {
        SetFocus(child_content_);
      }
      return 0;

    case WM_DWMCOLORIZATIONCOLORCHANGED:
      if (!has_explicit_dark_mode_) {
        UpdateTheme(hwnd);
      }
      return 0;
  }

  return DefWindowProc(hwnd, message, wparam, lparam);
}

void Win32Window::Destroy() {
  OnDestroy();

  if (window_handle_) {
    DestroyWindow(window_handle_);
    window_handle_ = nullptr;
  }
  if (g_active_window_count == 0) {
    WindowClassRegistrar::GetInstance()->UnregisterWindowClass();
  }
}

Win32Window* Win32Window::GetThisFromHandle(HWND const window) noexcept {
  return reinterpret_cast<Win32Window*>(
      GetWindowLongPtr(window, GWLP_USERDATA));
}

void Win32Window::SetChildContent(HWND content) {
  child_content_ = content;
  SetParent(content, window_handle_);
  RECT frame = GetClientArea();

  MoveWindow(content, frame.left, frame.top, frame.right - frame.left,
             frame.bottom - frame.top, true);

  SetFocus(child_content_);
}

RECT Win32Window::GetClientArea() {
  RECT frame;
  GetClientRect(window_handle_, &frame);
  return frame;
}

HWND Win32Window::GetHandle() {
  return window_handle_;
}

void Win32Window::SetQuitOnClose(bool quit_on_close) {
  quit_on_close_ = quit_on_close;
}

bool Win32Window::OnCreate() {
  // No-op; provided for subclasses.
  return true;
}

void Win32Window::OnDestroy() {
  // No-op; provided for subclasses.
}

void Win32Window::UpdateTheme(HWND const window) {
  DWORD light_mode;
  DWORD light_mode_size = sizeof(light_mode);
  LSTATUS result = RegGetValue(HKEY_CURRENT_USER, kGetPreferredBrightnessRegKey,
                               kGetPreferredBrightnessRegValue,
                               RRF_RT_REG_DWORD, nullptr, &light_mode,
                               &light_mode_size);

  if (result == ERROR_SUCCESS) {
    SetDarkMode(window, light_mode == 0);
  }
}

void Win32Window::ApplyExplicitDarkMode(bool dark_mode) {
  has_explicit_dark_mode_ = true;
  SetDarkMode(window_handle_, dark_mode);
}

void Win32Window::SetDarkMode(HWND const window, bool dark_mode) {
  if (!window) return;
  BOOL enable_dark_mode = dark_mode ? TRUE : FALSE;
  DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE,
                        &enable_dark_mode, sizeof(enable_dark_mode));
}
