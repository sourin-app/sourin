# Agent Note: Windows 缓存实际暂存写入中断与恢复

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)11；[容量与活动读取验证](2026-11-25-windows-cache-capacity-recovery.md)。

## Problem

以前的网络中断和人工创建坏块，未证明真实磁盘暂存写入中断后的行为。本次只补这一缺口。

## Decision

运行当前 v31 包中原 Windows 核心，逐个核对67成员。核心加载前设置独立资料和唯一凭据 namespace。原 loopback HTTP 源提供43,343,588字节合成媒体。只读监视原核心创建的 `.part`，观察到非空后通过持有的原进程句柄中断专用核心子进程；不改产品二进制、不注入钩子、不人为创建或改写缓存块。

## Verification

原 PID54656 创建的64位十六进制名称 `.part` 在中断后真实保留1,048,576字节，SHA256为 `22267F6897EDC027D960D2A4213FB0CFE135272F7627C4B1E00E448203778259`，逐字节等于媒体起始1 MiB。SQLite integrity=ok，blocks=0，resource complete=0；该暂存块没有登记成可用缓存。中断发生在重命名/准入完成之前；write_all可能已完成，不声称只写入半个块。故意中断的exit1与自然退出分开记录。

首份汇总保持false：测试在只完成sourin_start、尚未调用缓存命令时就断言临时文件已经清理。源码实际在首次cache_for_root调用时初始化并recover。后继保留同一原始资料和遗留文件，不重做中断、不重新播种：调用真实stats后原 `.part` 消失、reserved=0；reopen为miss，断网实际读取不完整。联网补齐42块，各块SHA、连续区间和完整媒体SHA均正确。正常quit后再起一个进程，断网reopen命中且完整HTTP 206的43,343,588字节SHA一致，源请求增量0。两个后继进程和HTTP源均自然exit0。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。`cache-staging-interruption-v31/`保留真实暂存块、监视记录、只读SQLite审计和原false；`cache-staging-recovery-v31/result.json`记录后继通过。不是Flutter页面、声音或夸克实播证据。

## Alternatives considered

人工写入残缺文件不能证明实际暂存过程；仅断开网络也不等于磁盘写入中断。本次观察产品真实创建的暂存文件后中断专用进程，再在同一隔离资料验证恢复。

## Consequences

11的真实暂存中断、未完成拒绝、重开清理、补齐与新进程离线读取通过；缓存长列表继续验收。没有产品代码改动，没有push、发布或子代理。
