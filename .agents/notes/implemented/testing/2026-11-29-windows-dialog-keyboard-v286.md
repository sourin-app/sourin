# Agent Note: Windows 信息弹窗实际键盘后继

Status: implemented

## Problem

历史状态说明：本轮限定范围通过；完整 15、18 继续验收。

Relations: 补充 [隔离 Windows 恢复审计](2026-11-29-windows-guest-recovery-v285.md)与[首页及窗口覆盖核对](2026-11-28-windows-home-window-coverage-audit.md)，对应[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)15、18。

实际使用原 v107 候选 EXE，部署别名 v1071，67 个文件与原 ZIP 一致。命令 166 启动 PID 2448。系统主题显示浅色时和深色时，分别从原源卡片打开请求信息弹窗，完成 Tab 后 Esc 关闭，以及重开后 Shift+Tab、Enter 关闭，共四次打开。截图可见关闭按钮焦点和返回源页；没有启动播放器媒体，不能据此关闭旧画面问题。

键盘均由原隔离 QMP 通道发送，保留整窗像素一致守卫。观察 009、011、030 因画面已变化被拒绝，没有发送按键；重新观察后的动作通过。后继工具仅将动作后截图等待从 6 秒增至 18 秒，没有放宽输入守卫。日志尾部仅保留 16000 字节，Escape、Enter 有 Dart 记录；Tab 结论依据实际输入回执及可见焦点，不声称日志覆盖全部 Tab。

原设置入口恢复跟随系统，原窗口 X 依照已有记忆彻底退出。命令 170 确认自然 exit 0、系统动画仍 On，172 保留原 TRAY 退出和 FFI 正常分离记录。命令 171 与 162 比较：SQLite integrity OK，七张业务表内容完全一致，没有新增或丢失文件。仅 home-cache-guestA77.json、shelf-cache.json、source-request-health.json 变化；ui-prefs 字节一致，不声称整个资料目录字节恢复。

原审计脚本的退出标记、换行比较与日志截断三次失败保留，r4 审计成功。最大观测 raster 为 12918984 微秒，仍有明显 TCG 延迟，不接受普通性能。应用退出后暂停虚拟机，再串行开展 private desktop 播放回归。

证据：外置 windows-feedback-20261124-v1/windows-full-session-isolation-v1/guest-v1 下的 dialog-keyboard-v286-result.json、guest-v286-*.same-view.json、对应截图、dialog-v286-command-{167,168,169,172}-app-tail.log、paused-v286.json 及命令 162、164、166、170–172 回执。宿主输入和桌面均未改动。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
