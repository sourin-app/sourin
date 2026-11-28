#include "windows_motion.h"

#include <flutter/standard_method_codec.h>

namespace {
std::optional<bool> ReadReduceMotion() {
  BOOL enabled = TRUE;
  if (!SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &enabled, 0)) {
    return std::nullopt;
  }
  return enabled == FALSE;
}
}  // namespace

WindowsMotion::WindowsMotion(flutter::BinaryMessenger* messenger)
    : channel_(messenger, "sourin/windows_motion",
               &flutter::StandardMethodCodec::GetInstance()) {
  channel_.SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        if (call.method_name() != "getReduceMotion") {
          result->NotImplemented();
          return;
        }
        const auto reduced = ReadReduceMotion();
        if (!reduced.has_value()) {
          result->Error("system_preferences_unavailable");
          return;
        }
        last_reduced_ = reduced;
        result->Success(flutter::EncodableValue(*reduced));
      });
}

WindowsMotion::~WindowsMotion() {
  channel_.SetMethodCallHandler(nullptr);
}

void WindowsMotion::HandleMessage(UINT message) {
  // Inspect before plugin dispatch: a plugin may consume WM_SETTINGCHANGE.
  if (message != WM_SETTINGCHANGE) return;
  const auto reduced = ReadReduceMotion();
  if (!reduced.has_value() || reduced == last_reduced_) return;
  last_reduced_ = reduced;
  channel_.InvokeMethod(
      "changed", std::make_unique<flutter::EncodableValue>(*reduced));
}
