#include "flutter_window.h"

#include <flutter/standard_method_codec.h>
#include <shellapi.h>
#include <wincrypt.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <functional>
#include <limits>
#include <optional>
#include <string>
#include <vector>

#include "flutter/generated_plugin_registrant.h"

namespace {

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
  ::LocalFree(output.pbData);
  return plain;
}

flutter::EncodableValue ReadClipboardImagePayload(HWND hwnd) {
  if (!::OpenClipboard(hwnd)) {
    return flutter::EncodableValue();
  }

  flutter::EncodableValue result;
  if (::IsClipboardFormatAvailable(CF_DIB)) {
    HANDLE hdata = ::GetClipboardData(CF_DIB);
    if (hdata) {
      const SIZE_T dib_size = ::GlobalSize(hdata);
      constexpr SIZE_T kMaxDibBytes = 24 * 1024 * 1024;
      if (dib_size >= sizeof(BITMAPINFOHEADER) && dib_size <= kMaxDibBytes) {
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
  } else if (::IsClipboardFormatAvailable(CF_HDROP)) {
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
      HDROP hdrop = static_cast<HDROP>(::GlobalLock(stg.hGlobal));
      if (hdrop) {
        auto paths = ExtractHDropPaths(hdrop);
        ::GlobalUnlock(stg.hGlobal);
        if (!paths.empty() && on_drop_) {
          on_drop_(std::move(paths));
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
          ReleaseCapture();
          SendMessage(hwnd, WM_NCLBUTTONDOWN, HTCAPTION, 0);
          result->Success();
        } else if (method == "startResizeTop") {
          ReleaseCapture();
          SendMessage(hwnd, WM_NCLBUTTONDOWN, HTTOP, 0);
          result->Success();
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
            Win32Window::SetDarkMode(hwnd, *dark);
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
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::RegisterFileDropTargets() {
  drop_target_ = new WindowDropTarget(
      [this]() {
        if (!drag_active_) {
          drag_active_ = true;
          if (window_channel_) {
            window_channel_->InvokeMethod("onFileDragEntered", nullptr);
          }
        }
      },
      [this]() {
        if (drag_active_) {
          drag_active_ = false;
          if (window_channel_) {
            window_channel_->InvokeMethod("onFileDragExited", nullptr);
          }
        }
      },
      [this](std::vector<std::string> paths) {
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

  HWND parent = GetHandle();
  if (parent && SUCCEEDED(::RegisterDragDrop(parent, drop_target_))) {
    drop_parent_hwnd_ = parent;
  }
  HWND child = flutter_controller_
                   ? flutter_controller_->view()->GetNativeWindow()
                   : nullptr;
  if (child && child != parent &&
      SUCCEEDED(::RegisterDragDrop(child, drop_target_))) {
    drop_child_hwnd_ = child;
  }
}

void FlutterWindow::RevokeFileDropTargets() {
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
  if (drop_target_) {
    drop_target_->Release();
    drop_target_ = nullptr;
  }
  drag_active_ = false;
}

void FlutterWindow::OnDestroy() {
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

  switch (message) {
    case WM_DESTROY:
      // Revoke OLE IDropTarget while the native HWND handles are still valid.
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
