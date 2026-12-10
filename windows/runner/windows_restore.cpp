#include "windows_restore.h"

#include <flutter/standard_method_codec.h>
#include "task_window_safety.h"

WindowsRestore::WindowsRestore(flutter::BinaryMessenger* messenger, HWND window)
    : channel_(messenger, "sourin/window_restore",
               &flutter::StandardMethodCodec::GetInstance()),
      window_(window) {
  channel_.SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        if (call.method_name() == "ready") {
          ready_ = true;
          result->Success();
          if (pending_) NotifyRestore();
        } else if (call.method_name() == "show") {
          // Run on the window's own thread. AddTab in Dart must happen after
          // this completes, not while ShowWindowAsync is still queued.
          ::ShowWindow(window_, ::IsIconic(window_) ? SW_RESTORE : SW_SHOW);
          if (::IsWindowVisible(window_)) {
            result->Success();
          } else {
            result->Error("window_not_visible");
          }
        } else {
          result->NotImplemented();
        }
      });
}

WindowsRestore::~WindowsRestore() {
  channel_.SetMethodCallHandler(nullptr);
}

bool WindowsRestore::HandleMessage(UINT message) {
  const UINT restore = SourinRestoreMessage();
  if (!restore || message != restore) return false;
  pending_ = true;
  if (ready_) NotifyRestore();
  return true;
}

void WindowsRestore::NotifyRestore() {
  pending_ = false;
  channel_.InvokeMethod("restore", nullptr);
}
