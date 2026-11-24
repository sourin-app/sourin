# Agent Note: Windows 播放缓存清理取消与重开

Status: implemented

## Problem

[Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 11 已取得实际 HLS 离线渲染、Range 入库与 FIFO 压力证据，但还没有通过应用里的单项、全部清理和取消操作。原生 clear 回执不能代替实际 Windows 按钮与弹窗。

## Decision

使用匹配产品提交 84d8aaf 的 v10 包，在用户已授权的非输入 desktop 和隔离资料中，通过“设置 → 数据管理 → 视频播放缓存”操作原按钮。原资料为 `w24-backup-uia-v4` 的后继，凭据服务名称在加载核心前设定。没有读取或修改个人资料、宿主输入、恢复窗口、桌面切换或解锁。

单项样本复制已退出的实际 Range 入库目录，逐文件核对：24 项、1008 块、1040246112 字节。全部清理使用其中两项、84 块、86687176 字节的独立后继；准备时通过核心删减的 22 项只属于夹具准备，不算 GUI 验收。两份隔离下载目录各有完整、核对过的 43343588 字节 TS 文件。媒体为合成内容，不证明夸克实播、真实电影声音或真实账号取流。

核心活动期间只查看文件和页面读数。SQLite 仅在加载前或通过正常退出后以只读连接审计，保留生产 EXCLUSIVE 锁。

## Verification

外置证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。主回执 `windows-cache-gui-runtime-v10.json`，SHA256 为 `D2071767AE7C912E009A66600543D3BBA91AAE29F8FED3610B6BC53AE53774B1`。59 个运行包文件再次核对，包与 manifest 未改变。

- `w24-cache-gui-cancel-single-v10-r2`：原“清理此项”弹窗取消后，1008 块逐一哈希相同；再次打开并确认后，恰好删除选中作品的 42 块、43343588 字节，余下 966 块、996902524 字节哈希不变。页面释放读数与条目变化相符，下载文件完整。
- `w24-cache-gui-all-v10`：原“清理全部播放缓存”弹窗取消后，84 块逐一哈希相同；确认后 84 块全部删除，媒体为 0 B，下载文件完整。页面显示空状态与释放 82.7 MB；约 652.6 KB 索引保留，不称总磁盘为零。
- `w24-cache-gui-all-reopen-v10-r3`：新进程进入原管理页，媒体仍为 0 B；原刷新读数按钮不使旧条目重现，空状态和不可用的全部清理按钮实际查看。原开关关闭、开启均实际查看；正常退出后 SQLite settings 确认为 enabled=1、limit_bytes=1073741824，块表为零，下载文件哈希不变。这里只证明本轮开关操作与退出保存，不证明关闭后的活动网络写入或再次重开的开关矩阵。

三个完整 driver/wrapper 均通过，原 Ask/Quit 自然退出 0，无强制清理，真实 Job 零成员由 Windows 时钟和 monotonic 同时持续观察超过八秒。退出后 SQLite integrity_check 为 ok，无孤立块，表与文件数量相符。十一张对应 Flutter PNG 已查看；该截图路线不证明原生视频画面、性能、DWM 或任务栏。

## Tool correction

`w24-cache-gui-cancel-single-v10` 与 `w24-cache-gui-all-reopen-v10` 的真实失败保留：已经验证的进程在图片路径查询之间退出，v4 所有者让第一个成员一次申请整份 250 毫秒，第二个仍活/正在退出的成员没有剩余额度，因此失败停止。后继 v5 按剩余 Job 槽分配同一份 250 毫秒，总申请上限不增加，PID、出生时间、原句柄、Job 归属及终态双检查保持。不会将仍活进程或已退出但没有终态证明的成员当作 Job 零成员。

`owner-pair-wait-v5/` 的三个真实 Win32 控制通过：旧 v4 对两个有界退出的选定进程复现 RAW_IMAGE_PATH_QUERY_FAILED；v5 两个成员分别申请 62、94 毫秒后得到真实终态证明；活进程的身份 API 参数错误仍失败。控制只改变实际 API 的输入参数，没有伪造返回值、进程列表或终态，选定进程均正常退出 0。`owner-wait-fairness-v5-binding-r2.json` 固定 owner v5、driver v37、wrapper/issuer v12 及配套 guard；guard 只换对应 owner 哈希，不改行为。首次后继漏绑定 guard 在启动门禁停止，原 `w24-cache-gui-all-reopen-v10-r2` 保留，不算成功。

首次退出审计误把零成员回执对象本身当成空列表，未打开 SQLite，原工具保留。后继明确核对 complete、assigned/returned=0、processes/errors 为空及每条排空采样，再只读审计成功。

## Alternatives considered

- 用 FFI clear 替代 GUI 操作无法证明按钮、弹窗或取消路径；只用于明确标记的样本准备，实际验收走原页面。
- SQLite 活动期间用第二连接检查会碰到生产 EXCLUSIVE 锁；活动阶段核对文件与 UI，正常退出后才审计索引。
- 删除整份缓存目录会绕过内容身份和下载保护；按核心返回的媒体块集合检查实际单项/全部删除结果。

## Consequences

11 的单项/全部取消、确认、下载保护与清理后重开已经闭环；整项仍开放。23 项长列表上两次 SetScrollPercent 返回成功，后续树和截图没有移动，不能计长列表滚动通过。活动写入保护、容量拒绝后恢复、半写/损坏块恢复及长列表无障碍滚动继续推进。

本轮新增的是实际验收与外置工具修正，没有更改产品缓存源码，也没有重建 v10 包。Windows 十八项、普通窗口/任务栏和最终真实数据启动仍未全部完成。
