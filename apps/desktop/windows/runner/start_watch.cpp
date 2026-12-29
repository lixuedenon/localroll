// apps/desktop/windows/runner/start_watch.cpp
#include "start_watch.h"

#include <d3d11.h>
#include <shellapi.h>
#include <shlobj.h>

#include <atomic>
#include <cstdio>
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
std::atomic<int> g_frames{0};
std::atomic<ULONGLONG> g_drawnAt{0};
ULONGLONG g_began = 0;

// Opened again by itself: not a second time.
bool g_again = false;
// The build machine: as if the window were white, the first time.
bool g_try_white = false;

constexpr int kUpdate = 101, kAgain = 102, kLog = 103, kClose = 104;
constexpr ULONGLONG kQuiet = 700;       // opens in this time: nothing shown
constexpr ULONGLONG kTooLong = 45000;   // nothing drawn after this: trouble

const StartWords* g_words = nullptr;
std::wstring g_graphics;
std::string g_driver;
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
      // Its driver: where Windows keeps this card's settings.
      std::wstring key = d.DeviceKey;
      const std::wstring top = L"\\Registry\\Machine\\";
      if (key.size() > top.size() && _wcsnicmp(key.c_str(), top.c_str(), top.size()) == 0) key = key.substr(top.size());
      for (const wchar_t* name : {L"DriverVersion", L"DriverDate"}) {
        wchar_t v[64] = L"";
        DWORD n = sizeof(v);
        if (RegGetValueW(HKEY_LOCAL_MACHINE, key.c_str(), name, RRF_RT_REG_SZ, nullptr, v, &n) != ERROR_SUCCESS) continue;
        char u[128] = "";
        WideCharToMultiByte(CP_UTF8, 0, v, -1, u, sizeof(u) - 1, nullptr, nullptr);
        g_driver += (g_driver.empty() ? "driver " : " of ") + std::string(u);
      }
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

