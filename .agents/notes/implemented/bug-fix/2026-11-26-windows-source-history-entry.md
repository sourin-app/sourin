# Agent Note: Windows 播放源历史入口一致性

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)第09项；承接[失败源切回续播](2026-11-26-windows-source-failure-resume.md)的v41实际新反例。

## Problem

v41同资料新进程从作品入口打开，偏好保存B、最新历史为B第2集94秒，但入口只看默认A详情，选中A第2集。播放器发现历史b2与当前a2不符后从零播放，随后A152秒旧行被写成59秒。原Windows截图、原生日志、前后SQLite及整体false保留。

只修入口还不足：真实Shell→MediaPage→PlayerPage回归显示，初始B目录正确，稍后详情返回的A目录仍按数组下标覆盖当前集，导致B媒体记成A。历史卡显式点A时也必须优先用户选中的记录，不能被作品的B偏好拦住。

## Decision

作品入口先核对记住的播放源是否仍在当前详情的声明树或剧集flag中，再取得该目录选集，并将源code、集ID和目录一起交给播放器。历史卡在当前详情已有精确集时优先该选择。记住的目录请求失败显示提示并停止，避免直接播放另一源。

播放器收到晚到默认目录时，若已有选中源和目录，而新目录既没有当前集也没有当前源，则保留当前会话。续播读取遇到作品最新行属于其他集时，读取该作品/该集唯一的历史行，并沿用异步代次检查，避免错误套用其他集的位置。本地镜像读取保持原规则。

## Verification

外置根目录为`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `play-source-actual-v41/result.json`：真实重开错误与失败切回修复的有限通过分别记录；13业务步、自然exit0、147次Job零成员和包来源已核对。
- `source-history-entry-red-v42/`：作品入口选A、B历史入口没有打开MediaPage；同时存在测试视频通道未配置异常，原始失败保留，不当作干净RED。
- `source-history-entry-green-v42/`：仅修入口后的第二处目录覆盖失败；同时存在测试视频通道未配置的异常，不能算干净回归通过。
- `source-history-entry-green-v42-r2/`：补齐测试外部视频/窗口通道并修正目录覆盖后，两个真实入口回归通过。
- `source-history-boundaries-red-v42/`：六场景中五项通过，显式其他源历史仍被偏好拦住的失败保留。
- `source-history-boundaries-green-v42/`：六项通过，包含作品、历史、嵌套目录、目录失败、显式其他源历史与总源flags。它们控制外部核心响应、跳过媒体open，实际页面导航与原卡片回调保持生产代码；不能代替新包解码和落盘验收。

`source-history-adjacent-v42/`原混合轮44项完成后保留exit1：一份旧分享文件测试直接await原生视频准备，未提供视频ready且没有推进测试时钟，后续用例未完成。仅结束经PID/创建时间/独占路径确认的测试进程，未动产品窗口；其中其他六文件39项完成。后继`source-history-pan-adjacent-v42/`完成9项后最后一次reload遇到同样等待，原件保留。修正测试为先推进真实请求并核对集身份，dispose取消未就绪媒体等待后再await收尾；`source-history-pan-adjacent-v42-r2/`10项全通过。没有放宽业务断言或将取消算作媒体open成功。

缓存入口原八场景在`source-history-cache-adjacent-v42/`全部通过，含旧缓存迟到拒收、同元组保留、精确历史、缺集/歧义/离线不误播。与六个入口场景及39项相邻结果合计63项不同场景通过；两次工具等待失败仍保留。针对性分析与冻结v41基线33条完全一致，新诊断0；笔记总门禁39条既有格式问题不变。新包实际重开继续，完整09与18未关闭。

## Alternatives considered

不按默认目录下标猜另一源的集，也不把最新历史位置无条件给当前集。目录与历史都按源/作品/集身份核对，明确历史点击优先于作品偏好。

## Consequences

声明多个独立PlaySource时，作品重开会多读取一次记住的目录；后续进入页性能仍按07实测。默认详情不能覆盖已选源的当前集，新Windows包实际后继仍须核对首帧、目录、时间、自然退出及历史。
