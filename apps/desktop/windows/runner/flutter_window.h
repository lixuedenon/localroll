#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/encodable_value.h>

#include <memory>

#include <windows.h>
#include <shellapi.h>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Keepnear's global keys (RegisterHotKey on this window; WM_HOTKEY is
  // passed to Dart as "pressed" with the key's id).
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> hotkeys_;

  // Run as administrator: Windows blocks Explorer's drag and drop (OLE)
  // into an elevated window, but lets the older WM_DROPFILES through when
  // allowed. The dropped files then go to Dart on desktop_drop's own
  // channel, as if desktop_drop had seen them.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> admin_drop_;
  void AllowDropWhenElevated();

  // "Show in folder": reveal(paths) opens the folder with the files chosen
  // (SHOpenFolderAndSelectItems — explorer /select often only opens the
  // folder when Keepnear runs as administrator).
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> shell_;

  // "Take it with the phone" (phone_snap.h): target / menu / note / paste /
  // tray; to Dart: "noteClicked", "trayClicked".
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> snap_;
  void OpenSnapChannel();

 public:
  void OnFilesDropped(HDROP drop);
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
