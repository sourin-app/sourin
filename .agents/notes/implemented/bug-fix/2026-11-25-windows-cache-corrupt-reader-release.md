# Agent Note: 坏缓存块在最后一个读取者结束后失效

Status: implemented

日期：2026-11-25。范围：合并计划 11，Windows 持久播放缓存的坏块恢复。整个 18 项计划及完整 11 尚未验收完成。

## Problem

v10 实际 Windows 核心在同长度磁盘损坏注入后正确拒绝 identity reopen；普通 Range 请求仍选择磁盘范围，返回 206 / x-playback-cache: hit，但实际收到 0 字节，完整媒体 SHA 不成立。校验错误存在，读取保护释放后坏块及索引仍保留，后续重试继续选到同一范围。

完整原失败 (`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/cache-write-recovery-v10/result.json`) 保留，整体 passed=false。其前面三个独立阶段已经通过：在网络 body 门控期间中断准确持有句柄的自建核心进程；活动取流中关闭缓存、后继进程保持关闭并重新开启；人为注入缺块、截短块、严格名字的孤立 .part/.blob。它们不证明自然磁盘 .part 半写，也不证明真实夸克播放。

生产回归原失败 (`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/cache-corrupt-release-red-v2/result.json`) 实际运行两项，0 passed / 2 failed，exit 101：最后一个 BlockLease 释放后坏文件仍存在；实际 RangeLease body 失败并释放后，2 MiB 使用量没有减少到有效的 1 MiB。red-v1 是验证代码错误取得 tuple 而非核心对象，未运行用例；该编译失败也保留，不算产品 RED。

## Decision

核心记住已拒绝但仍受读取保护的块 ID 和文件名。BlockLease / RangeLease 共用释放逻辑：还有原读取者时保留文件与已经取得的不可变有效字节；最后一个读取者结束后，只删除已拒绝的块。正常有效块不在待删除集合中。

下一次普通请求发现缺口，进入原网络取流及 store_block 准入，重新核对长度和摘要。原容量 reservation、epoch、FIFO、严格文件名和普通路径检查继续使用。删除失败保留诊断，不虚称已经修复。没有更改 FFI、SQLite schema、Dart、引擎或资料格式。

## Verification

- 新增两个生产回归覆盖多个 BlockLease、有效相邻块、真实 HTTP RangeLease 错误及下一次网络补回。
- Windows 相邻缓存回归 (`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/cache-corrupt-release-green-v1/result.json`) 实际运行 27 项，27 passed / 0 failed / 0 ignored，exit 0。新增两项包含其中，不重复相加。
- v11 核心 Release 构建成功，保留既有 12 条警告。冻结的 836 个源码/补丁文件与当前仓库匹配；59 个运行包文件逐项核对，只有核心 DLL 改变，SHA 为 `52A3B521562E428756AD9A9D70DD9BAB446B0215A47D02222EA71B7E08308192`。Dart、接口及引擎没有变化，沿用 v10 匹配 AOT；没有声称重新编译 AOT。旧 v10 完整 ZIP 逐成员核验后保留。
- v11 实际 Windows 结果 (`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/windows-cache-write-recovery-v11.json`) 全部阶段通过：2 MiB 真实块准入后中断准确持有原句柄的自建核心进程，残缺身份重开 miss，离线不伪造完整 body；恢复网络后补齐 43,343,588 字节并核对完整 SHA，新进程再离线读取 SHA 相同且 origin 零请求。
- 活动取流期间关闭缓存后，原响应仍完整交付，已存 2 MiB 块的文件和 SHA 不变，不继续准入后续块，reserved=0；正常退出后 SQLite enabled=0，新进程仍关闭，再开启和新取流保存 enabled=1 并补齐完整缓存。缺块、截短块、孤立 .part/.blob 的明确人为注入均被恢复路径正确处理，未知相邻文件和完整下载 TS 原样保留。
- 等长坏块在真实 reopen / HTTP 读取校验时拒绝并删除，网络重试补齐；正常退出后同一资料新进程且无 reseed，API/media 全断开，交付的 libmpv 软件渲染 74 帧，时间由 0.041667 到 3.041667。两张实际 PNG 已查看，最终退出后 42 块连续覆盖完整媒体，逐块及整体 SHA 正确，SQLite integrity_check=ok。
- 八个 worker 中七个正常退出 0；一个退出 1 是明确的进程故障注入，与失败清理区分。服务正常退出 0。v11 没有失败强制清理，也没有创建 GUI 或输出宿主音频。整项 11 的长列表滚动、自然磁盘写入中断阶段及完整页面矩阵仍开放；原 v10 的失败清理和错误统计保留，不追认通过。
- 所有核心 worker 的凭据命名空间在 DLL 加载前设置；资料来自已授权 `w24-backup-uia-v4` 的独立后继。SQLite 仅在加载前或准确持有句柄的进程确认退出后审计。
- 原 v10 验收使用校验过的合成 TS、.mp4 路径别名，没有音轨。不得当作真实电影/夸克、Flutter 页面、自然磁盘写入故障或全部 11 通过。

## Relations

- [合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)
- [此前同摘要重验](2026-11-22-cache-dedup-physical-byte-revalidation.md)：该修复仍有效；本次补齐其之前没有覆盖的读取保护释放路径。
- [缓存清理页面验收](../testing/2026-11-25-windows-cache-gui-clear-cancel.md)：既有通过保留，长列表滚动仍待验。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
