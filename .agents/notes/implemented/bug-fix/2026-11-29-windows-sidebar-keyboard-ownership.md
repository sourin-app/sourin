# Agent Note: Windows 详情栏的键盘归属

Status: implemented

## Problem

历史状态说明：修复与页面回归通过；v109浅色实际Enter通过，滚动后焦点可见性另行修复。

Relations: 接续[最小窗口选集区](2026-11-29-windows-minimum-sidebar-episodes.md)，关联[Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)14/15/18。

v108/v297实际900×600窗口已完整显示500集的长标题按钮。暂停109秒后，滚轮到19～23集，固定标题和操作区不移动；原鼠标选择22集正确更新身份，该fixture只为前三集提供媒体，22集无地址是测试输入限制。键盘Tab确实到达`_EpisodeButton`，但Enter触发了播放器全屏，没有选择剧集。Esc退出全屏通过。整轮`guest-v1/narrow-v297-result.json`保持false，深色最小窗口尚待验。

播放器的early键盘兜底只判断焦点是否在PlayerPage子树内，把同一路由的详情栏兄弟节点误判成旧页面遗留焦点。现在非全屏时，同一路由中已有实际控件焦点则由该控件处理按键。输入框、浮层、播放器自身焦点和无控件焦点的原兜底均保持；全屏保留的offstage详情焦点不阻断Esc。

- `sidebar-keyboard-red-v298`：真实MediaPage中Enter和Space均未到原选集回调，两项业务RED保留。
- `sidebar-keyboard-green-v298`：修复后两项通过。
- `sidebar-keyboard-controls-v298`：25项通过，包括Enter/Space/小键盘Enter只选一次，视频Space、Enter、隐藏详情焦点下Esc、详情State保持、9种窗口布局，以及原播放器键盘兜底与浮层让位。两条旧双击测试因找不到Scaffold失败。
- `sidebar-keyboard-old-doubleclick-v298-r2`：原HEAD同两条测试在相同位置找不到Scaffold，确认既有失败；原件不改。第一次baseline工具因旧PowerShell未加载Get-FileHash而失败，单独保留，未运行测试。
- `sidebar-keyboard-analysis-v298`：修改前后均28条既有诊断，无新增。

v297原X正常exit0，窗口恢复1280×800，system主题和系统动画On。退出后SQLite完整性通过，收藏、平台历史、同步、片头片尾表摘要保持；进度由2行变3行，历史保持2行但内容更新，均与播放/选集相关。fixture自然exit0，guest已暂停。v295的中断已由新代理读取的Event1074 record1343确认是Windows评估许可到期关机，不追认为原程序正常退出。

上述真实窗口有限通过与新键盘源码修复分别记录。候选新包的明暗最小窗口、实际Tab/ShiftTab/Enter及完整15/18继续；不关闭夸克声音、渲染旧帧或性能缺口。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
