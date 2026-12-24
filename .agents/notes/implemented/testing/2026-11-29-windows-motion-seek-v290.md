# Agent Note: Windows 系统动画关闭与弹窗、拖动后继

Status: implemented

## Problem

历史状态说明：本轮限定场景通过；整体18项继续。

Relations: 接续[v288中断恢复](2026-11-29-windows-motion-interruption-v288.md)、[进度条补验](2026-11-28-windows-seek-controls-followup.md)及[弹幕覆盖](2026-11-27-windows-danmaku-coverage-audit.md)，对应合并计划14、16、17、18。

同一v107候选包部署别名v1072、67文件核对通过，命令181启动PID2844。独占55094服务实际提供320×180、3fps、600秒无音轨媒体；日志首帧尺寸及370秒续播一致。此轮弹幕关闭，不把设置操作称为弹幕实播。

系统动画Off时，主视频暂停458秒，原弹幕设置入口完成显示→来源→高级→显示，内容可见、原空地址/Token未改；Esc正常关闭，暂停保持7:38。原更多→片头片尾入口的预览实际加载；Tab显示弹窗关闭按钮焦点，Shift+Tab输入发出后Esc正常取消。返回主画面仍7:38，原片头片尾值保持未设。没有检验时间编辑框的数字键输入，也没有设置跳过区间来验证主动seek优先级。

从原底栏滑块734,744拖至293,744，最终画面与时间更新为2:00/10:00，保持暂停。拖动后原X自然退出，命令184确认exit0，186日志包含TRAY彻底退出、主/预览纹理释放和FFI正常分离。系统Settings→Ease of Access→Display原开关恢复On；命令186只读确认true，随后关闭设置窗口并暂停guest。fixture自然exit0，没有宿主输入或桌面切换。

命令185与177比较：SQLite完整性OK、七表计数相同，仅progress/history行摘要变化；skip_markers和其他五表中的非播放内容保持。ui-prefs逐字节一致；数据库/WAL/SHM、home-cache-guestA77、playback-resume-metadata、shelf-cache、source-request-health共七文件变化，无新增/缺失文件。不声称整目录恢复。

guest-v290-006像素守卫拒绝、未发输入，失败原件保留。几次UI需要后继观察才能见到结果；最大记录raster9,940,551us，不接受性能，也不以低分辨率这轮关闭旧960×540场景的停帧问题。Tab/Esc采用严格整窗像素复验；成功回执与人工查看的画面共同限定结论。

证据根：外置windows-feedback-20261124-v1/windows-full-session-isolation-v1/guest-v1。结果motion-seek-v290-result.json、paused-v290.json；回执179、181–186，截图guest-v290-001至029，分段app-181日志原尾部保留。CURRENT_STATE已补v288失败、v289恢复和v290结果。产品源码未改。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
