#include <windows.h>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>
#include <cstdio>
#include <cstdlib>
#include <vector>
#include "../task_window_safety.h"

#undef ShowWindow
namespace fixture {
bool iconic = false;
bool visible = false;
bool reject_show = false;
std::vector<int> shows;
BOOL WINAPI Show(HWND, int command) {
  shows.push_back(command);
  if (!reject_show) visible = true;
  return FALSE;  // A hidden window returning FALSE is still successfully shown.
}
BOOL WINAPI Iconic(HWND) { return iconic; }
BOOL WINAPI Visible(HWND) { return visible; }
}
#define ShowWindow fixture::Show
#define IsIconic fixture::Iconic
#define IsWindowVisible fixture::Visible
#include "../windows_restore.cpp"
#undef ShowWindow
#undef IsIconic
#undef IsWindowVisible

int checks = 0;
void Check(bool value, const char* name) {
  if (!value) { std::printf("FAIL: %s\n", name); std::exit(1); }
  ++checks;
}
class Messenger : public flutter::BinaryMessenger {
 public:
  flutter::BinaryMessageHandler handler;
  mutable int restores = 0;
  void Send(const std::string& name, const uint8_t* data, size_t size,
            flutter::BinaryReply) const override {
    Check(name == "sourin/window_restore", "restore notification channel");
    const auto call = flutter::StandardMethodCodec::GetInstance().DecodeMethodCall(data, size);
    Check(call && call->method_name() == "restore", "restore notification");
    ++restores;
  }
  void SetMessageHandler(const std::string& name,
                         flutter::BinaryMessageHandler value) override {
    Check(name == "sourin/window_restore", "restore registration");
    handler = std::move(value);
  }
  void Call(const char* name, bool expect_error = false, bool unknown = false) {
    const auto& codec = flutter::StandardMethodCodec::GetInstance();
    const auto bytes = codec.EncodeMethodCall(flutter::MethodCall<flutter::EncodableValue>(name, nullptr));
    bool replied = false;
    flutter::MethodResultFunctions<flutter::EncodableValue> result(
        [&](const flutter::EncodableValue*) { Check(!expect_error && !unknown, "success"); replied = true; },
        [&](const std::string& code, const std::string&, const flutter::EncodableValue*) {
          Check(expect_error && code == "window_not_visible", "visibility error"); replied = true;
        },
        [&] { Check(unknown, "unknown method"); replied = true; });
    handler(bytes->data(), bytes->size(), [&](const uint8_t* data, size_t size) {
      if (size == 0) {
        result.NotImplemented();
      } else {
        Check(codec.DecodeAndProcessResponseEnvelope(data, size, &result), "response decoded");
      }
    });
    Check(replied, "request replied");
  }
};

int main() {
  Messenger messenger;
  {
    WindowsRestore bridge(&messenger, reinterpret_cast<HWND>(1));
    Check(!bridge.HandleMessage(WM_MOUSEMOVE), "unrelated input untouched");
    Check(bridge.HandleMessage(SourinRestoreMessage()), "early restore accepted");
    bridge.HandleMessage(SourinRestoreMessage());
    Check(messenger.restores == 0, "early launch waits for Dart listener");
    messenger.Call("ready");
    Check(messenger.restores == 1, "early requests coalesced");
    messenger.Call("ready");
    Check(messenger.restores == 1, "ready does not replay completed request");
    bridge.HandleMessage(SourinRestoreMessage());
    Check(messenger.restores == 2, "later launch forwarded");
    messenger.Call("show");
    Check(fixture::shows.back() == SW_SHOW, "hidden restore preserves maximized state");
    fixture::iconic = true;
    messenger.Call("show");
    Check(fixture::shows.back() == SW_RESTORE, "minimized window restored");
    fixture::reject_show = true;
    fixture::visible = false;
    messenger.Call("show", true);
    messenger.Call("unrelated", false, true);
  }
  Check(!messenger.handler, "destroy unregisters");
  std::printf("PASS: %d checks; host windows and input untouched\n", checks);
}
