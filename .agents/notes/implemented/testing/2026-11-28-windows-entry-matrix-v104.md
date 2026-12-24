# Agent Note: Windows v104 播放页进入性能矩阵

Status: implemented

## Problem

日期：2026-11-28。关联合并计划07；完整07仍开放。

Relations: 补充[进入页测量范围](2026-11-28-windows-entry-benchmark-window-scope.md)与[长目录按需创建](../bug-fix/2026-11-28-windows-large-episode-catalogue.md)，保留两者的旧失败与范围限制。

同一Windows机器、独立非输入桌面、CPU affinity `0xc000`与BelowNormal优先级下，对照v100diag-v247和v104。每版5次冷进程进入、20次热进入，总计50次native open，覆盖短目录、浅/深色500集长目录、弹幕和3秒详情延迟。各场景均带历史续播。

| 场景 | 旧版转场结束中位数 ms | v104中位数 ms | 旧版最长UI帧 ms | v104最长UI帧 ms |
| --- | ---: | ---: | ---: | ---: |
| 浅色2集 | 285.396 | 272.875 | 21.758 | 28.477 |
| 浅色500集 | 498.727 | 276.810 | 261.734 | 55.453 |
| 深色500集 | 525.388 | 279.962 | 728.759 | 52.952 |
| 浅色2集、弹幕 | 290.650 | 279.720 | 26.249 | 28.666 |
| 浅色500集、弹幕、3秒延迟 | 3390.126 | 281.571 | 212.345 | 52.857 |

新版25次进入的首次反馈构建P95为35.951ms、最大36.484ms；20次热进入的转场结束P95为283.983ms、最大284.963ms。旧版25次进入有15个UI帧超过100ms，新版为0。新旧首次冷进入仍有raster长帧：新版6帧超过100ms、最大266.466ms；不能宣称无卡顿或满足完整帧预算。

十轮均经原退出入口自然exit0，Job零成员持续至少8秒，七张业务表和全部20份测试资料恢复。每轮首/末共20张截图已人工复核：真实合成视频可见、第2集高亮正确、长名称换行在侧栏内、主题符合场景，弹幕场景显示8802文字。视频无音轨，不属于夸克或声音验收。

`routeInteractive`实际记录路由动画完成，首次反馈记录post-frame构建时刻；都不是精确显示呈现时间。首个可见视频帧的精确延迟、实际键盘ready和普通资源条件尚未测量。保留完整07为开放。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `entry-matrix-summary-v258/result.json`和`comparison.md`：十轮、冷/热分组和P95汇总。
- `entry-visual-review-v260/`：原图SHA、首末图复核，含前三种场景的拼图。
- round2沿用`entry-benchmark-v253-old-2`和`entry-benchmark-v254-new-2`；其余为`entry-benchmark-v256-{old,new}-{1,3,4,5}`。
- v253新500集MSAA超时和v254旧短目录lease过期的原失败保留。v256沿用相同守卫，没有放宽读取、退出或资料恢复要求。

本次仅补实际验收记录，无产品代码修改。v104包和之前目录惰性创建修复保持原样。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
