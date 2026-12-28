#include "flutter_window.h"

#include <flutter/standard_method_codec.h>
#include <shellapi.h>
#include <wincrypt.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <cwchar>
#include <functional>
#include <limits>
#include <optional>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"

namespace {

constexpr UINT kWmTrayIcon = WM_APP + 101;
constexpr UINT kTrayIconUid = 1001;
constexpr UINT kMenuTrayShow = 2001;
constexpr UINT kMenuTrayExit = 2002;

std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return {};
  const int needed = ::MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (needed <= 0) return {};
  std::wstring out(static_cast<size_t>(needed), L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()),
                        out.data(), needed);
  return out;
}

void CopyWideTruncated(wchar_t* dst, size_t dst_count,
                       const std::wstring& src) {
  if (!dst || dst_count == 0) return;
  const size_t copy_len = std::min(src.size(), dst_count - 1);
  if (copy_len > 0) {
    std::wmemcpy(dst, src.data(), copy_len);
  }
  dst[copy_len] = L'\0';
}

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) return {};
  const int needed = ::WideCharToMultiByte(
      CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), nullptr, 0,
      nullptr, nullptr);
  if (needed <= 0) return {};
  std::string out(static_cast<size_t>(needed), '\0');
  ::WideCharToMultiByte(CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()),
                        out.data(), needed, nullptr, nullptr);
  return out;
}

bool HasImageExtension(const std::string& path) {
  const auto dot = path.find_last_of('.');
  if (dot == std::string::npos) return false;
  std::string ext = path.substr(dot);
  std::transform(ext.begin(), ext.end(), ext.begin(), [](unsigned char c) {
    return static_cast<char>(std::tolower(c));
  });
  return ext == ".png" || ext == ".jpg" || ext == ".jpeg" || ext == ".webp" ||
         ext == ".bmp" || ext == ".gif";
}

std::vector<std::string> ExtractHDropPaths(HDROP hdrop) {
  std::vector<std::string> paths;
  if (!hdrop) return paths;
  const UINT count = ::DragQueryFileW(hdrop, 0xFFFFFFFF, nullptr, 0);
  const UINT capped = std::min<UINT>(count, 20u);
  paths.reserve(capped);
  for (UINT i = 0; i < capped; ++i) {
    const UINT len = ::DragQueryFileW(hdrop, i, nullptr, 0);
    if (len == 0) continue;
    std::wstring buf(len + 1, L'\0');
    if (::DragQueryFileW(hdrop, i, buf.data(), len + 1) > 0) {
      buf.resize(len);
      auto utf8 = WideToUtf8(buf);
      if (!utf8.empty()) {
        paths.push_back(std::move(utf8));
      }
    }
  }
  return paths;
}

std::optional<std::string> ProtectSecretDpapi(const std::string& plain) {
  if (plain.empty()) return std::string();
  DATA_BLOB input{};
  input.pbData = reinterpret_cast<BYTE*>(const_cast<char*>(plain.data()));
  input.cbData = static_cast<DWORD>(plain.size());

  DATA_BLOB output{};
  if (!::CryptProtectData(&input, L"SimpleScheduleSecret", nullptr, nullptr,
                          nullptr, CRYPTPROTECT_UI_FORBIDDEN, &output)) {
    return std::nullopt;
  }

  DWORD b64_len = 0;
  std::optional<std::string> encoded;
  if (::CryptBinaryToStringA(output.pbData, output.cbData,
                             CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF,
                             nullptr, &b64_len) &&
      b64_len > 1) {
    std::string buf(b64_len, '\0');
    if (::CryptBinaryToStringA(output.pbData, output.cbData,
                               CRYPT_STRING_BASE64 | CRYPT_STRING_NOCRLF,
                               buf.data(), &b64_len)) {
      buf.resize(b64_len);
      while (!buf.empty() && buf.back() == '\0') {
        buf.pop_back();
      }
      encoded = std::move(buf);
    }
  }
  ::LocalFree(output.pbData);
  return encoded;
}

