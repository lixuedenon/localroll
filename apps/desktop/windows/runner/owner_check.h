// apps/desktop/windows/runner/owner_check.h
#ifndef RUNNER_OWNER_CHECK_H_
#define RUNNER_OWNER_CHECK_H_

#include <windows.h>

#include <string>

// Asks Windows whether the person here is this account's owner (beta.225):
// Windows Hello (PIN, fingerprint, face), or the account's password where
// Hello is not set up. Blocks until answered: not on the window's thread.
// "ok", "no" (cancelled / wrong), "none" (the account has neither) or
// "error".
const char* CheckOwner(HWND window, const std::wstring& message);

#endif  // RUNNER_OWNER_CHECK_H_
