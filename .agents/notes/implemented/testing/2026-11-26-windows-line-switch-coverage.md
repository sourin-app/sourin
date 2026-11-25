# Agent Note: Windows 切线与续播覆盖验收

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)第09项；汇总[季集拒绝误播](../bug-fix/2026-11-25-windows-line-season-and-error-context.md)、[快速切线](2026-11-25-windows-rapid-line-late-response.md)、[地址候选进度](../bug-fix/2026-11-25-windows-candidate-position.md)、[历史入口](../bug-fix/2026-11-26-windows-source-history-entry.md)及[时长边界](2026-11-26-windows-line-duration-boundary.md)。

## Problem

09涉及独立PlaySource、总源中的剧集flag、同集解析地址候选三种入口。各次修复有独立实际结果和后继，旧记录中的remaining已不能代表当前缺口；需要核对全部计划要求及最新源码回归。

## Decision

以原Windows页面动作、实际媒体、集列表/选择、画面时间、保存历史的共同结果判断；旧业务或工具false保持原样，仅由明确后继关闭对应问题。当前源码后继只补受影响回归，不重做未变化的旧场景。

## Verification

外置根为`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。`line-item09-coverage-v44/result.json`逐字段与SHA核对以下覆盖。

| 要求 | 实际证据 |
| --- | --- |
| 缺集不猜第一集、不同季同集号拒绝误播、原选集恢复 | `windows-line-boundary-green-v14.json` |
| 取流失败正确归属、播放器线路面板回切恢复 | `windows-line-failure-and-modal-v15.json`对应通过字段 |
| 原面板标题/选中集正确、失败与播放时均可关闭重开 | `windows-panel-title-close-v16.json`；缺失类型及后继名称由v20覆盖 |
| default总源与flag恢复、缺集明因、详情同步、历史归属 | `windows-missing-episode-v20.json` |
| A→B→C最后选择生效，B迟到不覆盖C媒体/目录/历史 | `windows-rapid-lines-v36.json` |
| 解析地址候选实际换流并保留位置 | `windows-candidate-position-v37.json` |
| 独立PlaySource重取目录、顺序改变、解析失败后回切续播 | `play-source-actual-v41/result.json`对应通过字段 |
| 同资料新进程作品卡与历史卡准确选源/集并续播 | `source-history-actual-v42-v2/result.json` |
| 长→短时长夹取、结尾重播、短→长保留当前进度 | `play-duration-actual-v44-v2/result.json` |

v41整体false中的入口问题由v42关闭，v15关闭失败由v16/v20关闭；这些原文件均未改写。当前63项不同回归场景的来源仍区分：旧混合轮44完成但exit1，包含39项未受等待缺陷影响的场景；分享文件修正后10项、入口6项与缓存8项完整通过。对应当前player/API/测试输入SHA重新核对。当前840份产品源码与v42冻结记录、67份包成员及ZIP一致；较早实际记录不冒充全部在v42重跑。

迟到B解析仍可能完成已有清单读取，但不会打开B媒体、请求B媒体段或提交过期页面/历史；该结果证明最后选择归属，不声称强制终止每一条已发出的HTTP请求。原生seek与恢复的旧代次退出由当前回归覆盖。

## Alternatives considered

只看按钮高亮或操作成功不能证明实际换流；只看一个最新包回归也不能代替真实媒体与历史。覆盖表同时保留各实际行为和最新源码的受影响回归。

## Consequences

合并计划09在当前支持的Windows点播范围通过。夸克真实账号/声音归02，不可seek等恢复边界归04，同机进入页耗时及重复目录读取归07。整体18项和真实资料普通启动继续。
