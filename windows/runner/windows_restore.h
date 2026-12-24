#ifndef RUNNER_WINDOWS_RESTORE_H_
#define RUNNER_WINDOWS_RESTORE_H_

#include <windows.h>
#include <flutter/method_channel.h>

// A second launch asks the owning process to use its normal tray restore path.
inline UINT SourinRestoreMessage() {
  static const UINT message =
      RegisterWindowMessageW(L"SourinPlayer.RestoreWindow.v1");
  return message;
}

class WindowsRestore {
 public:
  WindowsRestore(flutter::BinaryMessenger* messenger, HWND window);
  ~WindowsRestore();
  bool HandleMessage(UINT message);

 private:
  void NotifyRestore();
  flutter::MethodChannel<flutter::EncodableValue> channel_;
  HWND window_;
  bool ready_ = false;
  bool pending_ = false;
};

#endif  // RUNNER_WINDOWS_RESTORE_H_
