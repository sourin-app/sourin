# Agent Note: v103真实Windows动画预览与旧帧问题

Status: implemented

## Problem

日期：2026-11-28。关联合并计划15/16/18，以及[页面焦点修复](../bug-fix/2026-11-28-windows-page-focus-ownership.md)。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。`audit_guest_v250.py`已核对回执并生成两个独立结果，失败未覆盖。

- `preview-escape-actual-v250/result.json`：仅系统动画On范围通过。v103原启动PID2304；截图044显示预览页返回按钮焦点，045整窗像素守卫后发送Esc，046实际回到设置。receipt105确认Esc进入Dart。
- `system-motion-actual-v250/result.json`：整体false。Windows动画Off由receipt106确认；截图062/066/072保持原设置页。receipt108/109显示内部已进入预览页并继续收到Tab，receipt110确认应用前台和FLUTTERVIEW焦点。内部状态变化不能替代可见页面通过。
- 关闭设置、调整尺寸及恢复系统动画On后仍显示旧帧。截图080的窗口边框与旧客户端内容不匹配，不能归为单纯键盘没有到达。根因尚未确认，也没有证据证明此次应用已收到系统偏好通知。
- 系统动画已恢复On（receipt111/112），随后使用任务栏原“Close window”正常退出0；receipt114含FFI回调正常分离。没有强杀、WM_QUIT或宿主输入。
- receipt101与113的七张业务表计数、内容摘要及完整性相同；文件差异仅`shelf-cache.json`和`source-request-health.json`。不宣称所有资料字节相同。

截图位于`windows-full-session-isolation-v1/guest-v1/guest-preview-v250-*.png`，回执位于同目录`receipts`，按id查找。日志回执为截断尾部，不能据未见异常推定完整日志无错误。029观察过期、040目标像素变化拦截均保留，不放松输入守卫。

下一步用新进程及必要的v102对照区分应用路由快照、窗口合成和环境问题；v249旧包系统On→Off→On通过证据保持原范围，不能覆盖本轮失败。完整15/16/18和实际弹幕系统Off仍未通过。

v251后继：同一v103包新进程PID12260在首次进入设置、尚未访问预览时，关闭Windows动画后实际显示“系统已关闭动态效果”（截图018）。receipt117取样早于系统设置落定，仍为true，不能拿它当Off证明。下一次点击预览前Windows自行开始关机，019像素守卫拒绝输入；020为“Getting Windows ready”。本次关机原因等待Event1074核实，不能沿用前次许可原因。`system-motion-actual-v251/result.json`保持false，command118无完成回执，正常退出、资料审计和系统动画恢复均待后继处理。

`motion-return-sequence-v251/result.json`为一个针对该时序的组件检查：真实SourinApp设置→预览→Esc返回后，通过原生通道边界依次通知Off/On/Off/On，每次再次预览返回，提示更新且稳定后SnapshotController关闭。检查通过，未在组件层复现旧帧；这不是产品修复或实际Windows验收，不据此关闭现场失败。未修改产品源码。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
