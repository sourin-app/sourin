# Windows 长剧集目录按需创建按钮

日期：2026-11-28。关联 Windows 合并计划 07/15/18。

500 集目录原来在侧栏内一次创建全部 500 个按钮。实际旧包五轮入口出现 208–262ms 的 UI 最大帧；真实 DetailPage 回归也复现有界构建断言失败。性能原件和工具失败见[入口采样记录](../testing/2026-11-28-windows-entry-benchmark-window-scope.md)。

超过 80 集时按文字、字号、边框和实际可用宽度计算原 Wrap 的排版位置，用惰性网格只创建视口附近的按钮。短目录保留原排版；未创建的远处当前集按计算位置滚入，仍只滚选集区。文字测量有缓存，淘汰剧集 key 改为集合查询。播放请求、当前集和看过标记保持原逻辑。

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。

- `detail-large-catalogue-red-v254`：原代码创建 500 个按钮，业务 RED；明暗远距离跟随 2 项通过。
- `detail-large-catalogue-green-v254`：最初 3 项全部通过。
- `detail-large-catalogue-geometry-v254`：实际侧栏创建 11 个按钮；新增 7 项和相邻 82 项通过。明暗 a2→a498→a2、620/320 宽度切换、长短中英文及换行标题、1.5 倍字号均覆盖。排版矩形直接与原短列表 Wrap 对照；60 次 Tab 后原 Enter 只发送一次 a62 播放请求。
- 同轮 2 项旧源码字符串检查失败，`detail-scroll-baseline-v254` 在未修改的 v103 详情源码上同位置重现；不记成新增产品回归，也不抹去失败。它们查找已改名/签名的 `_loadEpisodes` 和 `_play`。
- `detail-large-directional-v254`：原方向导航连续向下/向上各 60 次，跨懒加载边界返回原集，不触发播放。

`detail-large-analysis-v254-r3`：修改前后各 2 条既有诊断，无新增。前两次检查发现测试输出的 print/import 提示，修正后重验，原失败保留。

候选包和实际 Windows 后继仍待完成。本笔记不关闭 07/15/18，也不将组件构建数替代普通环境性能验收。
