// apps/desktop/windows/runner/phone_snap.cpp
#include "phone_snap.h"

#include <shellapi.h>
#include <windowsx.h>

#include <algorithm>

namespace phone_snap {
namespace {

constexpr wchar_t kNoteClass[] = L"KeepnearNote";
constexpr wchar_t kHelpClass[] = L"KeepnearSnapHelp";
constexpr UINT kTrayMessage = WM_APP + 0x240;
constexpr UINT kTrayId = 1;
constexpr UINT_PTR kHideTimer = 1;

HWINEVENTHOOK g_hook = nullptr;
HWND g_last = nullptr;  // the last program's window at the front
HWND g_help = nullptr;  // owns the menu and the icon beside the clock
HWND g_note = nullptr;
std::wstring g_text, g_button;
RECT g_button_rect{};
bool g_over = false;
std::function<void()> g_on_button, g_on_tray;
HICON g_icon = nullptr;
std::wstring g_tip;
UINT g_taskbar_made = 0;

bool Own(HWND h) {
  DWORD pid = 0;
  GetWindowThreadProcessId(h, &pid);
  return pid == GetCurrentProcessId();
}

// The taskbar, its overflow, the desktop: not a program to paste into.
bool Shell(HWND h) {
  wchar_t c[96] = L"";
  GetClassNameW(h, c, 96);
  for (const wchar_t* s : {L"Shell_TrayWnd", L"Shell_SecondaryTrayWnd", L"NotifyIconOverflowWindow",
                           L"TopLevelWindowForOverflowXamlIsland", L"XamlExplorerHostIslandWindow", L"Progman", L"WorkerW",
                           L"Windows.UI.Core.CoreWindow", L"ForegroundStaging"}) {
    if (lstrcmpiW(c, s) == 0) return true;
  }
  return false;
}

void Remember(HWND h) {
  if (h && IsWindow(h) && IsWindowVisible(h) && h != g_note && h != g_help && !Shell(h)) g_last = h;
}

void CALLBACK OnFront(HWINEVENTHOOK, DWORD, HWND h, LONG object, LONG, DWORD, DWORD) {
  if (object == OBJID_WINDOW) Remember(h);
}

bool Elevated(HANDLE process) {
  HANDLE token = nullptr;
  TOKEN_ELEVATION e{};
  DWORD n = 0;
  bool yes = false;
  if (OpenProcessToken(process, TOKEN_QUERY, &token)) {
    if (GetTokenInformation(token, TokenElevation, &e, sizeof(e), &n)) yes = e.TokenIsElevated != 0;
    CloseHandle(token);
  }
  return yes;
}

int Scale(HWND h, int v) {
  HDC dc = GetDC(h);
  const int dpi = dc ? GetDeviceCaps(dc, LOGPIXELSX) : 96;
  if (dc) ReleaseDC(h, dc);
  return MulDiv(v, dpi, 96);
}

HFONT Font(HWND h, int size, bool bold) {
  LOGFONTW f{};
  f.lfHeight = -Scale(h, size);
  f.lfWeight = bold ? FW_SEMIBOLD : FW_NORMAL;
  f.lfQuality = CLEARTYPE_QUALITY;
  f.lfCharSet = DEFAULT_CHARSET;
  lstrcpynW(f.lfFaceName, L"Segoe UI", LF_FACESIZE);
  return CreateFontIndirectW(&f);
}

void PaintNote(HWND h) {
  PAINTSTRUCT ps;
  HDC dc = BeginPaint(h, &ps);
  RECT r;
  GetClientRect(h, &r);
  HBRUSH paper = CreateSolidBrush(RGB(255, 255, 255));
  FillRect(dc, &r, paper);
  DeleteObject(paper);
  HBRUSH edge = CreateSolidBrush(RGB(0x2F, 0x6B, 0xFF));
  RECT bar{0, 0, Scale(h, 5), r.bottom};
  FillRect(dc, &bar, edge);
  FrameRect(dc, &r, edge);
  DeleteObject(edge);
  SetBkMode(dc, TRANSPARENT);
  const int pad = Scale(h, 16);
  HFONT font = Font(h, 14, false), bold = Font(h, 14, true);
  RECT t{pad + Scale(h, 4), pad, g_button.empty() ? r.right - pad : g_button_rect.left - Scale(h, 12), r.bottom - pad / 2};
  HGDIOBJ old = SelectObject(dc, font);
  SetTextColor(dc, RGB(0x16, 0x21, 0x3E));
  RECT need = t;
  DrawTextW(dc, g_text.c_str(), -1, &need, DT_WORDBREAK | DT_CALCRECT | DT_NOPREFIX);
  t.top = std::max<LONG>(pad / 2, (r.bottom - (need.bottom - need.top)) / 2);
  DrawTextW(dc, g_text.c_str(), -1, &t, DT_WORDBREAK | DT_NOPREFIX);
  if (!g_button.empty()) {
    HBRUSH b = CreateSolidBrush(g_over ? RGB(0xDF, 0xE9, 0xFF) : RGB(0xEE, 0xF3, 0xFF));
    HPEN pen = CreatePen(PS_SOLID, 1, RGB(0xB9, 0xCD, 0xF5));
    HGDIOBJ ob = SelectObject(dc, b), op = SelectObject(dc, pen);
    const int round = Scale(h, 8);
    RoundRect(dc, g_button_rect.left, g_button_rect.top, g_button_rect.right, g_button_rect.bottom, round, round);
    SelectObject(dc, ob);
    SelectObject(dc, op);
    DeleteObject(b);
    DeleteObject(pen);
    SelectObject(dc, bold);
    SetTextColor(dc, RGB(0x1E, 0x55, 0xD6));
    RECT br = g_button_rect;
    DrawTextW(dc, g_button.c_str(), -1, &br, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
  }
  SelectObject(dc, old);
  DeleteObject(font);
  DeleteObject(bold);
  EndPaint(h, &ps);
}

LRESULT CALLBACK NoteProc(HWND h, UINT m, WPARAM w, LPARAM l) {
  switch (m) {
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;  // the program at the front keeps the keyboard
    case WM_PAINT:
      PaintNote(h);
      return 0;
    case WM_ERASEBKGND:
      return 1;
    case WM_MOUSEMOVE: {
      const POINT p{GET_X_LPARAM(l), GET_Y_LPARAM(l)};
      const bool over = !g_button.empty() && PtInRect(&g_button_rect, p);
      if (over != g_over) {
        g_over = over;
        InvalidateRect(h, nullptr, FALSE);
      }
      TRACKMOUSEEVENT t{sizeof(t), TME_LEAVE, h, 0};
      TrackMouseEvent(&t);
      SetCursor(LoadCursor(nullptr, over ? IDC_HAND : IDC_ARROW));
      return 0;
    }
    case WM_MOUSELEAVE:
      g_over = false;
      InvalidateRect(h, nullptr, FALSE);
      return 0;
    case WM_LBUTTONUP: {
      const POINT p{GET_X_LPARAM(l), GET_Y_LPARAM(l)};
      if (!g_button.empty() && PtInRect(&g_button_rect, p) && g_on_button) {
        auto go = g_on_button;
        go();
      }
      return 0;
    }
    case WM_TIMER:
      if (w == kHideTimer) {
        KillTimer(h, kHideTimer);
        ShowWindow(h, SW_HIDE);
      }
      return 0;
  }
  return DefWindowProcW(h, m, w, l);
}

void AddIcon() {
  if (!g_help || g_tip.empty()) return;
  NOTIFYICONDATAW n{};
  n.cbSize = sizeof(n);
  n.hWnd = g_help;
  n.uID = kTrayId;
  n.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  n.uCallbackMessage = kTrayMessage;
  n.hIcon = g_icon;
  lstrcpynW(n.szTip, g_tip.c_str(), 128);
  if (!Shell_NotifyIconW(NIM_MODIFY, &n)) Shell_NotifyIconW(NIM_ADD, &n);
}

LRESULT CALLBACK HelpProc(HWND h, UINT m, WPARAM w, LPARAM l) {
  if (m == kTrayMessage) {
    if (LOWORD(l) == WM_LBUTTONUP || LOWORD(l) == WM_RBUTTONUP) {
      if (g_on_tray) {
        auto go = g_on_tray;
        go();
      }
    }
    return 0;
  }
  // Explorer began anew: its icons are gone.
  if (g_taskbar_made && m == g_taskbar_made) {
    AddIcon();
    return 0;
  }
  return DefWindowProcW(h, m, w, l);
}

void MakeHelp() {
  if (g_help) return;
  WNDCLASSW c{};
  c.lpfnWndProc = HelpProc;
  c.hInstance = GetModuleHandleW(nullptr);
  c.lpszClassName = kHelpClass;
  RegisterClassW(&c);
  g_taskbar_made = RegisterWindowMessageW(L"TaskbarCreated");
  g_help = CreateWindowExW(WS_EX_TOOLWINDOW, kHelpClass, L"", WS_POPUP, 0, 0, 0, 0, nullptr, nullptr, c.hInstance, nullptr);
}

}  // namespace

void Start() {
  MakeHelp();
  Remember(GetForegroundWindow());
  if (!g_hook) {
    g_hook = SetWinEventHook(EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND, nullptr, OnFront, 0, 0, WINEVENT_OUTOFCONTEXT);
  }
}

void Stop() {
  if (g_hook) UnhookWinEvent(g_hook);
  g_hook = nullptr;
  Tray(nullptr, L"", nullptr);
  g_on_button = nullptr;
  if (g_note) DestroyWindow(g_note);
  if (g_help) DestroyWindow(g_help);
  g_note = g_help = nullptr;
}

Target Current() {
  Target t;
  HWND h = GetForegroundWindow();
  if (!h || h == g_note || h == g_help || Shell(h)) h = g_last;
  if (!h || !IsWindow(h)) return t;
  t.hwnd = h;
  t.own = Own(h);
  DWORD pid = 0;
  GetWindowThreadProcessId(h, &pid);
  if (HANDLE p = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid)) {
    wchar_t path[MAX_PATH] = L"";
    DWORD n = MAX_PATH;
    if (QueryFullProcessImageNameW(p, 0, path, &n)) {
      const std::wstring full(path);
      const size_t cut = full.find_last_of(L'\\');
      t.exe = cut == std::wstring::npos ? full : full.substr(cut + 1);
      DWORD none = 0;
      if (const DWORD size = GetFileVersionInfoSizeW(path, &none)) {
        std::vector<BYTE> data(size);
        struct Lang {
          WORD lang, page;
        }* lang = nullptr;
        UINT len = 0;
        if (GetFileVersionInfoW(path, 0, size, data.data()) &&
            VerQueryValueW(data.data(), L"\\VarFileInfo\\Translation", reinterpret_cast<void**>(&lang), &len) && len >= sizeof(Lang)) {
          wchar_t key[80];
          wsprintfW(key, L"\\StringFileInfo\\%04x%04x\\FileDescription", lang->lang, lang->page);
          wchar_t* text = nullptr;
          if (VerQueryValueW(data.data(), key, reinterpret_cast<void**>(&text), &len) && len > 0 && text) t.name = text;
        }
      }
    }
    t.elevated = Elevated(p) && !Elevated(GetCurrentProcess());
    CloseHandle(p);
  }
  return t;
}

int Menu(const std::vector<std::wstring>& items) {
  MakeHelp();
  HMENU menu = CreatePopupMenu();
  if (!menu) return -1;
  for (size_t i = 0; i < items.size(); i++) {
    const std::wstring& s = items[i];
    if (s.empty()) {
      AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    } else if (s[0] == L'\x01') {
      AppendMenuW(menu, MF_STRING | MF_GRAYED, 0, s.c_str() + 1);
    } else {
      AppendMenuW(menu, MF_STRING, i + 1, s.c_str());
    }
  }
  HWND before = Current().hwnd;
  POINT p{};
  GetCursorPos(&p);
  // The menu needs a window of ours at the front to close when clicked
  // beside; the program comes back to the front afterwards.
  SetForegroundWindow(g_help);
  const int got = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_LEFTBUTTON | TPM_BOTTOMALIGN, p.x, p.y, 0, g_help, nullptr);
  PostMessageW(g_help, WM_NULL, 0, 0);
  DestroyMenu(menu);
  if (before && IsWindow(before)) SetForegroundWindow(before);
  return got - 1;
}

