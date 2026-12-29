// apps/desktop/windows/runner/flutter_window.cpp
#include "flutter_window.h"

#include <algorithm>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include <commctrl.h>
#include <ole2.h>
#include <shellapi.h>
#include <shlobj.h>

#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"
#include "owner_check.h"
#include "phone_snap.h"
#include "resource.h"
#include "start_watch.h"

namespace {

// The answer of the owner check, back on the window's thread.
constexpr UINT kOwnerChecked = WM_APP + 0x225;
struct OwnerAnswer {
  std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  std::string answer;
};

// The Flutter view's window, subclassed: its WM_DROPFILES comes here.
LRESULT CALLBACK DropSubclass(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam, UINT_PTR, DWORD_PTR data) {
  if (msg == WM_DROPFILES) {
    reinterpret_cast<FlutterWindow*>(data)->OnFilesDropped(reinterpret_cast<HDROP>(wparam));
    return 0;
  }
  return DefSubclassProc(hwnd, msg, wparam, lparam);
}

std::wstring Wide(const std::string& s) {
  if (s.empty()) return std::wstring();
  const int n = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), nullptr, 0);
  std::wstring out(n, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.c_str(), static_cast<int>(s.size()), out.data(), n);
  return out;
}

// Opens the folder of paths[0] with every path in it chosen.
bool Reveal(const std::vector<std::wstring>& paths) {
  if (paths.empty()) return false;
  const std::wstring& first = paths.front();
  const size_t cut = first.find_last_of(L"\\/");
  if (cut == std::wstring::npos) return false;
  const std::wstring dir = first.substr(0, cut);
  PIDLIST_ABSOLUTE folder = ILCreateFromPathW(dir.c_str());
  if (!folder) return false;
  std::vector<PIDLIST_ABSOLUTE> items;
  for (const auto& p : paths) {
    if (PIDLIST_ABSOLUTE item = ILCreateFromPathW(p.c_str())) items.push_back(item);
  }
  bool ok = false;
  if (!items.empty()) {
    std::vector<PCUITEMID_CHILD> kids;
    for (auto item : items) kids.push_back(ILFindLastID(item));
    ok = SUCCEEDED(SHOpenFolderAndSelectItems(folder, static_cast<UINT>(kids.size()), kids.data(), 0));
  }
  for (auto item : items) ILFree(item);
  ILFree(folder);
  return ok;
}

// The clipboard: files (pasted into a folder as copies) and, for one
// photo, the picture too (pasted into a chat, Word, Paint…). [bgra]: top
// row first, 4 bytes a pixel.
// [jpeg]: the same picture as a JPEG file (Office takes that first, so a
// document stays small).
bool CopyToClipboard(HWND hwnd, const std::vector<std::wstring>& files, const std::vector<uint8_t>* bgra, int w, int h,
                     const std::vector<uint8_t>* jpeg = nullptr) {
  if (!OpenClipboard(hwnd)) return false;
  EmptyClipboard();
  bool ok = false;
  if (!files.empty()) {
    size_t chars = 1;
    for (const auto& f : files) chars += f.size() + 1;
    HGLOBAL g = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, sizeof(DROPFILES) + chars * sizeof(wchar_t));
    if (g) {
      auto* df = static_cast<DROPFILES*>(GlobalLock(g));
      df->pFiles = sizeof(DROPFILES);
      df->fWide = TRUE;
      auto* p = reinterpret_cast<wchar_t*>(reinterpret_cast<BYTE*>(df) + sizeof(DROPFILES));
      for (const auto& f : files) {
        memcpy(p, f.c_str(), f.size() * sizeof(wchar_t));
        p += f.size();
        *p++ = 0;
      }
      *p = 0;
      GlobalUnlock(g);
      if (SetClipboardData(CF_HDROP, g)) {
        ok = true;
      } else {
        GlobalFree(g);
      }
    }
    // A copy, not a move, when pasted into a folder.
    const UINT effect = RegisterClipboardFormatW(L"Preferred DropEffect");
    if (HGLOBAL e = GlobalAlloc(GMEM_MOVEABLE, sizeof(DWORD))) {
      *static_cast<DWORD*>(GlobalLock(e)) = DROPEFFECT_COPY;
      GlobalUnlock(e);
      if (!SetClipboardData(effect, e)) GlobalFree(e);
    }
  }
  if (jpeg && !jpeg->empty()) {
    if (HGLOBAL g = GlobalAlloc(GMEM_MOVEABLE, jpeg->size())) {
      memcpy(GlobalLock(g), jpeg->data(), jpeg->size());
      GlobalUnlock(g);
      if (SetClipboardData(RegisterClipboardFormatW(L"JFIF"), g)) {
        ok = true;
      } else {
        GlobalFree(g);
      }
    }
  }
  if (bgra && w > 0 && h > 0 && bgra->size() >= static_cast<size_t>(w) * h * 4) {
    const size_t row = static_cast<size_t>(w) * 4;
    HGLOBAL g = GlobalAlloc(GMEM_MOVEABLE, sizeof(BITMAPINFOHEADER) + row * h);
    if (g) {
      auto* bi = static_cast<BITMAPINFOHEADER*>(GlobalLock(g));
      ZeroMemory(bi, sizeof(BITMAPINFOHEADER));
      bi->biSize = sizeof(BITMAPINFOHEADER);
      bi->biWidth = w;
      bi->biHeight = h;  // bottom row first
      bi->biPlanes = 1;
      bi->biBitCount = 32;
      bi->biCompression = BI_RGB;
      bi->biSizeImage = static_cast<DWORD>(row * h);
      auto* dst = reinterpret_cast<BYTE*>(bi + 1);
      for (int y = 0; y < h; y++) memcpy(dst + (h - 1 - y) * row, bgra->data() + y * row, row);
      GlobalUnlock(g);
      if (SetClipboardData(CF_DIB, g)) {
        ok = true;
      } else {
        GlobalFree(g);
      }
    }
  }
  CloseClipboard();
  return ok;
}

