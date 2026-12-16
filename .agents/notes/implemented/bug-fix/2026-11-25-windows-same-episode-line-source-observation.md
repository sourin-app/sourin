# Agent Note: Windows 同一集返回线路时详情同步

Status: implemented

日期：2026-11-25

## Problem

[面板与提示名称后继](2026-11-25-windows-panel-acceptance-and-tooltip-name.md)的 v14 新 AOT 实際验证中，B 第3集实际播放 → A 缺集 → 原播放器面板切回 B 第3集。播放器面板显示 B 与正确第3集，但关闭后详情仍显示 A 的两集列表。原剧集 ID 没变，播放器/父页/详情三层的剧集变更去重漏掉了线路恢复。

## Decision

沿用播放进度会话观察，增加可选 sourceCode，报告所选请求线路。缺集时 Episode 仍可能来自旧线路，因此不只从剧集 flag 推断。详情对新会话 generation 同步已声明的线路与对应列表；同一会话位置变化不重新加载列表，较旧 generation 拒收。旧观察没有线路字段时只采用唯一剧集归属，不猜未知或歧义线路。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- v14 实际 `windows-icon-long-title-v17.json` 总 passed=false；21 步工具动作、1790 次锁屏观察、自然退出/Job 排空通过，但播放器 B 第3集与详情 A 列表不一致是真实业务失败。三个实际图已查看，含 B 初始长标题画面 16.833 秒、恢复后 119.375 秒；原 API 请求、媒体、日志、含 WAL 的只读库 backup 保留。
- 单名称“关闭”、错误页/播放页原 Close、长标题/完整无障碍名称及原第3集请求媒体各子项通过。没有据此关闭 09/15。缺集虽明确写 A/没有当前集，上部仍显示“说不清是哪一侧”，该提示准确性继续开放。
- `w24-panel-v17-r1` 第一次读在 ready 前，被 issuer 拒绝且没有发布 GUI 命令。原 thin wrapper finish 因同编号原日志已存在也未发布；随后使用原 issuer 发布编号1 finish，原 Ask/Quit 自然退出与 Job 排空通过。后继 r2 显式等待 ready，不覆盖原件。
- `same-episode-source-red-v18` 确实失败：期望恢复 line-b，实际仍 line-c。
- `same-episode-source-green-v18` 源恢复断言通过，随后定位器把历史标题和集按钮同名文本当成一处而失败；原件保留。改用原 EpisodeButton 的 active 身份断言，不要求两处合法同名文本消失。
- `same-episode-source-green-v18-r2` 4 项 Windows 回归通过，包含同一 episode ID 的新会话恢复、明确缺集线路保留、旧进度拒收、位置通知不重复载入。
- `same-episode-detail-adjacent-v18` 16 项 Windows 详情/错误相邻回归通过，含上述4项，不重复相加。`same-episode-player-adjacent-v18` 另3项 Windows 原播放器回归通过；只过滤 Windows 用例，没有 Android/TV 运行。

## Consequences

新线路会话同步已修源码，须重新构建 AOT 并通过同一实际 Windows 失败路线。18 项整体、缺集错误原因文字、快速切线/解析候选及最终真实数据普通启动仍开放；不 push/发布，不派子代理，不修改个人资料。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
