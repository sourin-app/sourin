# Agent Note: 当前分类刷新与 Windows 播放线路接线

Status: implemented

## Problem

公共 CSP 桥只要存在保存过的分类，就直接返回旧目录，跳过源的当前 `home` 响应。分类 ID、名称或数量变更后，首页仍可能请求旧 ID。

Windows 播放详情栏选择新线路原本只获取列表，没有发送新的播放请求。播放器的线路入口更新 flag 和剧集，却仍把初始线路作为 `sourceCode` 传入解析。

## Decision

`CspProvider.categories_or_probe` 每次从当前 `site.home` 取得目录，成功空目录也替换旧值；请求失败保留失败，不以旧分类冒充本次成功。保存分类仅用于来源诊断。

详情栏选择新线路时等待该线路真实剧集列表，核对请求代次、线路及当前播放器剧集身份，再用共用 `matchingEpisodeOnLine` 匹配当前集并发送带续播位置的播放请求。快速连续换线只有最新请求可以提交；缺集不随意播放第一集。播放器自己的线路入口同步 `sourceCode` 与 flag。

本决定落实 [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 08、09，继续沿用 [线路与剧集身份](2026-11-16-csp-source-lines-and-selected-episodes.md) 的唯一匹配原则。

## Alternatives considered

- 永久使用保存目录能减少请求，但无法跟随当前源变化，违背动态分类要求。
- 仅改变选中状态不能触发实际媒体切换；必须将新列表与新播放请求接到同一路径。
- 直接按新列表下标匹配会在排序或缺集变化时串集；只采用唯一标题或明确季集身份。

## Consequences

当前接口决定公共 CSP 桥的分类目录；本次没有宣称所有适配器的协议目录都已改完。换线失败或缺集会给提示，成功结果携带目标线路和最新续播位置。

源码及回归通过仍不能代替 Windows 新包的实际源、媒体打开和画面推进；父订阅刷新、重启目录、真实切线及历史续播仍待运行验收。

## Verification

新增动态目录 3 项先在原代码失败，修复后通过；覆盖 6→3、ID/名称/顺序变化、删除、成功空目录、首页采用当前 ID、失败及恢复。相邻 CSP 回归最终 59 项全部通过。两项旧用例原先要求跳过当前接口，改为检查当前请求并保留配置和开关断言；此前失败记录保留。

Windows 详情栏点击与相邻回归 11 项通过，覆盖第 2 集匹配、91 秒续播、迟到结果和缺集。新增播放器初始线路回归在原代码发现 expected B / actual A，修复后 1 项通过，仅运行 Windows 用例。

证据位于 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`，最终记录为 `dynamic-directory-adjacent-green-v3`、`detail-source-click-green-v2` 与 `line-source-route-green-v1`；原失败记录保持原件。
