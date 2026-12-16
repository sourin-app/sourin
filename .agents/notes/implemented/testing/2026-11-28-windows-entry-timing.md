# Agent Note: Windows 播放入口计时

Status: implemented

## Problem

日期：2026-11-28

关系：补充[播放前等待页](../bug-fix/2026-11-28-windows-playback-entry-wait.md)的计时取证，不取代原功能及实际验收记录。

07 的等待页已实际通过，但完整性能比较尚未完成。为区分页面绘制、路由转场与数据等待，新增默认关闭的旁路记录。仅 Windows 且 `SOURIN_ENTRY_TIMING=1`、`SOURIN_KEYRING_SERVICE` 属于隔离测试命名空间时启动，不记录作品名、地址或账号。

每次原入口分配独立编号，记录历史、缓存、详情和目录读取完成、等待页首次 build、媒体页首次 build、路由动画完成及关闭。build 和路由完成只是对应阶段，不能替代实际视频显示或键盘可交互验收。

Flutter FrameTiming 记录 rasterFinishWallTime、buildDuration、rasterDuration、totalSpan，单位微秒；每两秒批量写日志，帧回调内不序列化或写盘。最多 60000 帧、100 次进入、20 分钟；日志失败不会影响播放。等待页和媒体页分别带阶段 key，防止同一路由替换后漏记。

验证证据在 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`：

- `entry-timing-v246`：3 项诊断测试与 3 项原入口检查通过。
- `entry-timing-v246-r2`：真实 Shell 的历史/详情/目录等待检查开启诊断后，取消、重开、迟到成功/失败及重复打开去重均保持正确；每次独立记录等待和关闭，共 6 项通过。
- `entry-timing-analysis-v246`：相对 v101 构建源，当前和基线各 4 个既有 info，0 新增；diff check 通过。

仍需同条件旧入口诊断对照、5 次冷进入和 20 次热进入、长目录/弹幕/历史/慢网矩阵。当前私有桌面 harness 限制 CPU affinity 与优先级，QEMU 使用 TCG；两者都不能冒充普通 Windows 使用性能。实际视频首帧仍须结合播放器日志和图像证据，不能把 open 成功或尺寸事件单独当作画面已显示。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
