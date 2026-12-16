# Agent Note: Windows 长剧集目录按需创建按钮

Status: implemented

## Problem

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

v104候选包已生成：852份源码/67个运行文件核对通过；相对v103包仅`data/app.so`变化，核心与引擎沿用。ZIP为`Sourin-Windows-v104-candidate-20261128.zip`，49,337,073字节，SHA256 `177AC659A2D6ED2D2B534263746A05EE50826008E69497EAFBD16DD9A683B182`。

`entry-benchmark-v254-new-2/result.json`：实际500集五次进入全部完成，31步、5次native open/首帧，正常退出0，七表/20文件恢复。截图显示500集、第2集高亮及长名完整换行。相同窗口范围工具下，转场约269.7–297.7ms（旧413.4–501.5ms）；每次最大UI帧44.0–55.5ms（旧208.0–261.7ms）。首次raster最大161.4ms仍超100ms，不隐去；其余场景和完整性能矩阵继续。该结果仍为affinity0xc000/BelowNormal私有桌面，未测精确可见首帧和键盘可用时刻，不能当作普通条件性能验收。

本笔记不关闭07/15/18，也不将组件构建数或单轮实际成功替代完整验收。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
