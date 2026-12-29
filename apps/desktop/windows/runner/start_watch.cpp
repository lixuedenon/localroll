// apps/desktop/windows/runner/start_watch.cpp
#include "start_watch.h"

#include <shellapi.h>
#include <shlobj.h>

#include <atomic>
#include <string>
#include <thread>
#include <utility>

#include "start_words.h"

namespace start_watch {
namespace {

std::atomic<bool> g_drawn{false};
std::atomic<bool> g_over{false};
std::atomic<HWND> g_app{nullptr};
std::atomic<bool> g_trouble{false};

constexpr int kUpdate = 101, kAgain = 102, kLog = 103, kClose = 104;
constexpr ULONGLONG kQuiet = 700;       // opens in this time: nothing shown
constexpr ULONGLONG kTooLong = 45000;   // nothing drawn after this: trouble

const StartWords* g_words = nullptr;
std::wstring g_graphics;
bool g_basic = false;
HFONT g_big = nullptr, g_small = nullptr;
int g_dpi = 96;

int Px(int v) { return MulDiv(v, g_dpi, 96); }

const StartWords* Words() {
  wchar_t name[LOCALE_NAME_MAX_LENGTH] = L"en";
  LCIDToLocaleName(MAKELCID(GetUserDefaultUILanguage(), SORT_DEFAULT), name, LOCALE_NAME_MAX_LENGTH, 0);
  std::wstring n = name;
  std::wstring want = n.substr(0, n.find(L'-'));
  // (Tried by the build machine: in this language.)
  wchar_t tried[16] = L"";
  if (GetEnvironmentVariableW(L"KEEPNEAR_TRY_TROUBLE", tried, 16) > 0 && tried[0] >= L'a') want = tried;
  if (want == L"zh" && (n.find(L"TW") != std::wstring::npos || n.find(L"HK") != std::wstring::npos ||
                        n.find(L"MO") != std::wstring::npos || n.find(L"Hant") != std::wstring::npos)) {
    want = L"zh-Hant";
  }
  for (const auto& w : kStartWords) {
    if (want == w.lang) return &w;
  }
  return &kStartWords[0];
}

void Graphics() {
  DISPLAY_DEVICEW d{};
  d.cb = sizeof(d);
  for (DWORD i = 0; EnumDisplayDevicesW(nullptr, i, &d, 0); ++i) {
    if (d.StateFlags & DISPLAY_DEVICE_PRIMARY_DEVICE) {
      g_graphics = d.DeviceString;
      break;
    }
  }
  g_basic = g_graphics.find(L"Basic") != std::wstring::npos && g_graphics.find(L"Microsoft") != std::wstring::npos;
}

std::wstring LogDir() {
  PWSTR p = nullptr;
  std::wstring out;
  if (SUCCEEDED(SHGetKnownFolderPath(FOLDERID_RoamingAppData, 0, nullptr, &p))) {
    out = std::wstring(p) + L"\\io.github.lixuedenon\\localroll_desktop\\logs";
  }
  CoTaskMemFree(p);
  return out;
}

// Noted beside the log; Keepnear puts it into the log at its next start.
void Note(const char* why) {
  const std::wstring dir = LogDir();
  if (dir.empty()) return;
  SHCreateDirectoryExW(nullptr, dir.c_str(), nullptr);
  const HANDLE f = CreateFileW((dir + L"\\start-trouble.txt").c_str(), FILE_APPEND_DATA, FILE_SHARE_READ, nullptr,
                               OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (f == INVALID_HANDLE_VALUE) return;
  SYSTEMTIME t;
  GetLocalTime(&t);
  char g[256] = "";
  WideCharToMultiByte(CP_UTF8, 0, g_graphics.c_str(), -1, g, sizeof(g) - 1, nullptr, nullptr);
  char line[512];
  const int n = wsprintfA(line, "%04d-%02d-%02d %02d:%02d:%02d %s; graphics: %s\r\n", t.wYear, t.wMonth, t.wDay, t.wHour,
                          t.wMinute, t.wSecond, why, g);
  DWORD done = 0;
  WriteFile(f, line, static_cast<DWORD>(n), &done, nullptr);
  CloseHandle(f);
}

// The text under the title.
std::wstring Body();

// Is Keepnear's window, in front, nothing but white? (It is dark while it
// starts.)
bool AllWhite() {
  const HWND w = g_app;
  if (!w || !IsWindowVisible(w) || IsIconic(w) || GetForegroundWindow() != w) return false;
  RECT r{};
  if (!GetClientRect(w, &r) || r.right < 200 || r.bottom < 200) return false;
  POINT o{0, 0};
  ClientToScreen(w, &o);
  const HDC dc = GetDC(nullptr);
  int seen = 0;
  bool white = true;
  for (int y = 1; y <= 5 && white; ++y) {
    for (int x = 1; x <= 5; ++x) {
      const COLORREF c = GetPixel(dc, o.x + r.right * x / 6, o.y + r.bottom * y / 6);
      if (c == CLR_INVALID) continue;
      ++seen;
      if (c != RGB(255, 255, 255)) {
        white = false;
        break;
      }
    }
  }
  // The very edges too (Keepnear's own title bar and side bar are never
  // white; a white page being read may be, in the middle).
  for (int i = 1; i <= 6 && white; ++i) {
    const POINT edge[] = {{r.right * i / 7, 6}, {6, r.bottom * i / 7}, {r.right * i / 7, r.bottom - 6}};
    for (const POINT& e : edge) {
      if (GetPixel(dc, o.x + e.x, o.y + e.y) != RGB(255, 255, 255)) white = false;
    }
  }
  ReleaseDC(nullptr, dc);
  return white && seen > 15;
}

LRESULT CALLBACK Proc(HWND h, UINT m, WPARAM wp, LPARAM lp) {
  switch (m) {
    case WM_PAINT: {
      PAINTSTRUCT ps;
      const HDC dc = BeginPaint(h, &ps);
      RECT r;
      GetClientRect(h, &r);
      FillRect(dc, &r, static_cast<HBRUSH>(GetStockObject(WHITE_BRUSH)));
      SetBkMode(dc, TRANSPARENT);
      const UINT rtl = std::wstring(g_words->lang) == L"ar" ? DT_RTLREADING | DT_RIGHT : 0;
      if (g_trouble) {
        RECT t{Px(22), Px(18), r.right - Px(22), Px(50)};
        SetTextColor(dc, RGB(28, 36, 51));
        SelectObject(dc, g_big);
        DrawTextW(dc, g_words->title, -1, &t, DT_NOPREFIX | DT_SINGLELINE | rtl);
        const std::wstring body = Body();
        RECT b{Px(22), Px(54), r.right - Px(22), r.bottom - Px(56)};
        SelectObject(dc, g_small);
        SetTextColor(dc, RGB(70, 80, 100));
        DrawTextW(dc, body.c_str(), -1, &b, DT_NOPREFIX | DT_WORDBREAK | rtl);
      } else {
        RECT t{0, Px(26), r.right, Px(62)};
        SetTextColor(dc, RGB(28, 36, 51));
        SelectObject(dc, g_big);
        DrawTextW(dc, L"Keepnear", -1, &t, DT_NOPREFIX | DT_SINGLELINE | DT_CENTER);
        RECT b{0, Px(64), r.right, Px(94)};
        SelectObject(dc, g_small);
        SetTextColor(dc, RGB(91, 103, 128));
        DrawTextW(dc, g_words->opening, -1, &b, DT_NOPREFIX | DT_SINGLELINE | DT_CENTER);
      }
      EndPaint(h, &ps);
      return 0;
    }
    case WM_COMMAND: {
      const int id = LOWORD(wp);
      if (id == kUpdate) ShellExecuteW(nullptr, L"open", L"ms-settings:windowsupdate", nullptr, nullptr, SW_SHOWNORMAL);
      if (id == kLog) ShellExecuteW(nullptr, L"open", LogDir().c_str(), nullptr, nullptr, SW_SHOWNORMAL);
      if (id == kAgain) {
        wchar_t exe[MAX_PATH] = L"";
        GetModuleFileNameW(nullptr, exe, MAX_PATH);
        // The new one starts a moment after this one is gone (only one may
        // run at a time).
        std::wstring args = L"/c ping -n 3 127.0.0.1 >nul & start \"\" \"" + std::wstring(exe) + L"\"";
        ShellExecuteW(nullptr, L"open", L"cmd.exe", args.c_str(), nullptr, SW_HIDE);
        TerminateProcess(GetCurrentProcess(), 0);
      }
      if (id == kClose) DestroyWindow(h);
      return 0;
    }
    case WM_CLOSE:
      DestroyWindow(h);
      return 0;
    case WM_DESTROY:
      PostQuitMessage(0);
      return 0;
  }
  return DefWindowProcW(h, m, wp, lp);
}

std::wstring Body() {
  std::wstring body = g_basic ? g_words->driver : g_words->other;
  if (!g_graphics.empty()) body += L"\n(" + g_graphics + L")";
  return body;
}

HWND Open(bool trouble) {
  int w = Px(300), h = Px(122);
  const std::pair<int, const wchar_t*> all[] = {
      {kUpdate, g_words->update}, {kAgain, g_words->again}, {kLog, g_words->log}, {kClose, g_words->close}};
  int wide[4] = {};
  if (trouble) {
    // As wide as the buttons of this language, as high as its text.
    const HDC dc = GetDC(nullptr);
    const HGDIOBJ old = SelectObject(dc, g_small);
    int sum = Px(18) * 2 - Px(8);
    for (int i = 0; i < 4; ++i) {
      SIZE s{};
      GetTextExtentPoint32W(dc, all[i].second, lstrlenW(all[i].second), &s);
      wide[i] = s.cx + Px(24);
      sum += wide[i] + Px(8);
    }
    w = sum > Px(540) ? sum : Px(540);
    RECT t{0, 0, w - Px(44), 0};
    const std::wstring body = Body();
    DrawTextW(dc, body.c_str(), -1, &t, DT_NOPREFIX | DT_WORDBREAK | DT_CALCRECT);
    SelectObject(dc, old);
    ReleaseDC(nullptr, dc);
    RECT full{0, 0, w, Px(54) + t.bottom + Px(18) + Px(30) + Px(16)};
    AdjustWindowRectEx(&full, WS_POPUP | WS_CAPTION | WS_SYSMENU, FALSE, WS_EX_TOPMOST);
    w = full.right - full.left;
    h = full.bottom - full.top;
  }
  RECT area{};
  SystemParametersInfoW(SPI_GETWORKAREA, 0, &area, 0);
  const DWORD style = trouble ? (WS_POPUP | WS_CAPTION | WS_SYSMENU) : (WS_POPUP | WS_BORDER);
  const HWND win = CreateWindowExW(WS_EX_TOPMOST | (trouble ? 0 : WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE), L"KeepnearStart",
                                   L"Keepnear", style, (area.left + area.right - w) / 2, (area.top + area.bottom - h) / 2, w, h,
                                   nullptr, nullptr, GetModuleHandleW(nullptr), nullptr);
  if (!win) return nullptr;
  if (trouble) {
    RECT r;
    GetClientRect(win, &r);
    int x = Px(18);
    const int y = r.bottom - Px(46);
    for (int i = 0; i < 4; ++i) {
      const HWND b = CreateWindowExW(0, L"BUTTON", all[i].second, WS_CHILD | WS_VISIBLE | WS_TABSTOP, x, y, wide[i], Px(30), win,
                                     reinterpret_cast<HMENU>(static_cast<INT_PTR>(all[i].first)), GetModuleHandleW(nullptr), nullptr);
      SendMessageW(b, WM_SETFONT, reinterpret_cast<WPARAM>(g_small), TRUE);
      x += wide[i] + Px(8);
    }
  }
  ShowWindow(win, trouble ? SW_SHOWNORMAL : SW_SHOWNOACTIVATE);
  UpdateWindow(win);
  return win;
}

void Run(ULONGLONG began, bool test) {
  g_words = Words();
  Graphics();
  {
    const HDC dc = GetDC(nullptr);
    g_dpi = GetDeviceCaps(dc, LOGPIXELSX);
    ReleaseDC(nullptr, dc);
  }
  g_big = CreateFontW(-Px(19), 0, 0, 0, FW_SEMIBOLD, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
  g_small = CreateFontW(-Px(14), 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, CLEARTYPE_QUALITY, 0, L"Segoe UI");
  WNDCLASSW c{};
  c.lpfnWndProc = Proc;
  c.hInstance = GetModuleHandleW(nullptr);
  c.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  c.lpszClassName = L"KeepnearStart";
  RegisterClassW(&c);

  HWND opening = nullptr;
  ULONGLONG drawnAt = 0, whiteSince = 0;
  const char* why = nullptr;
  MSG msg;
  while (!g_over && !why) {
    while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
      if (msg.message == WM_QUIT) {
        opening = nullptr;
        continue;
      }
      TranslateMessage(&msg);
      DispatchMessageW(&msg);
    }
    const ULONGLONG now = GetTickCount64();
    if (!g_drawn || test) {
      if (!opening && now - began > kQuiet && now - began < kQuiet + 2000) opening = Open(false);
      if (now - began > (test ? 6000 : kTooLong)) why = "nothing drawn";
    } else {
      if (!drawnAt) drawnAt = now;
      if (opening) {
        DestroyWindow(opening);
        opening = nullptr;
      }
      // Said to be drawn, but is it to be seen?
      if (AllWhite()) {
        if (!whiteSince) whiteSince = now;
        if (now - whiteSince > 20000) why = "window stays white";
      } else {
        whiteSince = 0;
        if (now - drawnAt > 25000) break;
      }
    }
    Sleep(100);
  }
  if (opening) DestroyWindow(opening);
  if (!why || g_over) return;
  while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
  }
  Note(why);
  g_trouble = true;
  const HWND win = Open(true);
  if (!win) return;
  SetTimer(win, 1, 500, nullptr);
  while (!g_over && GetMessageW(&msg, nullptr, 0, 0) > 0) {
    // It came after all.
    if (!test && g_drawn && whiteSince == 0) {
      DestroyWindow(win);
      continue;
    }
    if (!IsDialogMessageW(win, &msg)) {
      TranslateMessage(&msg);
      DispatchMessageW(&msg);
    }
  }
}

}  // namespace

void Begin() {
  // Not for its small helpers, nor when it starts quietly with Windows.
  const std::wstring line = GetCommandLineW();
  wchar_t test[16] = L"";
  const bool trying = GetEnvironmentVariableW(L"KEEPNEAR_TRY_TROUBLE", test, 16) > 0;
  if (line.find(L" --") != std::wstring::npos && !trying) return;
  std::thread(Run, GetTickCount64(), trying).detach();
}

void Window(HWND window) { g_app = window; }

void Drawn() { g_drawn = true; }

void End() { g_over = true; }

}  // namespace start_watch
