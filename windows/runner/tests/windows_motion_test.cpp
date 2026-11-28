#include <windows.h>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>
#include <cstdio>
#include <cstdlib>
#include <vector>

namespace fixture {
bool enabled = true;
bool failed = false;
int reads = 0;
BOOL SystemParameters(UINT action, UINT count, PVOID value, UINT flags) {
  if (action != SPI_GETCLIENTAREAANIMATION || count != 0 || flags != 0) {
    std::abort();  // Never accept a setter or a different system preference.
  }
  ++reads;
  if (failed) return FALSE;
  *static_cast<BOOL*>(value) = enabled ? TRUE : FALSE;
  return TRUE;
}
}  // namespace fixture

// Use the production bridge and Flutter codec. Replace only the OS read so
// both settings and read errors can be checked without changing the host.
#define SystemParametersInfoW fixture::SystemParameters
#include "../windows_motion.cpp"
#undef SystemParametersInfoW

namespace {
int checks = 0;
void Check(bool value, const char* name) {
  if (!value) {
    std::printf("FAIL: %s (passed=%d)\n", name, checks);
    std::exit(1);
  }
  ++checks;
}

class Messenger : public flutter::BinaryMessenger {
 public:
  flutter::BinaryMessageHandler handler;
  mutable std::vector<bool> changes;
  void Send(const std::string& name, const uint8_t* bytes, size_t size,
            flutter::BinaryReply) const override {
    Check(name == "sourin/windows_motion", "notification channel");
    const auto call = flutter::StandardMethodCodec::GetInstance()
                          .DecodeMethodCall(bytes, size);
    Check(call && call->method_name() == "changed", "notification method");
    Check(std::holds_alternative<bool>(*call->arguments()), "boolean preference");
    changes.push_back(std::get<bool>(*call->arguments()));
  }
  void SetMessageHandler(const std::string& name,
                         flutter::BinaryMessageHandler value) override {
    Check(name == "sourin/windows_motion", "registered channel");
    handler = std::move(value);
  }
  std::optional<bool> Read(bool expect_error = false) {
    const auto& codec = flutter::StandardMethodCodec::GetInstance();
    const auto call = codec.EncodeMethodCall(
        flutter::MethodCall<flutter::EncodableValue>("getReduceMotion", nullptr));
    std::optional<bool> value;
    bool replied = false;
    flutter::MethodResultFunctions<flutter::EncodableValue> result(
        [&](const flutter::EncodableValue* v) {
          Check(!expect_error && v && std::holds_alternative<bool>(*v),
                "successful preference response");
          value = std::get<bool>(*v);
          replied = true;
        },
        [&](const std::string& code, const std::string&,
            const flutter::EncodableValue*) {
          Check(expect_error && code == "system_preferences_unavailable",
                "failed read remains an error");
          replied = true;
        },
        [&] { Check(false, "known method is implemented"); });
    handler(call->data(), call->size(), [&](const uint8_t* data, size_t size) {
      Check(codec.DecodeAndProcessResponseEnvelope(data, size, &result),
            "valid response envelope");
    });
    Check(replied, "request completed");
    return value;
  }
};
}  // namespace

int main() {
  Messenger messenger;
  {
    WindowsMotion motion(&messenger);
    Check(messenger.Read() == false, "enabled animation means no reduction");
    fixture::enabled = false;
    Check(messenger.Read() == true, "disabled animation means reduction");
    fixture::enabled = true;
    motion.HandleMessage(WM_SETTINGCHANGE);
    Check(messenger.changes == std::vector<bool>{false}, "live enable forwarded");
    motion.HandleMessage(WM_SETTINGCHANGE);
    Check(messenger.changes.size() == 1, "unchanged preference not resent");
    fixture::enabled = false;
    motion.HandleMessage(WM_SETTINGCHANGE);
    Check(messenger.changes == std::vector<bool>({false, true}),
          "live disable forwarded");
    const auto reads = fixture::reads;
    motion.HandleMessage(WM_MOUSEMOVE);
    Check(fixture::reads == reads, "unrelated messages do not query system");
    fixture::failed = true;
    Check(!messenger.Read(true).has_value(), "failed query has no invented value");
    motion.HandleMessage(WM_SETTINGCHANGE);
    Check(messenger.changes.size() == 2, "failed notification keeps last value");
    fixture::failed = false;
    fixture::enabled = true;
    motion.HandleMessage(WM_SETTINGCHANGE);
    Check(messenger.changes == std::vector<bool>({false, true, false}),
          "notification recovers after read failure");
  }
  Check(!messenger.handler, "destroy unregisters callback");
  BOOL actual = FALSE;
  Check(SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &actual, 0) != FALSE,
        "real read-only host system query");
  std::printf("PASS: %d checks; actual animations enabled=%d; no system writes\n",
              checks, actual != FALSE);
  return 0;
}
