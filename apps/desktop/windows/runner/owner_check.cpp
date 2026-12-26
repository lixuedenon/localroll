// apps/desktop/windows/runner/owner_check.cpp
#include "owner_check.h"

#include <roapi.h>
#include <userconsentverifierinterop.h>
#include <wincred.h>
#include <windows.foundation.h>
#include <windows.security.credentials.ui.h>
#include <wrl/client.h>
#include <wrl/wrappers/corewrappers.h>

#include <vector>

namespace {

using ABI::Windows::Foundation::IAsyncInfo;
using ABI::Windows::Foundation::IAsyncOperation;
using ABI::Windows::Security::Credentials::UI::IUserConsentVerifierStatics;
using ABI::Windows::Security::Credentials::UI::UserConsentVerificationResult;
using ABI::Windows::Security::Credentials::UI::UserConsentVerifierAvailability;
using Microsoft::WRL::ComPtr;
using Microsoft::WRL::Wrappers::HStringReference;

// Waits for [op] and reads its answer.
template <typename T>
bool Wait(IAsyncOperation<T>* op, T* out) {
  ComPtr<IAsyncInfo> info;
  if (FAILED(op->QueryInterface(IID_PPV_ARGS(&info)))) return false;
  for (;;) {
    AsyncStatus status = AsyncStatus::Started;
    if (FAILED(info->get_Status(&status))) return false;
    if (status == AsyncStatus::Completed) return SUCCEEDED(op->GetResults(out));
    if (status != AsyncStatus::Started) return false;
    Sleep(50);
  }
}

// Windows Hello. nullptr: not set up here.
const char* Hello(HWND window, const std::wstring& message) {
  const HStringReference name(RuntimeClass_Windows_Security_Credentials_UI_UserConsentVerifier);
  ComPtr<IUserConsentVerifierStatics> statics;
  if (FAILED(RoGetActivationFactory(name.Get(), IID_PPV_ARGS(&statics)))) return nullptr;
  ComPtr<IAsyncOperation<UserConsentVerifierAvailability>> ask;
  UserConsentVerifierAvailability there{};
  if (FAILED(statics->CheckAvailabilityAsync(&ask)) || !Wait(ask.Get(), &there) ||
      there != UserConsentVerifierAvailability::UserConsentVerifierAvailability_Available) {
    return nullptr;
  }
  ComPtr<IUserConsentVerifierInterop> interop;
  if (FAILED(RoGetActivationFactory(name.Get(), IID_PPV_ARGS(&interop)))) return nullptr;
  const HStringReference text(message.c_str(), static_cast<unsigned int>(message.size()));
  ComPtr<IAsyncOperation<UserConsentVerificationResult>> op;
  UserConsentVerificationResult got{};
  if (FAILED(interop->RequestVerificationForWindowAsync(window, text.Get(), IID_PPV_ARGS(&op))) || !Wait(op.Get(), &got)) {
    return nullptr;
  }
  switch (got) {
    case UserConsentVerificationResult::UserConsentVerificationResult_Verified:
      return "ok";
    case UserConsentVerificationResult::UserConsentVerificationResult_Canceled:
    case UserConsentVerificationResult::UserConsentVerificationResult_RetriesExhausted:
      return "no";
    default:
      return nullptr;
  }
}

// Is [password] this account's? Its error otherwise.
bool SignsIn(const wchar_t* user, const wchar_t* domain, const wchar_t* password, DWORD* error) {
  HANDLE token = nullptr;
  const BOOL ok = LogonUserW(user, domain, password, LOGON32_LOGON_NETWORK, LOGON32_PROVIDER_DEFAULT, &token);
  *error = ok ? ERROR_SUCCESS : GetLastError();
  if (token) CloseHandle(token);
  return ok != FALSE;
}

// The account's password, in Windows' own dialog.
const char* Password(HWND window, const std::wstring& message) {
  wchar_t user[256] = L"", domain[256] = L"";
  DWORD n = 256;
  if (!GetEnvironmentVariableW(L"USERDOMAIN", domain, 256) || !GetUserNameW(user, &n)) return "error";
  DWORD error = 0;
  // No password at all: nothing to ask for.
  if (SignsIn(user, domain, L"", &error) || error == ERROR_ACCOUNT_RESTRICTION) return "none";

  std::wstring full = std::wstring(domain) + L"\\" + user;
  std::wstring empty;
  DWORD in_size = 0;
  CredPackAuthenticationBufferW(0, full.data(), empty.data(), nullptr, &in_size);
  std::vector<BYTE> in(in_size);
  if (in_size == 0 || !CredPackAuthenticationBufferW(0, full.data(), empty.data(), in.data(), &in_size)) return "error";

  CREDUI_INFOW ui{};
  ui.cbSize = sizeof(ui);
  ui.hwndParent = window;
  ui.pszCaptionText = L"Keepnear";
  ui.pszMessageText = message.c_str();
  DWORD before = 0;
  for (int i = 0; i < 3; i++) {
    ULONG package = 0, out_size = 0;
    void* out = nullptr;
    const DWORD r = CredUIPromptForWindowsCredentialsW(&ui, before, &package, in.data(), in_size, &out, &out_size, nullptr,
                                                       CREDUIWIN_GENERIC);
    if (r == ERROR_CANCELLED) return "no";
    if (r != ERROR_SUCCESS || !out) return "error";
    wchar_t typed[CREDUI_MAX_USERNAME_LENGTH + 1] = L"", password[CREDUI_MAX_PASSWORD_LENGTH + 1] = L"";
    DWORD typed_n = CREDUI_MAX_USERNAME_LENGTH + 1, password_n = CREDUI_MAX_PASSWORD_LENGTH + 1;
    const BOOL read = CredUnPackAuthenticationBufferW(0, out, out_size, typed, &typed_n, nullptr, nullptr, password, &password_n);
    SecureZeroMemory(out, out_size);
    CoTaskMemFree(out);
    // Always this account, whatever name was typed.
    const bool ok = read && SignsIn(user, domain, password, &error);
    SecureZeroMemory(password, sizeof(password));
    if (ok) return "ok";
    before = ERROR_LOGON_FAILURE;
  }
  return "no";
}

}  // namespace

const char* CheckOwner(HWND window, const std::wstring& message) {
  const HRESULT init = RoInitialize(RO_INIT_MULTITHREADED);
  const char* r = Hello(window, message);
  if (!r) r = Password(window, message);
  if (SUCCEEDED(init)) RoUninitialize();
  return r;
}
