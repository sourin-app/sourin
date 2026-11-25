# Agent Note: Windows 连续切线与迟到解析

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)第 09 项；接续[基本切线与历史重开](2026-11-25-windows-lines-media-and-history-reopen.md)。

## Problem

同集切线和历史重开已有实际证据，仍需确认连续 A→B→C 时，B 的迟到解析不会抢回画面、集列表或历史。组件中丢弃旧响应的断言不能替代实际 Windows 播放。

## Decision

沿用当前 v36 包和非输入桌面。新隔离资料只启用本机受控 TVBox 源，使用独立凭据命名空间、关闭缓存、无个人登录态。A 两集，B 三集且重新排列，C 两集按第 2、1 集排列；A/C 使用不同画面的 600 秒无音轨媒体，B 页面延迟八秒后返回 HLS 地址。

专用动作工具通过原按钮执行 B→C，第二次动作前重新观察 B 已选中和 C 可用；保留进程身份、窗口边界、桌面及正常退出检查。没有注入宿主输入或恢复窗口。工具字段 `pairBusyObserved` 在此表示重新观察到 B 选中，网络请求另由服务记录证明。

## Verification

首轮 `w24-rapid-lines-v36-r1` 的 900×600 窗口未露出线路按钮，原后台滚动接口 E_FAIL，未执行切线。该轮整体 false 与截图保留，原 Ask/Quit 自然 exit0，没有强制清理。工具准备阶段 GBK 读取失败和内部节点夹具漏填动作属性的失败也保留；修正工具后才执行后继。

后继 `w24-rapid-lines-v36-r2` 使用 1200×900 窗口，让三条线路直接可见。同资料重开，不重新写入历史。七步实际动作及原 Ask/Quit 通过。

- 两次原按钮动作相隔 0.2157698 秒；B 请求在两次动作之间开始，8.0004795 秒后才返回。
- C 在 B 返回前打开 `/c-one.mp4`，原生首帧在 open 后 139 ms 记录。实际截图为 C 的另一份画面，C 高亮，列表顺序变成第 2、1 集，仍选第 1 集。
- B 迟到后核心读取 HLS 清单事实，但没有请求其媒体段，也没有原生打开 B。后续截图中 C 持续播放，没有旧 B 提示或遮罩。
- A 历史保留 152 秒；C 最后暂停在播放器 03:43。两张暂停截图一致，正常退出后的只读 SQLite backup 包含 WAL，完整性通过；C 第 1 集独立身份保存 223 秒，未产生 B 的进度记录。
- 合成视频的帧内计数每 120 秒循环，所以绝对进度依据播放器 03:43 与数据库 223 秒，不把画面计数 103.542 秒当作完整时长。
- 后继自然 exit0、窗口消失、连续 8.045857 秒共 150 次 Job 零成员观察通过。服务自然退出；840 产品源文件、67 包成员及 ZIP 逐 SHA 核对通过。

汇总：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/windows-rapid-lines-v36.json`。原步骤与截图位于 `resume-current/smoke-runs/w24-rapid-lines-v36-r1` 和 `w24-rapid-lines-v36-r2`，数据库与日志在 `windows-feedback-20261124-v1/rapid-lines-audit-v36`。

## Alternatives considered

仅靠选中样式不能证明实际换流，因此同时核对请求顺序、原生 open、画面、集数和历史。后台滚动失败后保留原件，后继使用较高隔离窗口，没有改写失败或跳过边界检查。

## Consequences

09 的快速连续切线及迟到解析子项通过，解析地址候选切换仍开放。此次无产品源码变化，不重建相同包。完整 18 项与真实资料普通启动仍未完成；本结果不作为声音或性能成绩。
