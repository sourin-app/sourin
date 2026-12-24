# Agent Note: Windows 缓存容量拒绝与提高容量后的恢复

Status: implemented

Relations: 延伸[Windows合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)11和[坏块释放后的恢复](../bug-fix/2026-11-25-windows-cache-corrupt-reader-release.md)。既有[缓存清理页面结果](2026-11-25-windows-cache-gui-clear-cancel.md)保留。本次使用[已核对v29运行包](../bug-fix/2026-11-25-windows-compiler-runtime-packaging.md)，不修改缓存产品源码。

## Problem

11尚缺容量不够时的实际拒绝与恢复。此前已有FIFO、坏块修复和开关持久化结果，本次仅补容量转换，不重复那些完整链路。

## Decision

在已授权隔离资料的独立后继中运行实际Windows核心，核心加载前设置独立凭据namespace。使用既有、SHA已核对的43,343,588字节合成TS媒体和仅绑定loopback的受控HTTP源。上限为20 MiB索引预留加512 KiB数据容量，正常1 MiB块无法准入。网络body在2.25 MiB处暂时等待，核对当前拒绝；随后释放网络并提高容量。

## Verification

活动拒绝阶段：used=0、reserved=0、prefetch_paused=true、over_limit=false。释放网络后，原响应仍完整返回43,343,588字节且SHA正确；剩余缓存不超512 KiB，完整身份reopen明确miss。提高到88,080,384字节后，原进程确认pause=false并保存新容量。

首轮恢复取流超时，原false、清理exit 1和日志保留。原因定位为工具误把 `gateAfterBytes=0` 当作取消门控，实际HTTP源在第0字节继续等待。后继仅继续原隔离资料的恢复，不重新播种、不重复原拒绝链。新进程读回已提高的容量，完整媒体HTTP 206及SHA通过，42个缓存块连续覆盖0至43,343,588字节；实际reopen为cache_hit=true。核心经原quit自然退出0，源服务也退出0。

第二份回执仍为false，因为工具要求所有旧地址资源都complete。实际SQLite保留一份旧地址的未完成元数据且无块，当前地址资源complete=1且42块均归它。第三份只读审计核对当前有块的资源、连续区间、逐块和完整SHA、原退出回执、SQLite integrity_check=ok；没有重新启动核心或取流。两份原false均未改写。

外置证据根 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`：`windows-cache-capacity-recovery-v29.json`为有限通过汇总；`cache-capacity-recovery-v29/`、`cache-capacity-recovery-v29-r2/`保留原阶段与失败。当前整包67个成员和核心SHA均核对。合成媒体不证明夸克、声音或Flutter页面。

## Consequences

11的实际容量拒绝、不中断完整媒体返回、提高容量持久化及原资料新进程恢复取得有限通过。后续 `cache-active-read-capacity-v29-r2/result.json` 补齐真正缓存HTTP Range读取中的保护：父读取端保持原响应未读完，42块全部受pin保护；clear返回跳过42块、删除0，降低容量仍保留43,343,588字节且明确over_limit/pause。各块SHA不变，原响应完整读完且媒体SHA正确，之后pin归零、FIFO回收到512 KiB以内；提高容量后同一个原PID/出生时间完成新取流、cache_hit、自然quit退出0和SQLite审计ok。源服务退出0。

该段首轮false也保留于 `cache-active-read-capacity-v29/`：工具错误要求总媒体量恰等于一个完整资源，忽略低容量FIFO合法保留的351,972字节旧地址尾块。针对性后继允许已核对的旧有效尾块，但仍要求当前完整资源连续42块、总量不超容量、零pin/reservation和正确媒体SHA，未改产品。活动读取保护和同一进程容量恢复通过；实际磁盘写入中断与长列表滚动继续验收，11和完整18项仍开放。已完成JS全文/排序及原缓存清理链未重复。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
