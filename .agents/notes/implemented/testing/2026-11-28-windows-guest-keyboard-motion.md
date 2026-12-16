# Agent Note: Windows 隔离系统连续弹窗与系统动画验收

Status: implemented

## Problem

日期：2026-11-28

关系：接续[被遮挡路由焦点修复](../bug-fix/2026-11-28-windows-modal-focus-covered-routes.md)，覆盖[Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)15、16、18的部分边界。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

`keyboard-actual-v249/result.json`通过：完整校验的v102、launch94、PID3536，真实设置→外观入口连续两次深色弹窗Esc取消、第三次Shift+Tab/Enter取消、系统浅色Esc取消。Tab日志确认在AppTextButton内，未跑到背后设置页。所有键盘输入前验证产品整窗像素未变；两次像素守卫拒绝保留，拒绝时未输入。system主题和原quit偏好已恢复，经原X自然退出0。

`system-motion-actual-v249/result.json`通过系统接线范围：Windows原设置的动画开关On→Off→On，回执97与99只读查询分别false/true。应用分别显示系统已关闭提示和原右滑提示；所选风格保留，Windows设置已恢复。未作逐帧时长测量，也未覆盖实际弹幕播放期间系统关闭动画，不能据此关闭完整16。

`preview-escape-actual-v249/result.json`为独立业务false：系统动画关闭后原“试试页面切换”打开预览页，Esc到达Dart但焦点已落到最小化按钮，页面未返回。截图017/019、严格像素守卫018和回执98保留。原鼠标返回成功，后续继续修复，不能用弹窗通过覆盖此失败。

回执91和100确认数据库完整性ok、七张业务表计数和摘要一致。变化文件为`shelf-cache.json`、`source-request-health.json`、`ui-prefs.json`，不声称全部资料逐字节相同。原v240业务失败及v241中断false保持。

旧中断原因更正：v7恢复回执`windows-full-session-isolation-v1/guest-v1/receipts/1795858978818391800-0017.json`的Event1074、record844明确记录`wlms.exe`因Windows试用许可到期关闭系统。此前“关机/更新”的描述未证实更新，应以此次事件记录为准；不是Sourin崩溃证据。没有调整时钟、许可或安全设置。

本轮实际输入仅在既有QMP隔离guest中，无宿主输入、抢焦点或个人资料操作。完整15、16、18仍开放。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
