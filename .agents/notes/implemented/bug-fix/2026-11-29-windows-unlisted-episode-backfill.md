# Agent Note: Windows 目录回填保留正在播放的剧集

Status: implemented

## Problem

历史状态说明：源码修复和34项相关回归通过；匹配候选与实际后继待验。

Relations: 补充[Windows合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)14及[接续证据](../testing/2026-11-29-windows-resumed-evidence.md)。证据根为外置`windows-feedback-20261124-v1`。

v111/v318实际从旧历史请求a36，当前夹具目录只返回a1/a2。日志确认`updateEpisodes`把当前集改为a1，实际网络仍请求`a36.mp4`，顶栏与侧栏也显示第1集。原函数只为具体网盘文件保留缺集身份；普通剧集按旧下标落到其他行，形成媒体、标题与进度记录错配。

目录回填现在保留已有普通剧集身份与标题；目录中暂时没有它时不选中其他行，后续目录重新包含它时按ID和线路恢复对应行，不重新打开媒体。未打开的缓存请求仍按真实目录校验身份并取消失效请求；网盘分享展开到具体文件的原接管路径保持。

- `ordinary-episode-backfill-red-v321`：无列表进入和已有列表缩短两项均业务失败，期望a36、实际a1，原件保留。
- `ordinary-episode-backfill-green-v321`：6项身份/进度/标题/后续目录恢复通过。
- `ordinary-episode-backfill-adjacent-v321`：26通过、2个尚未打开缓存的身份取消场景失败；该失败保留。后继收窄保留身份条件，不绕过缓存保护。
- `ordinary-episode-backfill-all-v321-r2`：全部34项通过，包含上述6项、10项网盘分享接管、10项缓存重开、8项真实Shell缓存入口。
- `ordinary-episode-analysis-v321`：修改前后均28条既有诊断，没有新增。

上述测试使用真实页面与native媒体对象、隔离transport/纹理和跳过媒体打开；不能代替候选EXE实际视频验收。此次没有改引擎或核心。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
