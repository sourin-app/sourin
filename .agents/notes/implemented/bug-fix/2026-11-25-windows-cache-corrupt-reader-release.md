# Agent Note: 坏缓存块在最后一个读取者结束后失效

Status: implemented

日期：2026-11-25。范围：合并计划 11，Windows 持久播放缓存的坏块恢复。整个 18 项计划及完整 11 尚未验收完成。

## Problem

v10 实际 Windows 核心在同长度磁盘损坏注入后正确拒绝 identity reopen；普通 Range 请求仍选择磁盘范围，返回 206 / x-playback-cache: hit，但实际收到 0 字节，完整媒体 SHA 不成立。校验错误存在，读取保护释放后坏块及索引仍保留，后续重试继续选到同一范围。

[完整原失败](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/cache-write-recovery-v10/result.json>) 保留，整体 passed=false。其前面三个独立阶段已经通过：在网络 body 门控期间中断准确持有句柄的自建核心进程；活动取流中关闭缓存、后继进程保持关闭并重新开启；人为注入缺块、截短块、严格名字的孤立 .part/.blob。它们不证明自然磁盘 .part 半写，也不证明真实夸克播放。

[生产回归原失败](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/cache-corrupt-release-red-v2/result.json>) 实际运行两项，0 passed / 2 failed，exit 101：最后一个 BlockLease 释放后坏文件仍存在；实际 RangeLease body 失败并释放后，2 MiB 使用量没有减少到有效的 1 MiB。red-v1 是验证代码错误取得 tuple 而非核心对象，未运行用例；该编译失败也保留，不算产品 RED。

## Decision

核心记住已拒绝但仍受读取保护的块 ID 和文件名。BlockLease / RangeLease 共用释放逻辑：还有原读取者时保留文件与已经取得的不可变有效字节；最后一个读取者结束后，只删除已拒绝的块。正常有效块不在待删除集合中。

下一次普通请求发现缺口，进入原网络取流及 store_block 准入，重新核对长度和摘要。原容量 reservation、epoch、FIFO、严格文件名和普通路径检查继续使用。删除失败保留诊断，不虚称已经修复。没有更改 FFI、SQLite schema、Dart、引擎或资料格式。

## Verification

- 新增两个生产回归覆盖多个 BlockLease、有效相邻块、真实 HTTP RangeLease 错误及下一次网络补回。
- [Windows 相邻缓存回归](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/cache-corrupt-release-green-v1/result.json>) 实际运行 27 项，27 passed / 0 failed / 0 ignored，exit 0。新增两项包含其中，不重复相加。更新核心包实测正在推进，最终结果将补入此文件与交接索引。
- 所有核心 worker 的凭据命名空间在 DLL 加载前设置；资料来自已授权 `w24-backup-uia-v4` 的独立后继。SQLite 仅在加载前或准确持有句柄的进程确认退出后审计。
- 原 v10 验收使用校验过的合成 TS、.mp4 路径别名，没有音轨。不得当作真实电影/夸克、Flutter 页面、自然磁盘写入故障或全部 11 通过。

## Relations

- [合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)
- [此前同摘要重验](2026-11-22-cache-dedup-physical-byte-revalidation.md)：该修复仍有效；本次补齐其之前没有覆盖的读取保护释放路径。
- [缓存清理页面验收](../testing/2026-11-25-windows-cache-gui-clear-cancel.md)：既有通过保留，长列表滚动仍待验。
