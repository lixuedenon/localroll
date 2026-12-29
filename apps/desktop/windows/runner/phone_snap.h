// apps/desktop/windows/runner/phone_snap.h
#ifndef RUNNER_PHONE_SNAP_H_
#define RUNNER_PHONE_SNAP_H_

#include <windows.h>

#include <functional>
#include <string>
#include <vector>

// "Take it with the phone" outside Keepnear's own window (beta.240): which
// program the photo is for, a small menu and a small note that never take
// the keyboard from it, the icon beside the clock, and Ctrl+V into it.
namespace phone_snap {

// Starts remembering the program worked in last (a click on the icon beside
// the clock makes the taskbar the front window).
void Start();
void Stop();

struct Target {
  HWND hwnd = nullptr;
  std::wstring exe;    // "WINWORD.EXE"
  std::wstring name;   // "Microsoft Word", as its file says
  bool own = false;    // one of Keepnear's own windows
  bool elevated = false;  // runs as administrator, Keepnear does not
};
Target Current();

// A menu at the mouse; the number chosen, or -1. [items]: "" = a line,
// starting with "\x01" = grey. The program at the front stays there.
int Menu(const std::vector<std::wstring>& items);

// A note at the lower right that does not take the keyboard; [button] ""
// for none. The same note is changed when shown again. "" hides it.
void Note(const std::wstring& text, const std::wstring& button, std::function<void()> on_button, int hide_after_ms);

// Ctrl+V into [target], only when it is still at the front:
// "ok", "gone", "moved" (another program is at the front now) or "elevated".
std::string Paste(HWND target);

// The icon beside the clock; clicked: [on_click]. An empty tip takes it away.
void Tray(HICON icon, const std::wstring& tip, std::function<void()> on_click);

}  // namespace phone_snap

#endif  // RUNNER_PHONE_SNAP_H_
