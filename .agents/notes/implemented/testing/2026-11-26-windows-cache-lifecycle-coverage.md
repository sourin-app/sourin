# Agent Note: Windows 播放缓存生命周期覆盖验收

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)11；[缓存原生边界](2026-11-24-windows-cache-native-boundaries.md)、[清理取消](2026-11-25-windows-cache-gui-clear-cancel.md)、[坏块恢复](../bug-fix/2026-11-25-windows-cache-corrupt-reader-release.md)、[容量恢复](2026-11-25-windows-cache-capacity-recovery.md)、[暂存中断](2026-11-25-windows-cache-actual-staging-interruption.md)、[长列表](../bug-fix/2026-11-25-windows-cache-long-list-state.md)。

## Problem

11的各阶段已经分别实际验证，但旧记录仍保留当时的待验项目。需要把后继与原失败对应，并确认当前源码没有使旧证据失效。

## Decision

复核原Windows页面、媒体HTTP、磁盘块和进程结果，不重复已通过的业务链。原false不改写；组件、原生生产测试和GUI结果分别说明范围。

## Verification

外置根为`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。`cache-item11-coverage-v45/result.json`逐字段、源码与包SHA核对通过。

| 要求 | 证据与结果 |
| --- | --- |
| HLS实际落盘、新进程离线读回、开关/单项清理 | `actual-hls-cache-v9-r3/result.json`：74帧、3秒推进，上游0请求/0字节 |
| Range满容量FIFO与读保护 | `actual-range-fifo-v9-r4/result.json`：26媒体逻辑量超过1GiB，实际数据不超容量；42个使用中块保持、72个未使用旧块按入库顺序淘汰 |
| 原页面单项/全部取消、清理、重开与开关 | `windows-cache-gui-runtime-v10.json`：取消逐SHA不变，确认分别删除42/84块，重开0媒体块，完整下载保留 |
| 活动写入关闭、残缺和坏块恢复 | `cache-write-recovery-v11/result.json`：在途响应完整、关闭后不再准入并释放预留；缺失/截短/等长损坏块拒绝命中、补齐及新进程离线SHA通过 |
| 容量不足、原资料与同进程恢复 | `windows-cache-capacity-recovery-v29.json`和`windows-cache-active-reader-recovery-v29.json`：拒绝超大块仍正常传输，容量提高后恢复；清理和缩容保护42块，读取结束回收，再提高容量成功 |
| 真实暂存中断 | `cache-staging-recovery-v31/result.json`：原进程创建的`.part`未准入，同资料首次缓存初始化清理，断网残缺拒绝，补齐42块后新进程离线完整SHA通过 |
| 展示与长列表 | 原v10截图显示用量/上限、媒体/索引、使用中/预留及条目字节区间；`windows-cache-longlist-guest-v32.json`实际展开23条到fifo-24，滚离返回不收起，966块SHA不变 |
| 临时URL和内容身份 | `cache-corrupt-release-green-v1/raw.log`中27项Windows生产测试通过，包括真实HTTP临时地址变化的ETag校验、HLS身份、完整Range要求、未知变体拒绝歧义，以及不删除下载/历史 |

本次重新查看并核对v10两张容量/区间截图及v32返回末项截图。当前核心缓存四份相关文件与v11冻结SHA一致，数据管理页与v32一致；当前播放器缓存8项回归输入SHA匹配。当前840产品源码、67包成员与v42 ZIP一致。未把较早实际场景声称为本轮v42重跑。

实际暂存文件含完整1MiB写入但未重命名/准入，不声称write_all只写半块。主动缩容到使用中数据以下时，临时显示超限并暂停准入，读取释放后恢复容量界限。临时URL覆盖是Windows原生生产HTTP测试，不冒称Flutter页面验证。合成媒体无音轨；独立guest长列表通过不代表无障碍坐标偏差已修复。

## Alternatives considered

单看缓存数量或命中提示不足以证明数据完整；只用测试通过数也无法代替页面清理取消。本次按每项要求对应媒体字节、页面结果与明确后继。

## Consequences

11在当前支持的Windows播放缓存范围通过。原失败保留、已通过链路未重跑。02夸克与声音、07性能、其他计划项和最终真实资料普通启动继续；本次仅更新验收记录，无产品源码变更。
