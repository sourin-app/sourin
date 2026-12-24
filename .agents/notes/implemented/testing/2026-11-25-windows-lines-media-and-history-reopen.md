# Agent Note: Windows 切线路实际媒体与历史重开

Status: implemented

## Problem

[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 09 的[线路接线修复](../bug-fix/2026-11-24-dynamic-categories-and-line-switch-wiring.md)已有组件回归，仍缺实际 Windows 新媒体打开、画面和进度证据。仅有按钮成功或选中样式不能证明切线。

## Decision

当前 v11 包保持不变；原独立 Windows desktop、进程身份与退出守卫继续使用。新隔离资料 `w24-line-switch-v11` 在加载核心前设独立凭据命名空间，默认外部源关闭，只启用本机受控目录。无个人登录态、声音设备或个人资料改动。

受控目录用实际 CMS/TVBox 入口提供同一作品：A 有第 1、2 集，B 按第 2、1、3 集排列。两条线路使用不同实际 MPEG-TS body，URI 的 `.mp4` 是既有 Range 判据别名，响应为 `video/mp2t`。两份媒体均核对既有来源收据和完整 SHA，有不同画面及帧内时间计数；无音轨。

从原首页作品卡片进入播放页，点击原第 2 集和原 B 线路按钮。正常退出后，同资料、新 PID、不 reseed，再从原作品入口重开。第二服务保持相同 endpoint，未改资料内源地址或历史。

## Verification

`w24-line-switch-v11-r1` 的七步与 `w24-line-switch-v11-r2` 的四步均通过。

- A 第 2 集实际请求 `/a-two.mp4`，原生 open 与首帧日志对应，画面计数为 16.708 秒。
- 点 B 后，集列表变为第 2、1、3 集，仍选第 2 集。实际原生打开新的代理会话，上游为 `/b-two.mp4`，227 ms 后记录首帧。真实截图为另一份媒体，计数 78.958 秒；与原集继续推进的时间相符，没有从零或随新数组下标跳到另一集。
- r1 随后播放到 120 秒，自然自动切到 B 第 1 集。退出前只读 SQL 观察：A 第 1 集 74 秒、A 第 2 集 59 秒、B 第 2 集 119 秒且 finished=1、B 第 1 集 25 秒。没有把最后的 r1 历史伪称为第 2 集；当时没有另存主库镜像，这组数值来源是实际工具的只读 SQL 输出。
- r2 自动选择保存的 B 第 1 集，原生从其缓存身份打开并记录首帧；两张实际视频图计数 41.083 → 92.708 秒，对应从保存的约 25 秒继续播放，没有使用 A 第 1 集的 74 秒记录。集列表和选中线路仍为 B，画面无恢复遮罩。仅闭环本场景，不关闭完整 04。
- 两轮原 Ask/Quit、app/driver exit 0、Job 零成员与 wrapper 完成；2039 次实际宿主锁定观察，无输入、抢焦点、桌面切换、窗口恢复或强制清理。

五张原图已实际查看，原生 open/首帧日志及最终只读 SQLite 快照保留。快照通过 integrity_check，A 与 B 的独立剧集记录仍可区分。初版审计直接复制主库，漏掉 WAL 后报 `no such table: progress`，原目录和失败回执保留；后继使用只读 SQLite backup，写入独立证据目标，并包括提交的 WAL。GUI 本身的通过没有被改写。

截图 transport 原 scope 文字写着不含 video textures，但这五张实际图包含可识别的合成视频及帧内时间计数。本记录据实际图接受本样本画面；不推广到其他源、编解码器、普通桌面截图或声音。r1 HTTP 框架在客户端退出后打印两次 peer reset，服务自然 exit 0；原工具输出保留，没有据此认定产品故障。

汇总 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/windows-line-switch-and-reopen-v11.json`，SHA256 `E26BAED30D50E03027E8CAF791861AC34ADB9EEE97801A7B82BC04A26B95F2BE`。日志和一致性快照位于同目录 `line-switch-v11-audit-v2/`；两个 GUI 和两个媒体服务均正常结束，CURRENT_STATE 活跃 GUI 清空。

## Alternatives considered

- 只验证同一集列表的线路不够，因此 B 增集并改排序，画面使用不同 body。
- 只看网络请求可能把预取当作播放，因此同时核对原生 open、首帧、画面、帧内时间和选中集。
- 人为将播放器状态设为已恢复不能代替原入口读取保存的历史，本轮没有调用状态注入探针。

## Consequences

09 的基本 A→B 同集切线、不同数量/排序、新媒体实播和同资料新进程历史重开子项通过。缺集、不同季、快速连续切换、失败归属，以及播放器自身线路/地址候选入口仍待验。02 夸克、声音和普通真实数据启动均没有被本受控媒体场景代替；完整 18 项继续实施。