std::optional<std::string> UnprotectSecretDpapi(const std::string& b64) {
  if (b64.empty()) return std::string();
  DWORD bin_len = 0;
  if (!::CryptStringToBinaryA(b64.data(), static_cast<DWORD>(b64.size()),
                              CRYPT_STRING_BASE64, nullptr, &bin_len, nullptr,
                              nullptr) ||
      bin_len == 0) {
    return std::nullopt;
  }
  std::vector<BYTE> cipher(bin_len);
  if (!::CryptStringToBinaryA(b64.data(), static_cast<DWORD>(b64.size()),
                              CRYPT_STRING_BASE64, cipher.data(), &bin_len,
                              nullptr, nullptr)) {
    return std::nullopt;
  }

  DATA_BLOB input{};
  input.pbData = cipher.data();
  input.cbData = bin_len;

  DATA_BLOB output{};
  if (!::CryptUnprotectData(&input, nullptr, nullptr, nullptr, nullptr,
                            CRYPTPROTECT_UI_FORBIDDEN, &output)) {
    return std::nullopt;
  }
  std::string plain(reinterpret_cast<const char*>(output.pbData),
                    output.cbData);
  ::SecureZeroMemory(output.pbData, output.cbData);
  ::LocalFree(output.pbData);
  if (!cipher.empty()) {
    ::SecureZeroMemory(cipher.data(), cipher.size());
  }
  return plain;
}

flutter::EncodableValue ReadClipboardImagePayload(HWND hwnd) {
  if (!::OpenClipboard(hwnd)) {
    return flutter::EncodableValue();
  }

  constexpr SIZE_T kMaxClipboardImageBytes = 24 * 1024 * 1024;
  flutter::EncodableValue result;

  // 1. Prefer native Windows "PNG" clipboard format (much smaller than raw BMP).
  static const UINT kCfPng = ::RegisterClipboardFormatW(L"PNG");
  if (kCfPng != 0 && ::IsClipboardFormatAvailable(kCfPng)) {
    HANDLE hdata = ::GetClipboardData(kCfPng);
    if (hdata) {
      const SIZE_T png_size = ::GlobalSize(hdata);
      if (png_size >= 8 && png_size <= kMaxClipboardImageBytes) {
        const auto* locked = static_cast<const uint8_t*>(::GlobalLock(hdata));
        if (locked) {
          static constexpr uint8_t kPngSig[8] = {
              0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A};
          if (std::memcmp(locked, kPngSig, sizeof(kPngSig)) == 0) {
            std::vector<uint8_t> png(locked, locked + png_size);
            flutter::EncodableMap map;
            map[flutter::EncodableValue("bytes")] =
                flutter::EncodableValue(std::move(png));
            map[flutter::EncodableValue("mimeType")] =
                flutter::EncodableValue("image/png");
            map[flutter::EncodableValue("name")] =
                flutter::EncodableValue("clipboard.png");
            result = flutter::EncodableValue(std::move(map));
          }
          ::GlobalUnlock(hdata);
        }
      }
    }
  }

  // 2. Fall back to CF_DIB / CF_DIBV5 bitmap (Dart transcodes BMP to compact PNG).
  const UINT dib_format =
      result.IsNull()
          ? (::IsClipboardFormatAvailable(CF_DIB)
                 ? CF_DIB
                 : (::IsClipboardFormatAvailable(CF_DIBV5) ? CF_DIBV5 : 0))
          : 0;
  if (dib_format != 0) {
    HANDLE hdata = ::GetClipboardData(dib_format);
    if (hdata) {
      const SIZE_T dib_size = ::GlobalSize(hdata);
      if (dib_size >= sizeof(BITMAPINFOHEADER) &&
          dib_size <= kMaxClipboardImageBytes) {
        void* locked = ::GlobalLock(hdata);
        if (locked) {
          BITMAPINFOHEADER bih{};
          std::memcpy(&bih, locked, sizeof(BITMAPINFOHEADER));
          const bool valid_bpp = bih.biBitCount == 1 || bih.biBitCount == 4 ||
                                 bih.biBitCount == 8 || bih.biBitCount == 16 ||
                                 bih.biBitCount == 24 || bih.biBitCount == 32;
          const int64_t abs_height =
              std::llabs(static_cast<int64_t>(bih.biHeight));
          const bool valid_dims = bih.biWidth > 0 && bih.biWidth <= 12000 &&
                                  abs_height > 0 && abs_height <= 12000;
          if (bih.biSize >= sizeof(BITMAPINFOHEADER) &&
              bih.biSize <= dib_size && valid_bpp && valid_dims) {
            bool header_ok = true;
            uint64_t palette_bytes = 0;
            if (bih.biBitCount <= 8) {
              const uint64_t max_entries = 1ULL << bih.biBitCount;
              const uint64_t entries = bih.biClrUsed != 0
                                           ? static_cast<uint64_t>(bih.biClrUsed)
                                           : max_entries;
              if (entries > max_entries) {
                header_ok = false;
              } else {
                palette_bytes = entries * 4ULL;
              }
            } else if (bih.biCompression == BI_BITFIELDS &&
                       bih.biSize == sizeof(BITMAPINFOHEADER)) {
              palette_bytes = 12ULL;
            } else if (bih.biClrUsed != 0) {
              if (bih.biClrUsed > 256u) {
                header_ok = false;
              } else {
                palette_bytes = static_cast<uint64_t>(bih.biClrUsed) * 4ULL;
              }
            }

            const uint64_t total_size =
                static_cast<uint64_t>(sizeof(BITMAPFILEHEADER)) +
                static_cast<uint64_t>(dib_size);
            const uint64_t off_bits =
                static_cast<uint64_t>(sizeof(BITMAPFILEHEADER)) +
                static_cast<uint64_t>(bih.biSize) + palette_bytes;
            if (header_ok &&
                total_size <= std::numeric_limits<DWORD>::max() &&
                off_bits <= total_size) {
              BITMAPFILEHEADER bfh{};
              bfh.bfType = 0x4D42;  // 'BM'
              bfh.bfSize = static_cast<DWORD>(total_size);
              bfh.bfOffBits = static_cast<DWORD>(off_bits);

              std::vector<uint8_t> bmp(static_cast<size_t>(total_size));
              std::memcpy(bmp.data(), &bfh, sizeof(BITMAPFILEHEADER));
              std::memcpy(bmp.data() + sizeof(BITMAPFILEHEADER), locked,
                          dib_size);

              flutter::EncodableMap map;
              map[flutter::EncodableValue("bytes")] =
                  flutter::EncodableValue(std::move(bmp));
              map[flutter::EncodableValue("mimeType")] =
                  flutter::EncodableValue("image/bmp");
              map[flutter::EncodableValue("name")] =
                  flutter::EncodableValue("clipboard.bmp");
              result = flutter::EncodableValue(std::move(map));
            }
          }
          ::GlobalUnlock(hdata);
        }
      }
    }
  }

  if (result.IsNull() && ::IsClipboardFormatAvailable(CF_HDROP)) {
    HANDLE hdata = ::GetClipboardData(CF_HDROP);
    if (hdata) {
      HDROP hdrop = static_cast<HDROP>(::GlobalLock(hdata));
      if (hdrop) {
        const auto paths = ExtractHDropPaths(hdrop);
        ::GlobalUnlock(hdata);
        for (const auto& p : paths) {
          if (HasImageExtension(p)) {
            flutter::EncodableMap map;
            map[flutter::EncodableValue("path")] = flutter::EncodableValue(p);
            result = flutter::EncodableValue(std::move(map));
            break;
          }
        }
      }
    }
  }

  ::CloseClipboard();
  return result;
}

