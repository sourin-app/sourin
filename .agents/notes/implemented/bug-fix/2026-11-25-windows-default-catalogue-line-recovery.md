# Agent Note: Windows 总源中的播放线路恢复

Status: implemented

日期：2026-11-25

## Problem

[同一集会话线路观察](2026-11-25-windows-same-episode-line-source-observation.md) v15 AOT 的实际后继仍未通过。新17步、1860次锁屏观察、原 Ask/Quit/Job 排空通过，B 第3集恢复后详情仍选 A。汇总 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/windows-session-source-red-v18.json` 保持 false；实际 B 初播16.667秒、末图101.208秒，最终只读进度 B 第3集163秒，不能把正确媒体/历史替代详情同步通过。

## Decision

Type1 TVBox `tvbox.rs:detail` 仅返回 provider source `default`，同时返回各集的 A/B flag。详情第二个线路选择器来自这些 flags；它属于总源里的线路，不是 PlaySource 子源。前一修复只接受 `_sourceNodes` 声明的 code，因而忽略了合法 A/B flag。

新会话观察对已声明 PlaySource 保留对应源目录刷新；对完整详情已声明的 Episode flag 更新线路选择器并使用现有总源目录，不把该 flag 当源 code 请求。仍拒收旧 generation、未知 flag，位置通知不重置用户浏览或重复取目录。

## Verification

`default-catalogue-source-red-v19` 将实际结构带进真实 DetailPage：一个 `default` 源加 A/B/C Episode flags。B 第2集→点击缺集 C→同一 Episode ID 新会话恢复 B，原断言实际仍 C，真实 RED。

`default-catalogue-source-green-v19` 5 项 Windows 针对性回归通过，包含该默认目录线路恢复、旧通知拒收、不增加 get_episodes 请求；`default-catalogue-detail-adjacent-v19` 17 项详情/失败回归通过，包含这5项，不重复相加。上轮原播放器3项 Windows 回归未因未触及其实现而重复。已通过 JS 全文/重开/取消和源排序未重测。

本次实际失败、组件结果和源码实现分开记录。新 AOT 与同一实际 Windows 失败路线仍须完成，不能将17项组件回归当作完整 09 通过。

## Consequences

09 的总源线路同步继续推进；缺集上部未知原因提示与其他矩阵、18 项整体、真实数据普通启动保持开放。不 push/发布，不测试 Android/TV，不派子代理，隔离资料/唯一凭据命名空间和宿主输入约束保留。
