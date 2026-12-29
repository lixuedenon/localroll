// apps/desktop/windows/runner/start_watch.h
#ifndef RUNNER_START_WATCH_H_
#define RUNNER_START_WATCH_H_

#include <windows.h>

// Looks after the first moments (beta.234): on a friend's PC Keepnear's
// window was there but white, and nothing said why. A small window of
// Windows' own (on a thread of its own, nothing of Flutter needed) says
// "Opening…" while nothing is drawn yet; when nothing comes at all it says
// what to do.
namespace start_watch {

// At the very start. Nothing shows when it opens in the usual time.
void Begin();

// Keepnear's window is made.
void Window(HWND window);

// Opened again by itself (no picture the first time): waits until the one
// before is gone, only one may run at a time.
void WaitForLast();

// Flutter has drawn something.
void Drawn();

// A frame came after kRedraw.
void Frame();

// To Keepnear's window: draw all of it anew.
constexpr UINT kRedraw = WM_APP + 0x236;

// Keepnear closes.
void End();

}  // namespace start_watch

#endif  // RUNNER_START_WATCH_H_
