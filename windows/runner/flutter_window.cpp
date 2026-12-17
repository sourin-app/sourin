#include "flutter_window.h"

#include <cstdio>
#include <optional>

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"
#include "window_shadow.h"
#include "pan_web_login_composer.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  windows_motion_ = std::make_unique<WindowsMotion>(
      flutter_controller_->engine()->messenger());
  windows_restore_ = std::make_unique<WindowsRestore>(
      flutter_controller_->engine()->messenger(), GetHandle());

  // window_manager 0.5.2 ignores its Dart show(inactive:) argument on Windows.
  // Keep initial presentation in the runner; normal user restore/focus remains
  // with the existing tray and single-instance paths.
  flutter::MethodChannel<flutter::EncodableValue> startup_channel(
      flutter_controller_->engine()->messenger(), "sourin/window_startup",
      &flutter::StandardMethodCodec::GetInstance());
  startup_channel.SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        if (call.method_name() == "showInactive") {
          Show(); // ShowWindow returns prior visibility; false is not failure.
          result->Success();
        } else if (call.method_name() == "windowCornerMode") {
          result->Success(flutter::EncodableValue(std::string(WindowCornerMode())));
        } else {
          result->NotImplemented();
        }
      });

  InitializePanWebLoginComposer(flutter_controller_->engine()->messenger());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  /*
   * ★★★ 2026-10-28（N4-1）：把那台机器上引擎读不到的 IME 提交串接过来
   *
   * 真机读数：窗口层收到 WM_IME_COMPOSITION(GCS_RESULTSTR)，Dart 侧只收到一次
   * `len=0` 的 value 更新（合成串是空的）；删掉我们自己的 ImmAssociateContextEx
   * 之后**仍然一样** ⇒ 引擎这条路径在这台机器上读不出串。
   *
   * 所以由 runner 用 ImmGetCompositionStringW 读出来，走 `sourin/ime` 的 `commit`
   * 交给 Dart 插入当前焦点输入框。**默认关**，`SOURIN_IME_FALLBACK=1` 才开：
   * 先 A/B 验证不会双插，再决定默认值。
   *
   * 为什么用 static 持有 channel：`SetImeCommitSink` 是个 C 函数指针，
   * 生命周期比本对象长，必须让它指向一个**进程期内一直存在**的对象。
   */
  static std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> ime_channel;
  if (!ime_channel) {
    ime_channel = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
        flutter_controller_->engine()->messenger(), "sourin/ime",
        &flutter::StandardMethodCodec::GetInstance());
  }
  SetImeCommitSink([](const std::wstring& text) {
    if (!ime_channel || text.empty()) {
      return;
    }
    // std::wstring(UTF-16) → std::string(UTF-8)：Dart 侧收 String
    std::string utf8;
    utf8.reserve(text.size() * 3);
    for (wchar_t wc : text) {
      const unsigned int cp = static_cast<unsigned int>(wc);
      if (cp < 0x80) {
        utf8.push_back(static_cast<char>(cp));
      } else if (cp < 0x800) {
        utf8.push_back(static_cast<char>(0xC0 | (cp >> 6)));
        utf8.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
      } else {
        utf8.push_back(static_cast<char>(0xE0 | (cp >> 12)));
        utf8.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        utf8.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
      }
    }
    ime_channel->InvokeMethod(
        "commit", std::make_unique<flutter::EncodableValue>(utf8));
  });

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    // ★ 2026-09-30 纯增量日志（不改行为，Lead 批准）：唯一能把"C++ 回调本身
    //   晚"与"锁屏推迟了 raster 完成回调"分开的手段 —— 只有时间戳能区分。
    //   ⚠️ 探针按 "fallback" 关键字判定兜底是否开火（见 .probe/t51_flip.py）：
    //   本行在正常路径上**必然**出现，所以不能让探针继续把"任何 [SHADOW] 行"
    //   当作兜底开火的证据（否则正常启动也报 1 行 ⇒ 判据 3 的二元信号失效）。
    std::printf("[SHADOW] first frame callback\n");
    std::fflush(stdout);
    this->Show();
    // ★ 客户区第一帧真的画出来了 ⇒ 放行阴影（见 window_shadow.h 的长注释）。
    //   放在 Show() 之后：主窗先可见，阴影再出现 —— 与实测的
    //   2821.275ms / 3043.2ms 顺序一致，不再出现"先阴影后客户端"。
    sourin::WindowShadow::Instance().NotifyFirstFrameReady();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  windows_restore_.reset();
  windows_motion_.reset();
  DisposePanWebLoginComposer();
  if (flutter_controller_) {
    if (flutter_controller_->engine()) {
      flutter::MethodChannel<flutter::EncodableValue> startup_channel(
          flutter_controller_->engine()->messenger(), "sourin/window_startup",
          &flutter::StandardMethodCodec::GetInstance());
      startup_channel.SetMethodCallHandler(nullptr);
    }
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (windows_motion_) windows_motion_->HandleMessage(message);
  if (windows_restore_ && windows_restore_->HandleMessage(message)) return 0;
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