std::string Utf8(const std::wstring& w) {
  if (w.empty()) return std::string();
  const int n = WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
  std::string out(n, '\0');
  WideCharToMultiByte(CP_UTF8, 0, w.c_str(), static_cast<int>(w.size()), out.data(), n, nullptr, nullptr);
  return out;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  // Global keys: register(id, modifiers, key) / unregister(id).
  hotkeys_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "keepnear/hotkeys",
      &flutter::StandardMethodCodec::GetInstance());
  hotkeys_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        const auto* args = std::get_if<flutter::EncodableList>(call.arguments());
        auto num = [args](size_t i) -> int {
          if (!args || args->size() <= i) return 0;
          if (const auto* v = std::get_if<int32_t>(&(*args)[i])) return *v;
          if (const auto* w = std::get_if<int64_t>(&(*args)[i])) return static_cast<int>(*w);
          return 0;
        };
        if (call.method_name() == "register") {
          const int id = num(0);
          UnregisterHotKey(GetHandle(), id);
          const BOOL ok = RegisterHotKey(GetHandle(), id,
                                         static_cast<UINT>(num(1)) | MOD_NOREPEAT,
                                         static_cast<UINT>(num(2)));
          result->Success(flutter::EncodableValue(ok != FALSE));
        } else if (call.method_name() == "unregister") {
          UnregisterHotKey(GetHandle(), num(0));
          result->Success(flutter::EncodableValue(true));
        } else {
          result->NotImplemented();
        }
      });
  // Show in folder: reveal([path, …]) → true when the files were chosen.
  shell_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "keepnear/shell",
      &flutter::StandardMethodCodec::GetInstance());
  shell_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        if (call.method_name() == "copy") {
          // copy({files: [...], bgra: bytes?, w, h})
          std::vector<std::wstring> files;
          const std::vector<uint8_t>* bgra = nullptr;
          const std::vector<uint8_t>* jpeg = nullptr;
          int w = 0, h = 0;
          if (const auto* m = std::get_if<flutter::EncodableMap>(call.arguments())) {
            auto at = [m](const char* k) -> const flutter::EncodableValue* {
              auto it = m->find(flutter::EncodableValue(std::string(k)));
              return it == m->end() ? nullptr : &it->second;
            };
            if (const auto* v = at("files")) {
              if (const auto* l = std::get_if<flutter::EncodableList>(v)) {
                for (const auto& f : *l) {
                  if (const auto* str = std::get_if<std::string>(&f)) files.push_back(Wide(*str));
                }
              }
            }
            if (const auto* v = at("bgra")) bgra = std::get_if<std::vector<uint8_t>>(v);
            if (const auto* v = at("jpeg")) jpeg = std::get_if<std::vector<uint8_t>>(v);
            if (const auto* v = at("w")) {
              if (const auto* i = std::get_if<int32_t>(v)) w = *i;
            }
            if (const auto* v = at("h")) {
              if (const auto* i = std::get_if<int32_t>(v)) h = *i;
            }
          }
          result->Success(flutter::EncodableValue(CopyToClipboard(GetHandle(), files, bgra, w, h, jpeg)));
          return;
        }
        if (call.method_name() == "owner") {
          // owner(message) -> "ok" / "no" / "none" / "error"; asked on a
          // thread of its own, the window goes on.
          std::wstring text;
          if (const auto* s = std::get_if<std::string>(call.arguments())) text = Wide(*s);
          auto* a = new OwnerAnswer{std::move(result), "error"};
          std::thread([hwnd = GetHandle(), text, a]() {
            a->answer = CheckOwner(hwnd, text);
            if (!PostMessageW(hwnd, kOwnerChecked, 0, reinterpret_cast<LPARAM>(a))) {
              // The window is gone, and with it who asked.
              a->result.release();
              delete a;
            }
          }).detach();
          return;
        }
        if (call.method_name() == "fit") {
          // Into the screen's free part (without the taskbar), when it is
          // bigger or partly outside. True: it was moved.
          const HWND hwnd = GetHandle();
          MONITORINFO mi{};
          mi.cbSize = sizeof(mi);
          RECT r{};
          bool moved = false;
          if (!IsZoomed(hwnd) && !IsIconic(hwnd) && GetWindowRect(hwnd, &r) &&
              GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mi)) {
            const RECT& a = mi.rcWork;
            const LONG w = std::min(r.right - r.left, a.right - a.left), h = std::min(r.bottom - r.top, a.bottom - a.top);
            const LONG x = std::max(a.left, std::min(r.left, a.right - w)), y = std::max(a.top, std::min(r.top, a.bottom - h));
            if (x != r.left || y != r.top || w != r.right - r.left || h != r.bottom - r.top) {
              moved = SetWindowPos(hwnd, nullptr, static_cast<int>(x), static_cast<int>(y), static_cast<int>(w), static_cast<int>(h), SWP_NOZORDER | SWP_NOACTIVATE) != FALSE;
            }
          }
          result->Success(flutter::EncodableValue(moved));
          return;
        }
        if (call.method_name() != "reveal") {
          result->NotImplemented();
          return;
        }
        std::vector<std::wstring> paths;
        if (const auto* args = std::get_if<flutter::EncodableList>(call.arguments())) {
          for (const auto& v : *args) {
            if (const auto* s = std::get_if<std::string>(&v)) paths.push_back(Wide(*s));
          }
        }
        result->Success(flutter::EncodableValue(Reveal(paths)));
      });
  OpenSnapChannel();
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  AllowDropWhenElevated();

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    start_watch::Drawn();
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OpenSnapChannel() {
  phone_snap::Start();
  snap_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "keepnear/snap",
      &flutter::StandardMethodCodec::GetInstance());
  auto tell = [this](const char* what) {
    return [this, what]() {
      if (snap_) snap_->InvokeMethod(what, nullptr);
    };
  };
  snap_->SetMethodCallHandler(
      [tell](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        const auto* m = std::get_if<flutter::EncodableMap>(call.arguments());
        auto at = [m](const char* k) -> const flutter::EncodableValue* {
          if (!m) return nullptr;
          auto it = m->find(flutter::EncodableValue(std::string(k)));
          return it == m->end() ? nullptr : &it->second;
        };
        auto text = [&at](const char* k) -> std::wstring {
          const auto* v = at(k);
          const auto* s = v ? std::get_if<std::string>(v) : nullptr;
          return s ? Wide(*s) : std::wstring();
        };
        const std::string& name = call.method_name();
        if (name == "target") {
          const phone_snap::Target t = phone_snap::Current();
          result->Success(flutter::EncodableValue(flutter::EncodableMap{
              {flutter::EncodableValue("hwnd"), flutter::EncodableValue(static_cast<int64_t>(reinterpret_cast<intptr_t>(t.hwnd)))},
              {flutter::EncodableValue("exe"), flutter::EncodableValue(Utf8(t.exe))},
              {flutter::EncodableValue("name"), flutter::EncodableValue(Utf8(t.name))},
              {flutter::EncodableValue("own"), flutter::EncodableValue(t.own)},
              {flutter::EncodableValue("elevated"), flutter::EncodableValue(t.elevated)},
          }));
        } else if (name == "menu") {
          std::vector<std::wstring> items;
          if (const auto* l = std::get_if<flutter::EncodableList>(call.arguments())) {
            for (const auto& v : *l) {
              if (const auto* s = std::get_if<std::string>(&v)) items.push_back(Wide(*s));
            }
          }
          result->Success(flutter::EncodableValue(phone_snap::Menu(items)));
        } else if (name == "note") {
          int hide = 0;
          if (const auto* v = at("hide")) {
            if (const auto* i = std::get_if<int32_t>(v)) hide = *i;
          }
          phone_snap::Note(text("text"), text("button"), tell("noteClicked"), hide);
          result->Success(flutter::EncodableValue(true));
        } else if (name == "paste") {
          int64_t h = 0;
          if (const auto* i = std::get_if<int32_t>(call.arguments())) h = *i;
          if (const auto* i = std::get_if<int64_t>(call.arguments())) h = *i;
          result->Success(flutter::EncodableValue(phone_snap::Paste(reinterpret_cast<HWND>(static_cast<intptr_t>(h)))));
        } else if (name == "tray") {
          phone_snap::Tray(LoadIcon(GetModuleHandle(nullptr), MAKEINTRESOURCE(IDI_APP_ICON)), text("tip"), tell("trayClicked"));
          result->Success(flutter::EncodableValue(true));
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::AllowDropWhenElevated() {
  if (!IsUserAnAdmin()) return;
  const HWND view = flutter_controller_->view()->GetNativeWindow();
  // desktop_drop's OLE target can never get anything here; without it,
  // Windows falls back to WM_DROPFILES.
  RevokeDragDrop(view);
  for (const HWND w : {view, GetHandle()}) {
    ChangeWindowMessageFilterEx(w, WM_DROPFILES, MSGFLT_ALLOW, nullptr);
    ChangeWindowMessageFilterEx(w, WM_COPYDATA, MSGFLT_ALLOW, nullptr);
    ChangeWindowMessageFilterEx(w, 0x0049 /* WM_COPYGLOBALDATA */, MSGFLT_ALLOW, nullptr);
  }
  DragAcceptFiles(view, TRUE);
  SetWindowSubclass(view, DropSubclass, 1, reinterpret_cast<DWORD_PTR>(this));
  admin_drop_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "desktop_drop",
      &flutter::StandardMethodCodec::GetInstance());
}

void FlutterWindow::OnFilesDropped(HDROP drop) {
  POINT pt{};
  DragQueryPoint(drop, &pt);  // the view's own coordinates, as desktop_drop
  flutter::EncodableList files;
  const UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
  for (UINT i = 0; i < count; ++i) {
    const UINT len = DragQueryFileW(drop, i, nullptr, 0);
    std::wstring name(len, L'\0');
    DragQueryFileW(drop, i, name.data(), len + 1);
    files.push_back(flutter::EncodableValue(Utf8(name)));
  }
  DragFinish(drop);
  if (!admin_drop_ || files.empty()) return;
  admin_drop_->InvokeMethod("entered", std::make_unique<flutter::EncodableValue>(flutter::EncodableList{
                                           flutter::EncodableValue(double(pt.x)), flutter::EncodableValue(double(pt.y))}));
  admin_drop_->InvokeMethod("performOperation", std::make_unique<flutter::EncodableValue>(files));
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_ && admin_drop_) {
    RemoveWindowSubclass(flutter_controller_->view()->GetNativeWindow(), DropSubclass, 1);
  }
  admin_drop_ = nullptr;
  hotkeys_ = nullptr;
  phone_snap::Stop();
  snap_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == start_watch::kRedraw) {
    // The window stays white: a new frame, and its surface made anew (one
    // row less and back).
    if (flutter_controller_ && flutter_controller_->view()) {
      flutter_controller_->engine()->SetNextFrameCallback([]() { start_watch::Frame(); });
      const HWND view = flutter_controller_->view()->GetNativeWindow();
      RECT r{};
      GetClientRect(hwnd, &r);
      if (r.right > 0 && r.bottom > 1) {
        SetWindowPos(view, nullptr, 0, 0, r.right, r.bottom - 1, SWP_NOZORDER | SWP_NOACTIVATE);
        SetWindowPos(view, nullptr, 0, 0, r.right, r.bottom, SWP_NOZORDER | SWP_NOACTIVATE);
      }
      flutter_controller_->ForceRedraw();
      RedrawWindow(hwnd, nullptr, nullptr, RDW_INVALIDATE | RDW_ALLCHILDREN);
    }
    return 0;
  }
  if (message == kOwnerChecked) {
    std::unique_ptr<OwnerAnswer> a(reinterpret_cast<OwnerAnswer*>(lparam));
    if (flutter_controller_) {
      a->result->Success(flutter::EncodableValue(a->answer));
    } else {
      a->result.release();
    }
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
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
    case WM_HOTKEY:
      if (hotkeys_) {
        hotkeys_->InvokeMethod("pressed", std::make_unique<flutter::EncodableValue>(static_cast<int32_t>(wparam)));
      }
      return 0;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
