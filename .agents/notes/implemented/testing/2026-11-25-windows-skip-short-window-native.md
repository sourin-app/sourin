# Agent Note: Windows 矮窗口四点输入与保存实际验收

Status: implemented

日期：2026-11-25

## Problem

[矮窗口分组修复](../bug-fix/2026-11-25-windows-skip-short-window-layout.md)的组件通过还不能证明当前 Windows 包中的四点可见、可输入、可预览和保存。v33 实际第四行被裁的视觉 false 保持原件。

## Decision

v26 用同一已授权隔离资料启动 900×600 深色窗口，没有 reseed。仅新 AOT 替换，当前核心、引擎、资源与上一包一致。通过原四点输入入口、原 MSAA SetValue 和原应用按钮设置 10/50/500/550 秒，再使用原片尾结束预览、确认、重开和取消，核对实际图片、播放器日志与 SQLite。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `windows-skip-short-native-v34.json`：44 个原生步骤通过，四点输入、原确认持久保存、重新打开四个值、取消不写通过。实际片尾结束预览定位 550 秒；四张实际截图已查看，四行标签、读数与原预览按钮均在可见视口内。
- 两次关闭弹窗的主播放器均暂停 132→132 秒，漂移 0ms。不是用预览位置替代主位置。
- 同轮 1832 次锁定观察，应用自然退出 0，151 次连续 Job 零成员。driver/wrapper 成功且桌面句柄关闭，无强制清理、无宿主输入、未切桌面。
- v26 构建自然退出 0，无输入漂移；837 个产品源码文件、59 个运行包成员与 ZIP 成员逐字节核对。包为 `D:/WishProject/daidai_scripts/sourin-w24-build-v1/Sourin-Windows-v26-candidate-20261125.zip`，SHA256 `EF0B87B4EE7EB7953F1A2478D964BF239D230676066C6F9AA311679F84F32215`。对应源码提交 `84158b3`；AOT SHA256 `4AABD93120D4150511D86B6997BAC048747B7D94EE84CA2CEAEA2C82990E334E`，核心沿用已核对的 v25。

## Remaining

约束提示仍有省略号，自动跳过开关处于初始滚动视口下方；键盘、长时长、真正片尾自动跳过和其他矩阵尚未通过。实际预览使用无音轨的隔离合成媒体，不算真实夸克媒体/声音验收。完整 17 与完整 18 项继续开放，v26 为候选包，真实数据普通启动尚未交付。

只测试 Windows，不 push/发布、不派代理。已通过 JS 保存/重开/取消和排序未重复。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