// Noted beside the log; Keepnear puts it into the log a little later, or at
// its next start.
void Note(const std::string& what) {
  const std::wstring dir = LogDir();
  if (dir.empty()) return;
  SHCreateDirectoryExW(nullptr, dir.c_str(), nullptr);
  const HANDLE f = CreateFileW((dir + L"\\start-trouble.txt").c_str(), FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_DELETE, nullptr,
                               OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (f == INVALID_HANDLE_VALUE) return;
  SYSTEMTIME t;
  GetLocalTime(&t);
  char at[40] = "";
  snprintf(at, sizeof(at), "%04d-%02d-%02d %02d:%02d:%02d ", t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute, t.wSecond);
  const std::string line = at + what + "\r\n";
  DWORD done = 0;
  WriteFile(f, line.data(), static_cast<DWORD>(line.size()), &done, nullptr);
  CloseHandle(f);
}

std::string Num(long long v) { return std::to_string(v); }

std::string Box(const RECT& r) {
  return Num(r.left) + "," + Num(r.top) + " " + Num(r.right - r.left) + "x" + Num(r.bottom - r.top);
}

// Can Windows' graphics (Direct3D 11) be used, by the card / by software?
HRESULT Direct3D(D3D_DRIVER_TYPE type) {
  const HMODULE lib = LoadLibraryExW(L"d3d11.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (!lib) return HRESULT_FROM_WIN32(GetLastError());
  const auto make = reinterpret_cast<PFN_D3D11_CREATE_DEVICE>(GetProcAddress(lib, "D3D11CreateDevice"));
  if (!make) return E_NOTIMPL;
  ID3D11Device* dev = nullptr;
  const HRESULT hr = make(nullptr, type, nullptr, 0, nullptr, 0, D3D11_SDK_VERSION, &dev, nullptr, nullptr);
  if (dev) dev->Release();
  return hr;
}

std::string Hex(HRESULT hr) {
  char b[16] = "";
  snprintf(b, sizeof(b), "0x%08lX", static_cast<unsigned long>(hr));
  return SUCCEEDED(hr) ? "ok" : b;
}

// Minutes since Keepnear's program was put on this PC.
long long InstalledMinutes() {
  wchar_t exe[MAX_PATH] = L"";
  GetModuleFileNameW(nullptr, exe, MAX_PATH);
  WIN32_FILE_ATTRIBUTE_DATA a{};
  if (!GetFileAttributesExW(exe, GetFileExInfoStandard, &a)) return -1;
  FILETIME now;
  GetSystemTimeAsFileTime(&now);
  const auto n = [](const FILETIME& f) { return (static_cast<long long>(f.dwHighDateTime) << 32) | f.dwLowDateTime; };
  return (n(now) - n(a.ftCreationTime)) / 600000000LL;
}

struct Places {
  RECT win{}, client{}, view{}, screen{}, work{};
  bool zoomed = false, view_seen = false, outside = false, view_wrong = false;
};

Places Where() {
  Places p;
  const HWND w = g_app;
  if (!w) return p;
  GetWindowRect(w, &p.win);
  GetClientRect(w, &p.client);
  p.zoomed = IsZoomed(w) != FALSE;
  if (const HWND v = GetWindow(w, GW_CHILD)) {
    GetClientRect(v, &p.view);
    p.view_seen = IsWindowVisible(v) != FALSE;
  }
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (GetMonitorInfoW(MonitorFromWindow(w, MONITOR_DEFAULTTONEAREST), &mi)) {
    p.screen = mi.rcMonitor;
    p.work = mi.rcWork;
  }
  p.outside = !p.zoomed && (p.win.top < p.work.top || p.win.left < p.work.left || p.win.right > p.work.right || p.win.bottom > p.work.bottom);
  p.view_wrong = p.view.right != p.client.right || p.view.bottom != p.client.bottom;
  return p;
}

// What this PC and the window are like, for the log.
std::string Facts() {
  char g[256] = "";
  WideCharToMultiByte(CP_UTF8, 0, g_graphics.c_str(), -1, g, sizeof(g) - 1, nullptr, nullptr);
  std::string out = std::string("graphics: ") + g;
  if (!g_driver.empty()) out += " (" + g_driver + ")";
  if (GetSystemMetrics(SM_REMOTESESSION)) out += "; remote desktop";
  const Places p = Where();
  out += "; window " + Box(p.win) + (p.zoomed ? " maximized" : "") + ", its picture " + Num(p.view.right) + "x" + Num(p.view.bottom) + " of " +
         Num(p.client.right) + "x" + Num(p.client.bottom) + (p.view_seen ? "" : " (hidden)") + ", screen " + Box(p.screen) + ", free part " +
         Box(p.work) + ", " + Num(g_app ? GetDpiForWindow(g_app) : 0) + " dpi";
  out += "; first drawn after " + (g_drawnAt ? Num(static_cast<long long>(g_drawnAt - g_began)) + " ms" : std::string("- (never)"));
  return out;
}

// Why there may be no picture: what speaks for each reason, the likeliest
// first. [redrawn]: a new frame was asked for before.
std::string Reasons(bool redrawn) {
  const Places p = Where();
  std::string out = "possible reasons:";
  int n = 0;
  const auto add = [&](const std::string& t) { out += " (" + Num(++n) + ") " + t + ";"; };
  const HRESULT card = Direct3D(D3D_DRIVER_TYPE_HARDWARE), soft = Direct3D(D3D_DRIVER_TYPE_WARP);
  if (g_basic) add("the graphics driver is not installed (Windows' basic one is used)");
  if (FAILED(card)) add("the graphics card can't be used by programs: Direct3D " + Hex(card) + ", by software " + Hex(soft));
  if (g_app && IsHungAppWindow(g_app)) add("Keepnear itself is stuck: its window answers nothing");
  if (!g_drawnAt) add("nothing was ever drawn: the start did not get that far, or the drawing part did not start");
  if (redrawn && g_frames == 0) add("the drawing part stopped: no new frame came when asked for one");
  if (p.view_wrong || !p.view_seen) add("the picture inside the window has the wrong size or is hidden");
  if (redrawn && g_frames > 0 && !p.view_wrong) add("frames are drawn but Windows does not show them: the window's surface was lost, as when its size changed while it opened, or by the driver");
  if (p.outside) add("the window is partly outside the screen");
  if (GetSystemMetrics(SM_REMOTESESSION)) add("used over remote desktop");
  const long long mins = InstalledMinutes();
  if (mins >= 0 && mins < 30) add("installed only " + Num(mins) + " minutes ago: a first start, checked by the virus scanner");
  if (n == 0) add("none found");
  out += " Direct3D by the card " + Hex(card) + ", by software " + Hex(soft) + "; the PC has been on for " +
         Num(static_cast<long long>(GetTickCount64() / 60000)) + " min";
  return out;
}

// The text under the title.
std::wstring Body();

enum class Seen { kUnknown, kPicture, kWhite, kOneColour };

// What is to be seen of Keepnear's window, when it is in front: taken from
// the screen, made small. Only the part that is on a screen counts (on a
// friend's PC the window's top was above it).
Seen Look() {
  if (g_try_white && !g_again) return Seen::kWhite;
  const HWND w = g_app;
  if (!w || !IsWindowVisible(w) || IsIconic(w) || GetForegroundWindow() != w) return Seen::kUnknown;
  RECT r{};
  if (!GetClientRect(w, &r) || r.right < 200 || r.bottom < 200) return Seen::kUnknown;
  POINT o{0, 0};
  ClientToScreen(w, &o);
  OffsetRect(&r, o.x, o.y);
  const Places p = Where();
  // Full screen (a video, a photo): may well be all white.
  if (r.left <= p.screen.left && r.top <= p.screen.top && r.right >= p.screen.right && r.bottom >= p.screen.bottom) return Seen::kUnknown;
  RECT vis{};
  if (!IntersectRect(&vis, &r, &p.screen) || vis.right - vis.left < 200 || vis.bottom - vis.top < 150) return Seen::kUnknown;
  constexpr int kW = 48, kH = 36;
  const HDC dc = GetDC(nullptr);
  const HDC mem = CreateCompatibleDC(dc);
  BITMAPINFO bi{};
  bi.bmiHeader.biSize = sizeof(bi.bmiHeader);
  bi.bmiHeader.biWidth = kW;
  bi.bmiHeader.biHeight = -kH;
  bi.bmiHeader.biPlanes = 1;
  bi.bmiHeader.biBitCount = 32;
  bi.bmiHeader.biCompression = BI_RGB;
  void* bits = nullptr;
  const HBITMAP bmp = CreateDIBSection(dc, &bi, DIB_RGB_COLORS, &bits, nullptr, 0);
  Seen seen = Seen::kUnknown;
  if (mem && bmp && bits) {
    const HGDIOBJ old = SelectObject(mem, bmp);
    SetStretchBltMode(mem, COLORONCOLOR);
    if (StretchBlt(mem, 0, 0, kW, kH, dc, vis.left, vis.top, vis.right - vis.left, vis.bottom - vis.top, SRCCOPY)) {
      GdiFlush();
      const auto* px = static_cast<const BYTE*>(bits);
      bool white = true, one = true;
      for (int i = 0; i < kW * kH; ++i) {
        const BYTE* c = px + i * 4;
        if (c[0] < 248 || c[1] < 248 || c[2] < 248) white = false;
        if (c[0] != px[0] || c[1] != px[1] || c[2] != px[2]) one = false;
        if (!white && !one) break;
      }
      seen = white ? Seen::kWhite : (one ? Seen::kOneColour : Seen::kPicture);
    }
    SelectObject(mem, old);
  }
  if (bmp) DeleteObject(bmp);
  if (mem) DeleteDC(mem);
  ReleaseDC(nullptr, dc);
  return seen;
}

// Closes Keepnear and opens it once more, as by hand (what helped on a
// friend's PC). The new one waits until this one is gone (WaitForLast).
void OpenAgain() {
  wchar_t exe[MAX_PATH] = L"";
  GetModuleFileNameW(nullptr, exe, MAX_PATH);
  SetEnvironmentVariableW(L"KEEPNEAR_AGAIN", std::to_wstring(GetCurrentProcessId()).c_str());
  std::wstring line = GetCommandLineW();
  STARTUPINFOW si{};
  si.cb = sizeof(si);
  PROCESS_INFORMATION pi{};
  AllowSetForegroundWindow(ASFW_ANY);
  if (!CreateProcessW(exe, line.data(), nullptr, nullptr, FALSE, 0, nullptr, nullptr, &si, &pi)) {
    Note("could not be opened again: error " + Num(GetLastError()));
    SetEnvironmentVariableW(L"KEEPNEAR_AGAIN", nullptr);
    return;
  }
  CloseHandle(pi.hThread);
  CloseHandle(pi.hProcess);
  if (g_app) ShowWindowAsync(g_app, SW_HIDE);
  // It quits in its own way (its helpers with it) when it finds this file,
  // see watchQuitRequest; if it does not, it is ended.
  for (int i = 0; i < 3; ++i) {
    wchar_t tmp[MAX_PATH] = L"";
    GetTempPathW(MAX_PATH, tmp);
    const HANDLE f = CreateFileW((std::wstring(tmp) + L"keepnear-quit.request").c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
                                 FILE_ATTRIBUTE_NORMAL, nullptr);
    if (f != INVALID_HANDLE_VALUE) CloseHandle(f);
    Sleep(5000);
  }
  wchar_t tmp[MAX_PATH] = L"";
  GetTempPathW(MAX_PATH, tmp);
  DeleteFileW((std::wstring(tmp) + L"keepnear-quit.request").c_str());
  TerminateProcess(GetCurrentProcess(), 0);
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
        Note("opened again by the person");
        DestroyWindow(h);
        OpenAgain();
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
  ULONGLONG drawnAt = 0, whiteSince = 0, nextLook = 0, redrawnAt = 0;
  int good = 0, plain = 0;
  bool helped = false;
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
      if (!drawnAt) {
        drawnAt = now;
        nextLook = now + 1000;
      }
      if (opening) {
        DestroyWindow(opening);
        opening = nullptr;
      }
      // Said to be drawn, but is it to be seen? Looked at once a second
      // until it was there for a while.
      if (now >= nextLook) {
        nextLook = now + 1000;
        const Seen seen = Look();
        if (seen == Seen::kWhite) {
          good = 0;
          if (!whiteSince) whiteSince = now;
          if (!redrawnAt && now - whiteSince >= 3000) {
            // First: all of it drawn anew.
            Note("the window is white, " + Num(static_cast<long long>(now - drawnAt)) + " ms after the first drawing: drawn anew; " + Facts());
            g_frames = 0;
            redrawnAt = now;
            PostMessageW(g_app, kRedraw, 0, 0);
          } else if (redrawnAt && now - redrawnAt >= 4000) {
            Note("still white (new frames: " + Num(g_frames) + "); " + Reasons(true));
            if (!g_again) {
              Note("closes and opens again by itself, once");
              OpenAgain();
            }
            why = g_again ? "white again after opening again" : "white, and not opened again";
          }
        } else {
          whiteSince = 0;
          if (seen == Seen::kPicture) {
            if (redrawnAt && !helped) {
              helped = true;
              Note("drawing anew helped: the picture is there; " + Reasons(true));
            }
            if (++good == 1 && g_again) Note("opened again: the picture is there; " + Facts());
            if (good >= 25) break;
          } else if (seen == Seen::kOneColour && ++plain == 20) {
            Note("the window has been one colour all over for 20 s; " + Facts() + "; " + Reasons(false));
          }
        }
      }
      if (now - drawnAt > 600000) break;
    }
    Sleep(100);
  }
  if (opening) DestroyWindow(opening);
  if (!why || g_over) return;
  while (PeekMessageW(&msg, nullptr, 0, 0, PM_REMOVE)) {
  }
  Note(std::string("no picture: ") + why + "; " + Facts() + "; " + Reasons(redrawnAt != 0));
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
  g_began = GetTickCount64();
  g_again = GetEnvironmentVariableW(L"KEEPNEAR_AGAIN", nullptr, 0) > 0;
  g_try_white = GetEnvironmentVariableW(L"KEEPNEAR_TRY_WHITE", nullptr, 0) > 0;
  if (line.find(L" --") != std::wstring::npos && !trying) return;
  std::thread(Run, g_began, trying).detach();
}

void Window(HWND window) { g_app = window; }

void WaitForLast() {
  wchar_t v[16] = L"";
  if (GetEnvironmentVariableW(L"KEEPNEAR_AGAIN", v, 16) == 0) return;
  // (Not for what Keepnear starts later.)
  SetEnvironmentVariableW(L"KEEPNEAR_AGAIN", nullptr);
  const DWORD id = wcstoul(v, nullptr, 10);
  if (const HANDLE last = id ? OpenProcess(SYNCHRONIZE, FALSE, id) : nullptr) {
    WaitForSingleObject(last, 25000);
    CloseHandle(last);
  }
}

void Drawn() {
  g_drawnAt = GetTickCount64();
  g_drawn = true;
}

void Frame() { ++g_frames; }

void End() { g_over = true; }

}  // namespace start_watch