class WindowDropTarget final : public IDropTarget {
 public:
  WindowDropTarget(std::function<void()> on_enter,
                   std::function<void()> on_leave,
                   std::function<void(std::vector<std::string>)> on_drop)
      : on_enter_(std::move(on_enter)),
        on_leave_(std::move(on_leave)),
        on_drop_(std::move(on_drop)) {}

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid,
                                           void** ppv_object) override {
    if (!ppv_object) return E_POINTER;
    if (riid == IID_IUnknown || riid == IID_IDropTarget) {
      *ppv_object = static_cast<IDropTarget*>(this);
      AddRef();
      return S_OK;
    }
    *ppv_object = nullptr;
    return E_NOINTERFACE;
  }

  ULONG STDMETHODCALLTYPE AddRef() override {
    return static_cast<ULONG>(++ref_count_);
  }

  ULONG STDMETHODCALLTYPE Release() override {
    const LONG next = --ref_count_;
    if (next == 0) {
      delete this;
    }
    return static_cast<ULONG>(next);
  }

  HRESULT STDMETHODCALLTYPE DragEnter(IDataObject* data_obj, DWORD key_state,
                                      POINTL pt, DWORD* effect) override {
    has_files_ = QueryHasFiles(data_obj);
    if (effect) {
      *effect = has_files_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    }
    if (has_files_ && on_enter_) {
      on_enter_();
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragOver(DWORD key_state, POINTL pt,
                                     DWORD* effect) override {
    if (effect) {
      *effect = has_files_ ? DROPEFFECT_COPY : DROPEFFECT_NONE;
    }
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE DragLeave() override {
    if (has_files_ && on_leave_) {
      on_leave_();
    }
    has_files_ = false;
    return S_OK;
  }

  HRESULT STDMETHODCALLTYPE Drop(IDataObject* data_obj, DWORD key_state,
                                 POINTL pt, DWORD* effect) override {
    if (on_leave_) {
      on_leave_();
    }
    const bool accept = QueryHasFiles(data_obj);
    has_files_ = false;
    if (!accept) {
      if (effect) *effect = DROPEFFECT_NONE;
      return S_OK;
    }

    FORMATETC fmt{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    STGMEDIUM stg{};
    if (SUCCEEDED(data_obj->GetData(&fmt, &stg))) {
      // WIN-04: Validate TYMED_HGLOBAL and non-null handle before GlobalLock.
      if (stg.tymed == TYMED_HGLOBAL && stg.hGlobal != nullptr) {
        HDROP hdrop = static_cast<HDROP>(::GlobalLock(stg.hGlobal));
        if (hdrop) {
          auto paths = ExtractHDropPaths(hdrop);
          ::GlobalUnlock(stg.hGlobal);
          if (!paths.empty() && on_drop_) {
            on_drop_(std::move(paths));
          }
        }
      }
      ::ReleaseStgMedium(&stg);
    }
    if (effect) *effect = DROPEFFECT_COPY;
    return S_OK;
  }

 private:
  static bool QueryHasFiles(IDataObject* data_obj) {
    if (!data_obj) return false;
    FORMATETC fmt{CF_HDROP, nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL};
    return data_obj->QueryGetData(&fmt) == S_OK;
  }

  std::atomic<LONG> ref_count_{1};
  bool has_files_ = false;
  std::function<void()> on_enter_;
  std::function<void()> on_leave_;
  std::function<void(std::vector<std::string>)> on_drop_;
};

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  taskbar_created_msg_ = ::RegisterWindowMessageW(L"TaskbarCreated");
  SetupWindowChannel();
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  RegisterFileDropTargets();

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::SetupWindowChannel() {
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.suda.yzune.class_schedule/window",
          &flutter::StandardMethodCodec::GetInstance());

  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        HWND hwnd = GetHandle();
        if (!hwnd) {
          result->Error("NO_WINDOW", "Window handle unavailable");
          return;
        }
        const auto& method = call.method_name();
        if (method == "startDrag") {
          // WIN-01: Reply before posting modal NC drag to avoid re-entrant UAF.
          result->Success();
          ReleaseCapture();
          PostMessage(hwnd, WM_NCLBUTTONDOWN, HTCAPTION, 0);
        } else if (method == "startResizeTop") {
          result->Success();
          ReleaseCapture();
          PostMessage(hwnd, WM_NCLBUTTONDOWN, HTTOP, 0);
        } else if (method == "minimize") {
          ShowWindow(hwnd, SW_MINIMIZE);
          result->Success();
        } else if (method == "maximizeOrRestore") {
          ShowWindow(hwnd, IsZoomed(hwnd) ? SW_RESTORE : SW_MAXIMIZE);
          result->Success();
        } else if (method == "close") {
          PostMessage(hwnd, WM_CLOSE, 0, 0);
          result->Success();
        } else if (method == "isMaximized") {
          result->Success(flutter::EncodableValue(IsZoomed(hwnd) != FALSE));
        } else if (method == "setDarkMode") {
          if (const auto* dark = std::get_if<bool>(call.arguments())) {
            ApplyExplicitDarkMode(*dark);
          }
          result->Success();
        } else if (method == "readClipboardImage") {
          result->Success(ReadClipboardImagePayload(hwnd));
        } else if (method == "protectSecret") {
          if (const auto* plain = std::get_if<std::string>(call.arguments())) {
            auto encoded = ProtectSecretDpapi(*plain);
            if (encoded) {
              result->Success(flutter::EncodableValue(*encoded));
            } else {
              result->Success(flutter::EncodableValue());
            }
          } else {
            result->Success(flutter::EncodableValue());
          }
        } else if (method == "unprotectSecret") {
          if (const auto* b64 = std::get_if<std::string>(call.arguments())) {
            auto plain = UnprotectSecretDpapi(*b64);
            if (plain) {
              result->Success(flutter::EncodableValue(*plain));
            } else {
              result->Success(flutter::EncodableValue());
            }
          } else {
            result->Success(flutter::EncodableValue());
          }
        } else if (method == "showDesktopNotification") {
          std::string title;
          std::string body;
          if (const auto* args =
                  std::get_if<flutter::EncodableMap>(call.arguments())) {
            const auto title_it = args->find(flutter::EncodableValue("title"));
            if (title_it != args->end()) {
              if (const auto* s = std::get_if<std::string>(&title_it->second)) {
                title = *s;
              }
            }
            const auto body_it = args->find(flutter::EncodableValue("body"));
            if (body_it != args->end()) {
              if (const auto* s = std::get_if<std::string>(&body_it->second)) {
                body = *s;
              }
            }
          }
          result->Success(
              flutter::EncodableValue(ShowTrayNotification(title, body)));
        } else if (method == "setMinimizeToTray") {
          if (const auto* enabled = std::get_if<bool>(call.arguments())) {
            minimize_to_tray_ = *enabled;
            if (minimize_to_tray_) {
              temporary_tray_icon_ = false;
              EnsureTrayIcon();
            } else if (::IsWindowVisible(hwnd)) {
              temporary_tray_icon_ = false;
              RemoveTrayIcon();
            }
          }
          result->Success();
        } else if (method == "restoreWindow") {
          RestoreFromTray();
          result->Success();
        } else if (method == "quitApp") {
          force_quit_ = true;
          RemoveTrayIcon();
          PostMessage(hwnd, WM_CLOSE, 0, 0);
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::RegisterFileDropTargets() {
  // WIN-04: Capture an atomic lifetime token so COM refs outliving OnDestroy
  // can never invoke callbacks against a destroyed FlutterWindow.
  drop_alive_ = std::make_shared<std::atomic<bool>>(true);
  auto alive = drop_alive_;
  auto make_target = [this, alive]() -> IDropTarget* {
    return new WindowDropTarget(
        [this, alive]() {
          if (!alive->load(std::memory_order_acquire)) return;
          if (++drag_enter_count_ == 1) {
            if (window_channel_) {
              window_channel_->InvokeMethod("onFileDragEntered", nullptr);
            }
          }
        },
        [this, alive]() {
          if (!alive->load(std::memory_order_acquire)) return;
          if (drag_enter_count_ > 0 && --drag_enter_count_ == 0) {
            if (window_channel_) {
              window_channel_->InvokeMethod("onFileDragExited", nullptr);
            }
          }
        },
        [this, alive](std::vector<std::string> paths) {
          if (!alive->load(std::memory_order_acquire)) return;
          drag_enter_count_ = 0;
          if (!window_channel_ || paths.empty()) return;
          flutter::EncodableList list;
          list.reserve(paths.size());
          for (auto& p : paths) {
            list.emplace_back(std::move(p));
          }
          window_channel_->InvokeMethod(
              "onFilesDropped",
              std::make_unique<flutter::EncodableValue>(std::move(list)));
        });
  };

  HWND parent = GetHandle();
  if (parent) {
    drop_target_parent_ = make_target();
    if (SUCCEEDED(::RegisterDragDrop(parent, drop_target_parent_))) {
      drop_parent_hwnd_ = parent;
    } else {
      drop_target_parent_->Release();
      drop_target_parent_ = nullptr;
    }
  }
  HWND child = flutter_controller_
                   ? flutter_controller_->view()->GetNativeWindow()
                   : nullptr;
  if (child && child != parent) {
    drop_target_child_ = make_target();
    if (SUCCEEDED(::RegisterDragDrop(child, drop_target_child_))) {
      drop_child_hwnd_ = child;
    } else {
      drop_target_child_->Release();
      drop_target_child_ = nullptr;
    }
  }
}

void FlutterWindow::RevokeFileDropTargets() {
  if (drop_alive_) {
    drop_alive_->store(false, std::memory_order_release);
  }
  if (drop_child_hwnd_) {
    if (::IsWindow(drop_child_hwnd_)) {
      ::RevokeDragDrop(drop_child_hwnd_);
    }
    drop_child_hwnd_ = nullptr;
  }
  if (drop_parent_hwnd_) {
    if (::IsWindow(drop_parent_hwnd_)) {
      ::RevokeDragDrop(drop_parent_hwnd_);
    }
    drop_parent_hwnd_ = nullptr;
  }
  if (drop_target_child_) {
    drop_target_child_->Release();
    drop_target_child_ = nullptr;
  }
  if (drop_target_parent_) {
    drop_target_parent_->Release();
    drop_target_parent_ = nullptr;
  }
  drag_enter_count_ = 0;
}

bool FlutterWindow::EnsureTrayIcon() {
  if (tray_icon_added_) return true;
  HWND hwnd = GetHandle();
  if (!hwnd) return false;

  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(NOTIFYICONDATAW);
  nid.hWnd = hwnd;
  nid.uID = kTrayIconUid;
  nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  nid.uCallbackMessage = kWmTrayIcon;
  nid.hIcon = ::LoadIconW(::GetModuleHandleW(nullptr),
                          MAKEINTRESOURCEW(IDI_APP_ICON));
  if (!nid.hIcon) {
    nid.hIcon = ::LoadIconW(nullptr, IDI_APPLICATION);
  }
  CopyWideTruncated(nid.szTip, sizeof(nid.szTip) / sizeof(nid.szTip[0]),
                    L"\u7B80\u8BFE\u8868 - \u5B66\u4E60\u5DE5\u4F5C\u53F0");
  if (!::Shell_NotifyIconW(NIM_ADD, &nid)) {
    return false;
  }
  tray_icon_added_ = true;
  return true;
}

void FlutterWindow::RemoveTrayIcon() {
  if (!tray_icon_added_) return;
  HWND hwnd = GetHandle();
  if (hwnd) {
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(NOTIFYICONDATAW);
    nid.hWnd = hwnd;
    nid.uID = kTrayIconUid;
    ::Shell_NotifyIconW(NIM_DELETE, &nid);
  }
  tray_icon_added_ = false;
  temporary_tray_icon_ = false;
}

bool FlutterWindow::ShowTrayNotificationWide(const std::wstring& title_w,
                                             const std::wstring& body_w) {
  const bool had_icon = tray_icon_added_;
  if (!EnsureTrayIcon()) return false;
  if (!had_icon && !minimize_to_tray_) {
    temporary_tray_icon_ = true;
  }
  HWND hwnd = GetHandle();
  if (!hwnd) return false;

  NOTIFYICONDATAW nid{};
  nid.cbSize = sizeof(NOTIFYICONDATAW);
  nid.hWnd = hwnd;
  nid.uID = kTrayIconUid;
  nid.uFlags = NIF_INFO;
  nid.dwInfoFlags = NIIF_INFO;
  const std::wstring safe_title =
      title_w.empty() ? L"\u7B80\u8BFE\u8868" : title_w;
  const std::wstring safe_body =
      body_w.empty() ? L"\u60A8\u6709\u4E00\u6761\u65B0\u63D0\u9192" : body_w;
  CopyWideTruncated(nid.szInfoTitle,
                    sizeof(nid.szInfoTitle) / sizeof(nid.szInfoTitle[0]),
                    safe_title);
  CopyWideTruncated(nid.szInfo, sizeof(nid.szInfo) / sizeof(nid.szInfo[0]),
                    safe_body);
  return ::Shell_NotifyIconW(NIM_MODIFY, &nid) != FALSE;
}

bool FlutterWindow::ShowTrayNotification(const std::string& title_utf8,
                                         const std::string& body_utf8) {
  return ShowTrayNotificationWide(Utf8ToWide(title_utf8),
                                  Utf8ToWide(body_utf8));
}

void FlutterWindow::RestoreFromTray() {
  HWND hwnd = GetHandle();
  if (!hwnd) return;
  if (!::IsWindowVisible(hwnd)) {
    ::ShowWindow(hwnd,
                 was_maximized_before_tray_ ? SW_SHOWMAXIMIZED : SW_SHOW);
  } else if (::IsIconic(hwnd)) {
    ::ShowWindow(hwnd, SW_RESTORE);
  }
  was_maximized_before_tray_ = false;
  ::SetForegroundWindow(hwnd);
  if (temporary_tray_icon_ && !minimize_to_tray_) {
    RemoveTrayIcon();
  }
}

void FlutterWindow::ShowTrayContextMenu() {
  HWND hwnd = GetHandle();
  if (!hwnd) return;
  HMENU menu = ::CreatePopupMenu();
  if (!menu) return;
  ::AppendMenuW(menu, MF_STRING, kMenuTrayShow,
                L"\u663E\u793A\u7B80\u8BFE\u8868");
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kMenuTrayExit,
                L"\u9000\u51FA\u7B80\u8BFE\u8868");

  POINT pt{};
  ::GetCursorPos(&pt);
  ::SetForegroundWindow(hwnd);
  const UINT cmd = static_cast<UINT>(::TrackPopupMenu(
      menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY, pt.x, pt.y, 0, hwnd,
      nullptr));
  ::PostMessageW(hwnd, WM_NULL, 0, 0);
  ::DestroyMenu(menu);

  if (cmd == kMenuTrayShow) {
    RestoreFromTray();
  } else if (cmd == kMenuTrayExit) {
    force_quit_ = true;
    RemoveTrayIcon();
    ::PostMessageW(hwnd, WM_CLOSE, 0, 0);
  }
}

void FlutterWindow::OnDestroy() {
  RemoveTrayIcon();
  RevokeFileDropTargets();
  window_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  if (taskbar_created_msg_ != 0 && message == taskbar_created_msg_) {
    if (tray_icon_added_) {
      tray_icon_added_ = false;
      EnsureTrayIcon();
    }
    return 0;
  }

  switch (message) {
    case WM_QUERYENDSESSION:
      force_quit_ = true;
      SaveWindowPlacement();
      return TRUE;
    case WM_ENDSESSION:
      if (wparam != 0) {
        // WIN-01: Shut down cleanly on Windows logoff/installer restart so
        // SQLite WAL checkpoints and Dart destructors finish cleanly.
        force_quit_ = true;
        RemoveTrayIcon();
        ::DestroyWindow(hwnd);
        ::PostQuitMessage(0);
      }
      return 0;
    case kWmRestoreFromTray:
      // WIN-02: Route secondary-instance activation through RestoreFromTray.
      RestoreFromTray();
      return 0;
    case WM_CLOSE:
      if (minimize_to_tray_ && !force_quit_) {
        if (EnsureTrayIcon()) {
          was_maximized_before_tray_ = (::IsZoomed(hwnd) != FALSE);
          SaveWindowPlacement();
          ::ShowWindow(hwnd, SW_HIDE);
          if (!tray_hide_hint_shown_) {
            tray_hide_hint_shown_ = true;
            ShowTrayNotificationWide(
                L"\u7B80\u8BFE\u8868\u5DF2\u6700\u5C0F\u5316\u5230\u7CFB\u7EDF\u6258\u76D8",
                L"\u8BFE\u524D\u4E0E DDL \u63D0\u9192\u5C06\u7EE7\u7EED\u5728\u540E\u53F0\u8FD0\u884C\uFF0C\u70B9\u51FB\u6258\u76D8\u56FE\u6807\u53EF\u968F\u65F6\u6062\u590D\u7A97\u53E3\u3002");
          }
          return 0;
        }
      }
      break;
    case kWmTrayIcon:
      if (lparam == NIN_BALLOONTIMEOUT || lparam == NIN_BALLOONHIDE) {
        if (temporary_tray_icon_ && !minimize_to_tray_ &&
            ::IsWindowVisible(hwnd)) {
          RemoveTrayIcon();
        }
        return 0;
      }
      if (lparam == WM_LBUTTONUP || lparam == WM_LBUTTONDBLCLK ||
          lparam == NIN_BALLOONUSERCLICK) {
        RestoreFromTray();
        return 0;
      }
      if (lparam == WM_RBUTTONUP || lparam == WM_CONTEXTMENU) {
        ShowTrayContextMenu();
        return 0;
      }
      break;
    case WM_DESTROY:
      // Remove tray icon & revoke OLE IDropTarget while HWNDs are still valid.
      RemoveTrayIcon();
      RevokeFileDropTargets();
      break;
    case WM_FONTCHANGE:
      if (flutter_controller_ && flutter_controller_->engine()) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
    case WM_SIZE: {
      const bool maximized = IsZoomed(hwnd) != FALSE;
      if (maximized != last_maximized_) {
        last_maximized_ = maximized;
        if (window_channel_) {
          window_channel_->InvokeMethod(
              "onWindowMaximizedChanged",
              std::make_unique<flutter::EncodableValue>(maximized));
        }
      }
      break;
    }
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