void Note(const std::wstring& text, const std::wstring& button, std::function<void()> on_button, int hide_after_ms) {
  if (text.empty()) {
    if (g_note) ShowWindow(g_note, SW_HIDE);
    g_on_button = nullptr;
    return;
  }
  if (!g_note) {
    WNDCLASSW c{};
    c.lpfnWndProc = NoteProc;
    c.hInstance = GetModuleHandleW(nullptr);
    c.lpszClassName = kNoteClass;
    c.hCursor = LoadCursor(nullptr, IDC_ARROW);
    RegisterClassW(&c);
    g_note = CreateWindowExW(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, kNoteClass, L"Keepnear", WS_POPUP, 0, 0, 10, 10, nullptr,
                             nullptr, c.hInstance, nullptr);
    if (!g_note) return;
  }
  g_text = text;
  g_button = button;
  g_on_button = std::move(on_button);
  g_over = false;
  // On the screen where the work is.
  HWND near_to = Current().hwnd;
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  GetMonitorInfoW(MonitorFromWindow(near_to ? near_to : g_note, MONITOR_DEFAULTTOPRIMARY), &mi);
  SetWindowPos(g_note, HWND_TOPMOST, mi.rcWork.left, mi.rcWork.top, 0, 0, SWP_NOSIZE | SWP_NOACTIVATE);
  const int pad = Scale(g_note, 16), w = Scale(g_note, 380);
  int bw = 0;
  const int bh = Scale(g_note, 34);
  HDC dc = GetDC(g_note);
  HFONT font = Font(g_note, 14, false), bold = Font(g_note, 14, true);
  HGDIOBJ old = SelectObject(dc, bold);
  if (!button.empty()) {
    SIZE s{};
    GetTextExtentPoint32W(dc, button.c_str(), static_cast<int>(button.size()), &s);
    bw = s.cx + Scale(g_note, 24);
  }
  SelectObject(dc, font);
  RECT need{0, 0, w - 2 * pad - Scale(g_note, 4) - (bw ? bw + Scale(g_note, 12) : 0), 0};
  DrawTextW(dc, text.c_str(), -1, &need, DT_WORDBREAK | DT_CALCRECT | DT_NOPREFIX);
  SelectObject(dc, old);
  DeleteObject(font);
  DeleteObject(bold);
  ReleaseDC(g_note, dc);
  const int h = std::max<int>(need.bottom, bw ? bh : 0) + 2 * pad;
  g_button_rect = RECT{w - pad - bw, (h - bh) / 2, w - pad, (h + bh) / 2};
  const int gap = Scale(g_note, 18);
  SetWindowPos(g_note, HWND_TOPMOST, mi.rcWork.right - w - gap, mi.rcWork.bottom - h - gap, w, h, SWP_NOACTIVATE | SWP_SHOWWINDOW);
  InvalidateRect(g_note, nullptr, TRUE);
  KillTimer(g_note, kHideTimer);
  if (hide_after_ms > 0) SetTimer(g_note, kHideTimer, hide_after_ms, nullptr);
}

