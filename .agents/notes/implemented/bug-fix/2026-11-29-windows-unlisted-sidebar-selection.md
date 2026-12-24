# Agent Note: Windows 缺集时侧栏不高亮其他剧集

Status: implemented

Relations: 延伸[目录回填身份修复](2026-11-29-windows-unlisted-episode-backfill.md)，对应[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)14。证据根为外置`windows-feedback-20261124-v1`。

## Problem

`entry-benchmark-v323-unlisted/result.json`保留v112实际业务false：原入口先播放a2并真实写入Range缓存及descriptor，再返回首页，把测试服务目录从a1/a2/a3缩为a1/a3，原作品入口由真实缓存继续a2。三秒后目录回填时，顶栏和播放器回调仍是a2，右侧却高亮a1。恢复目录后第三次正常续播。19步、三次native open和960×540首帧、原Ask/Quit自然exit0、Job零8.046秒、七表及测试文件恢复均通过；这些局部通过不覆盖错误高亮。

## Decision

根因是DetailPage的`_activeEpisodeId`先检查播放器ID是否在目录中，不在则回退历史或第一集。现在明确的播放器ID始终优先，目录缺集时没有行被误选；播放器尚未报告的null状态保留原点击/历史/第一集规则。原下载本集入口也沿用这一身份，缺少资料时给出原提示。

- `unlisted-sidebar-red-v328`：明暗两项均因错误选中第一行失败。
- `unlisted-sidebar-green-v328`：15项通过，包含缺集、旧历史、尚未生效的点击、播放器后继回报、null兜底及原长目录布局/键盘/滚动。
- `unlisted-sidebar-adjacent-v328`：32项通过，覆盖线路同步、迟到结果、目录过滤及全屏保留详情。
- `unlisted-sidebar-analysis-v328`：修改前后均2条既有诊断，没有新增。
- `unlisted-sidebar-media-v328`：真实MediaPage/PlayerPage/DetailPage与native媒体对象的10项来源切换、失败保持及续播阈值检查通过；媒体open和纹理仍为测试边界。

`entry-benchmark-v329-unlisted/result.json`补齐v113实际后继：从原作品入口播放a2，测试目录缩为a1/a3并延迟三秒回填，顶栏保持第2集，右侧两行均未误选，真实画面暂停73秒。恢复目录后再次进入，a2重新出现且正确高亮，实际画面暂停93秒。缺集及恢复截图已复核。本轮descriptor命中后native cache reopen为miss，随后正常网络回退仍播放a2；不声称本轮cache-only成功。此前v112实际cache-only错误高亮的false保留。

三次native open、三次960×540首帧、19步、原Ask/Quit自然exit0、Job零8.045秒，七表及全部20份测试文件恢复通过。候选冻结853项产品输入，相比v112只改`data/app.so`，67个运行文件与ZIP逐SHA一致。ZIP为外置`sourin-w24-build-v1/Sourin-Windows-v113-candidate-20261129.zip`，49,340,933字节，SHA256 `FA1BA4B25CAC79A3FFA227FD1696D918B10519F76E4AC49C5BCFCE151AE392BC`；源码提交`54639da8`。

## Alternatives considered

目录缺少当前播放器ID时回退第一集会误导用户，已由实际反例否定。保留播放器身份并使目录无行选中，等待正确目录恢复。

## Consequences

源码与v113匹配候选后继通过。没有修改媒体核心或引擎。该候选实测关闭本次缺集错误高亮，不能替代14其余键盘/底栏、TCG旧帧或07精确首帧与可交互时间验收。
