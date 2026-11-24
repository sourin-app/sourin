# Agent Note: 同摘要缓存去重必须重验当前物理块

Status: implemented

日期：2026-11-22。范围仅生产 DiskCache store_block 的两个已存在去重分支及私有物理核验/局部失效事务；当前修复有真实FS RED→GREEN及原25控，完整新包已有真实/s准入、全物理SHA审计及下一PID双离线/b实机闭环，不把旧裸origin Retry画面当入库证据。

## Problem

[原生产FS RED](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/pinned-corrupt-dedup-original-red-v1.log>) 编译正常并exact运行1例：原有效BlockLease持pin，实际FS等长xor坏块，第二pubread真实SHA miss，drop旧pin之后store原data仍仅比较索引digest并Oktrue，但1709物理SHA断言失败，exit101。索引摘要不证明当前实体字节完整。

[独立实机注入](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/physical-cache-fault-v1/injection.json>) 的Two块1MiB/offset4096 xor1原554e…→坏2c61…，metadata/index未手种。全离线入口真实strict miss75ms/0.34s有限错误；原左Retry恢复origin后真实Two.ts206/40080472B并解码，但 [postRetry](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/physical-cache-fault-v1/post-original-retry.json>) 仍坏blob/complete0。该实机日志没有/s或admission，故不把全部未修复归因backend store；真正store缺陷由独立pubFS RED隔离证明。

## Decision

[生产块缓存](<../../../../rust/sourin_core/src/playback_disk_cache.rs>) 的首existing查询与写后竞争查询均读取真实id/digest/name，并保留原enabled/epoch、different-digest冲突及容量reservation门。private stored_block_matches严格64hex.blob、安全普通root/blocks/file、take(len+1)≤1MiB+1及当前长度/ring SHA；只有当前物理块有效才承认同digest已保存。

valid同digest不重写、不reserve、不改变mtime、入库次序或pins。missing/长度或SHA错误是待重写实体，unsafe和其它IO仍诊断错误。invalid且pinned只使complete0并false/defer，不删除/替换原row/file或已取得immutable bodyBytes。pin0时只局部repair失效资源span、删除坏row/blob，complete0与DELETErow在同SQLite事务；FS清理不虚称与DB跨层原子。随后重进原reserve/part-write-fsync-rename/nativeFULL admission，不造identity、schema或摘要。

全局remove_locked、FIFO/clear/read_block/lease drop均不扩散；所有后继读取仍独立SHA校验，不宣称Mutex阻止外部OS再改文件。

## Alternatives considered

- **信任索引同digest**：原最快去重，无额外IO。未采用：真实1709 FS RED证明当前blob已坏仍返回成功。
- **所有同digest直接重写**：实现简单且容易覆盖坏实体。未采用：破坏valid block的mtime/FIFO admission，可能覆盖正在读取的body范围；正控要求valid与pin原样。
- **顺手统一全局remove/evict/clear事务**：代码复用更一致。未采用：扩大已验管理行为；本次只针对两个去重分支采用private局部事务。

## Consequences

收益：同digest成功对应实际实体字节，已损坏块可在原pin释放后重新准入，原body/epoch/容量/FIFO约束保留。代价：valid去重增加最多1MiB+1物理读取和SHA，在原Mutex内执行；未知IO报错，不因仅有摘要而忽略。pinned坏块会暂时false而不立即修复，需后继真正进入生产store。

## Verification

- [test源](<../../../../rust/sourin_core/src/streamproxy_disk_cache_tests.rs>) 的原22控前缀未改，新增phys-repair、valid-pinned noRewrite/admission、stale-epoch noTouch三控；真实pub API和临时FS，不手种SQLite。
- [实际25 GREEN](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/pinned-corrupt-dedup-fixed-green-v1.log>) / [exit0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/pinned-corrupt-dedup-fixed-green-v1.exit>)：25passed/0failed/0ignored，15.36s，实际运行不是仅编译；旧RED101/1709保留。
- [native release](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/pinned-corrupt-dedup-rust-release-v1.log>) exit0；只受影响Rust构建，未重编无变DartAOT。完整新60成员包MH29CBE5…320E6从原MH2922…A3CCBB派生，仅替换coreDLL(C68D0A…27A75C)，741-source新谱系与原包独立。身份绑定不等产品通过。
- [新包实际修复链](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/physical-cache-fault-v1/repaired-new-pid-full-off-proof.json>) 已成立：online PID41132/birth134398317413557751同profile无reseed，从真实native miss37ms转vodHLS登记及/s streamproxy Two.ts206，Root亲见7.000/168→98.917/2374与原Ask；post-new-native-admission从旧id47转新准入id132，同1MiB blobSHA恢复554e正确且complete1。[全物理审计](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/physical-cache-fault-v1/post-new-native-full-physical-audit.json>) 39实际blob逐SHA/长度，唯一连续[0,40080472)完整覆盖。
- 自然退出后再新PID39064/birth134398326776474457，API/media同时断开，原descriptor选Two，native cache_only108ms/strict-b，Root7.250/174→60.542/1453真实解码与原Ask亲见；driver/app0，150完整真零样本，Windows80530490ticks=8.053049秒/mono8.053050999998959秒，无force/monitor/cleanup错误，API5sent0/media0/0。原裸originRetry的cachePersistentRepairfalse不追认，missing/FIFO/clear/SDK Save/全部17仍独立待验。

## Relations

- [持久缓存FIFO决定](<../feature/2026-11-21-persistent-playback-cache-fifo.md>)：原capacity/lease/admission契约保留。
- [可信续播身份](<2026-11-22-cached-entry-resume-identity.md>)：无metadata/字节身份schema更改。