std::string Paste(HWND target) {
  if (!target || !IsWindow(target)) return "gone";
  HWND front = GetForegroundWindow();
  // One of its own windows (a dialog) or itself: else the work went on
  // somewhere else, and a photo dropped in there would only disturb.
  if (front != target && GetAncestor(front, GA_ROOTOWNER) != GetAncestor(target, GA_ROOTOWNER)) return "moved";
  if (Current().elevated) return "elevated";
  std::vector<INPUT> in;
  auto key = [&in](WORD vk, bool up) {
    INPUT i{};
    i.type = INPUT_KEYBOARD;
    i.ki.wVk = vk;
    i.ki.wScan = static_cast<WORD>(MapVirtualKeyW(vk, MAPVK_VK_TO_VSC));
    i.ki.dwFlags = up ? KEYEVENTF_KEYUP : 0;
    in.push_back(i);
  };
  // Held at this moment: let go first, else it would be another shortcut.
  for (WORD vk : {static_cast<WORD>(VK_SHIFT), static_cast<WORD>(VK_MENU), static_cast<WORD>(VK_LWIN), static_cast<WORD>(VK_RWIN)}) {
    if (GetAsyncKeyState(vk) & 0x8000) key(vk, true);
  }
  key(VK_CONTROL, false);
  key('V', false);
  key('V', true);
  key(VK_CONTROL, true);
  return SendInput(static_cast<UINT>(in.size()), in.data(), sizeof(INPUT)) == in.size() ? "ok" : "elevated";
}

void Tray(HICON icon, const std::wstring& tip, std::function<void()> on_click) {
  if (tip.empty()) {
    if (g_help && !g_tip.empty()) {
      NOTIFYICONDATAW n{};
      n.cbSize = sizeof(n);
      n.hWnd = g_help;
      n.uID = kTrayId;
      Shell_NotifyIconW(NIM_DELETE, &n);
    }
    g_tip.clear();
    g_on_tray = nullptr;
    return;
  }
  MakeHelp();
  g_icon = icon;
  g_tip = tip;
  g_on_tray = std::move(on_click);
  AddIcon();
}

}  // namespace phone_snap
