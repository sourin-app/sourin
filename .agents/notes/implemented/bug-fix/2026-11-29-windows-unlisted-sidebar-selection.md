# Windows 缺集时侧栏不高亮其他剧集

Status: 已修复源码；两项业务RED及57项回归已取得结果，匹配候选实测继续。

Relations: 延伸[目录回填身份修复](2026-11-29-windows-unlisted-episode-backfill.md)，对应[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)14。证据根为外置`windows-feedback-20261124-v1`。

`entry-benchmark-v323-unlisted/result.json`保留v112实际业务false：原入口先播放a2并真实写入Range缓存及descriptor，再返回首页，把测试服务目录从a1/a2/a3缩为a1/a3，原作品入口由真实缓存继续a2。三秒后目录回填时，顶栏和播放器回调仍是a2，右侧却高亮a1。恢复目录后第三次正常续播。19步、三次native open和960×540首帧、原Ask/Quit自然exit0、Job零8.046秒、七表及测试文件恢复均通过；这些局部通过不覆盖错误高亮。

根因是DetailPage的`_activeEpisodeId`先检查播放器ID是否在目录中，不在则回退历史或第一集。现在明确的播放器ID始终优先，目录缺集时没有行被误选；播放器尚未报告的null状态保留原点击/历史/第一集规则。原下载本集入口也沿用这一身份，缺少资料时给出原提示。

- `unlisted-sidebar-red-v328`：明暗两项均因错误选中第一行失败。
- `unlisted-sidebar-green-v328`：15项通过，包含缺集、旧历史、尚未生效的点击、播放器后继回报、null兜底及原长目录布局/键盘/滚动。
- `unlisted-sidebar-adjacent-v328`：32项通过，覆盖线路同步、迟到结果、目录过滤及全屏保留详情。
- `unlisted-sidebar-analysis-v328`：修改前后均2条既有诊断，没有新增。
- `unlisted-sidebar-media-v328`：真实MediaPage/PlayerPage/DetailPage与native媒体对象的10项来源切换、失败保持及续播阈值检查通过；媒体open和纹理仍为测试边界。

组件检查不替代候选EXE后继；完整14仍开放。没有修改媒体核心或引擎。
