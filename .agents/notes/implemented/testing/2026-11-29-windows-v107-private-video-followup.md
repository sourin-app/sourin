# Agent Note: v107 独立桌面视频与弹幕后继

Status: implemented

## Problem

历史状态说明：五次播放、暂停、返回及正常退出通过；guest 旧帧和完整性能验收仍开放。

Relations: 接续 [v107 恢复审计](2026-11-29-windows-guest-recovery-v285.md)与[v104 进入矩阵](2026-11-28-windows-entry-matrix-v104.md)。

暂停 QMP guest 后，串行使用同一个 v107 ZIP 和原 private non-input desktop harness。原输入隔离、窗口、租约、进程身份和退出守卫不变。场景为浅色两集目录、30 秒历史续播、120 条 8802 弹幕；一冷四热，共五次原卡片进入、原播放画面暂停和原返回。31 个业务步骤通过，五次 native open 与 960×540 首帧事件齐全。

首末播放及暂停截图复核可见视频图案、时间与弹幕变化，第 2 集高亮和暂停按钮状态正确，末轮返回首页正常。首次暂停约 51 秒，末次约 136 秒；烧录画面时间每 120 秒循环，末图 16 秒并非重新起播。受测场景未复现 guest 的旧帧，但不能据此关闭 TCG 环境的原失败。

原退出入口自然 exit 0，driver/wrapper 均通过，无强制清理，Job 零成员持续 8.042 秒。SQLite 完整性、七张业务表及全部 20 份测试文件恢复通过，67 个运行包文件与 ZIP 逐 SHA 一致，fixture 服务自然 exit 0。

进入观察窗内 UI 最长帧 20.322ms；冷进入仍有一个 raster 178.017ms 长帧。四次热进入 raster 最大 36.861ms。原测量条件为 affinity 0xc000、BelowNormal 与独立桌面，阶段构建和转场结束不是精确屏幕首帧或键盘 ready；完整 07 仍未通过。视频无音轨，不算声音或夸克验收。

证据根：外置 windows-feedback-20261124-v1 下 entry-benchmark-v287-new-4/result.json、entry-benchmark-fixture-v287/result.json、private-desktop-non-input-v9/w24-entry-benchmark-v287-new-4/result.json，以及 resume-current/smoke-runs/w24-entry-benchmark-v287-new-4 的原截图、步骤和应用日志。产品源码无改动，宿主输入和桌面未改动。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
