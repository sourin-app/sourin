# Agent Note: Windows 片头键盘、主动跳转与恢复验收

Status: implemented

## Problem

历史状态说明：implemented; specified actual cases passed, coverage audit continues

Relations: 补充[Windows合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)14、17、18，以及[进度条补验](2026-11-28-windows-seek-controls-followup.md)。

同一 v107 候选包在原隔离 Windows 中以部署别名 v1073 运行，launch192、PID4684。67 个文件核对，包 SHA256 为 `5997CA59D6820DDD14DDD3DD6562821145C6D4F51CAA7DE97D2714B8046E8529`。没有产品源码改动、宿主输入、宿主桌面切换或个人资料访问。系统动画全程 On，主题保持 system。

v292 原失败保留：真实数字键和 Enter 曾保存 0～10 秒片头，但拖动后尚未观察结果就被 Windows 评估许可到期关机。Event1074 record1343 明确为 wlms.exe；恢复后的晚到 logs188 不证明旧进程正常退出。恢复审计发现 skip_markers 增加一条，其余表计数与文件集合保持、SQLite 完整性通过；首版误要求所有计数相同的审计失败也保留。沿用原系统和测试账号恢复，没有改变时钟、许可、密码或安全设置。

v293 通过的实际行为：

- 原卡片进入，日志确认恢复 154 秒；320×180、3fps、600 秒的无音轨视频实际显示，原点击暂停在 3:18。
- 原片头片尾入口读回 00:00～00:10，滚动后确认自动跳过 On；取消后主视频保持 3:18。
- 原进度条从 3:18 拖到显示 00:04。后续截图中时间和画面均更新，保持暂停，未被片头自动跳到 10 秒。
- 原时间输入框经过 Ctrl+A、数字1、数字5、Enter 改为 00:15，预览实际 seek15 秒，主视频保持暂停4秒。原确认保存、原入口重新打开读到 00:00～00:15。
- 原重置与确认清空本作品设置。原 X 正常退出，status195 和 audit196 均确认 exit0，logs197 含彻底退出与 FFI 分离。

原 UI 守卫拒绝的29、32、33、35均未发送键盘输入；只在重新观察、人工查看后重试，原失败文件不改。成功的键盘动作均有整窗逐像素一致守卫。鼠标/拖动动作均确认原 guest 磁盘与目标像素。

退出后只读审计相对 v290：七表计数恢复，skip_markers 从2回到1，完整行摘要与原值相同，说明新增记录已删除且另一作品设置保留。仅 progress/history 摘要变化；七份播放、历史与缓存相关文件变化，无文件增删，ui-prefs 未变。未声称整个 profile 字节恢复。

fixture 通过 stop.request 自然 exit0；产品退出、审计完成后暂停原 guest。最大观测 raster 为7,007,175us，这不是性能通过。小视频可操作不关闭旧960×540停帧问题，也不代表夸克或声音通过。完整17待覆盖审计，完整18仍开放。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

主要结果为 `windows-full-session-isolation-v1/guest-v1/skip-v293-result.json`、`recovery-audit-v293.json`、`interrupted-v292.json`、`paused-v293.json`。审计脚本 `audit_guest_skip_v293.py` 核对原回执、截图 SHA、正常退出及恢复内容，并更新外置 CURRENT_STATE，原中断结果保持 false。

后继 `skip-completion-v294/result.json` 完成完整17范围的覆盖审计：11组结果与64份带SHA引用文件通过核对。包括v31非法纠正/保存/跨进程读回及实际片头、v32草稿重置取消/关闭/单点清除/确认全空、v33新进程空读回、v34深色矮窗、v114/v115五小时明暗范围及自动片尾倒计时、v153保存失败草稿与原重试、v262原生/组件主动seek、v293实际键盘和主动seek。旧false仅引用其明确通过字段，原值不改；v33布局失败由v34和长时长后继覆盖。

五个片头片尾设置/窗口/记忆文件与v84逐SHA相同；播放器的自动跳过、手动seek、已跳标记、片尾倒计时和seek豁免五个完整方法也与v84逐字相同。没有宣称整个播放器未变。完整17现接受；07性能、14旧高分辨率停帧和完整18仍开放。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
