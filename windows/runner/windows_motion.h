#ifndef RUNNER_WINDOWS_MOTION_H_
#define RUNNER_WINDOWS_MOTION_H_

#include <windows.h>
#include <flutter/method_channel.h>
#include <optional>

// Read-only bridge for the Windows client-area animation preference.
class WindowsMotion {
 public:
  explicit WindowsMotion(flutter::BinaryMessenger* messenger);
  ~WindowsMotion();
  void HandleMessage(UINT message);

 private:
  flutter::MethodChannel<flutter::EncodableValue> channel_;
  std::optional<bool> last_reduced_;
};

#endif  // RUNNER_WINDOWS_MOTION_H_
