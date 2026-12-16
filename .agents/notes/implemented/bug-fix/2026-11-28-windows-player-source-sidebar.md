# Agent Note: 播放器换源后同步右侧详情

Status: implemented

日期：2026-11-28。范围：Windows 合并计划14；整项仍开放。

相关记录：[解析等待终态和原重试](../testing/2026-11-28-windows-playback-metadata-timeouts.md)。本篇补充同一播放等待链路的详情阶段，以及实测新发现的换源详情不同步；不取代前篇已通过的解析阶段证据。

## Problem

本篇历史笔记的背景与问题见下文各节。

## 实际失败

v96/v233 从播放器底栏“更多 → 换源”进入，新源详情首笔 HTTP 200 后 JS Promise 不完成。最迟48.174秒读到“获取剧集信息超时”，旧画面保留；原重试取得 B 线路乱序目录 `[b3,b2,b1]`，正确解析 b2，真实960×540首帧从63秒续播，暂停及 SQLite 为109秒。但右侧仍显示旧源和 A 线路，整轮 `passed=false`。17个动作完成，客户端正常exit0、Job零8.029秒；七表和20个原文件完整恢复，新增测试插件归档移除。

v231 点中子文本而非可执行父按钮，门禁拒绝且没有详情请求；v232 从详情区换源进入另一条生产路径，不能作为播放器详情等待验收。两轮均保留失败原件并正常退出。v232 收藏身份迁移的首版恢复审计不接受，后逐字段确认仅三列身份迁移才恢复七表；首版和修订审计都保留。

证据根目录：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。原件为 `details-deadline-actual-v231`、`details-deadline-actual-v232`、`details-deadline-actual-v233`；原动作树、截图、native 日志位于上一层 `smoke-runs/w24-details-deadline-v233`。

## 修复

播放器成功采用新源身份后，把已经取得的详情、当前集和权威线路目录传回 MediaPage。只更新右侧身份与快照，保留同一个 Player State，不再触发一次播放。原重试闭包保留同一快照；请求失败或被后一次换源淘汰时不通知详情。

详情加载回填播放器时优先使用匹配快照中的权威目录，避免详情接口只带一集时把已取得的三集目录缩成一集。标题和封面也随新源更新。

## 回归证据

`test/windows_player_source_sidebar_test.dart` 挂载真实 MediaPage、PlayerPage、DetailPage 与 NativePlayer；模拟纹理适配器并观察最终 native open，组件结果不代表真实解码验收。

- `sidebar-red-v234`：实际详情组件仍是旧 provider，业务断言失败。测试收尾因真实磁盘IO在 widget 时钟中等待而停滞，精确终止本轮 tester，保留 `teardown-timeout.json`；后续禁用健康落盘、缓存仍指向隔离目录，正常收尾。
- `sidebar-green-v234-r1`：原缺陷转绿。
- `sidebar-green-v234-r2`：重试用例错误地精确匹配包含作品前缀的提示；原失败保留。
- `sidebar-native-regression-v234-r3`：3个新增场景与6个相邻配置往返回归通过；剩余重试用例使用了错误的 FilledButton 类型，尚未触发操作，原失败保留。
- `sidebar-retry-v234-r4`：改为实际 miuix 按钮，原重试完整通过。合计10个不同场景通过：正常同步、失败后原重试、旧成功/失败拒收，以及6个既有配置往返。保持播放器实例，断言解析/open次数与完整目录。

`sidebar-unit-regression-v234` 另有69个相邻场景通过，合计79个不同场景。1个旧源码断言查找 `return Scaffold(` 失败；该测试和唯一被读取的 `detail_page.dart` 与修复前 `743bfe5e` 逐字节一致（统一换行后SHA核对），当前/原输入都得到 `embeddedIndex=42760, scaffoldIndex=-1`，详见 `unchanged-old-assertion.json`。没有把这条失败算作通过，也没有声称完整旧版本测试通过。

首次静态对照发现新测试4个INFO（冗余import及三个缺少大括号），已修正。`source-sidebar-analysis-v234-r2` 复查：修复前后均28条既有诊断，新增0；`git diff --check` 通过。测试证据索引为 `source-sidebar-tests-v234.json`。v97 实际后继将在本记录追加，未把 v96 标为匹配修复源码的交付包。

## v97 实际后继

产品提交 `01b8a4f5dd7d743ffe1affac5476d9c366ee3f1a`；849个冻结输入、67个运行包成员与ZIP逐项一致。新AOT SHA256：`7365B0262BE4120B17EE859431AFC719080EFA567E6C53D9091540AB619F186A`。ZIP：`D:/WishProject/daidai_scripts/sourin-w24-build-v1/Sourin-Windows-v97-candidate-20261128.zip`，49,324,291字节，SHA256 `696577B4FFA394C247A1DE1D81DB5912E058C4963E66A2AEDE13D4681DB0DF0B`。旧v96保留，v97仅`data/app.so`变化。

v235 原首页正常播放，暂停动作成功，后续Flutter UI截图等待帧5001ms失败，未到换源。守卫强制清理，因此自然退出不通过；确认原进程消失/退出持续8.043秒后恢复七表与20原文件，临时插件归档移除。原截图收据、强制清理及失败结果均保留于 `details-sidebar-actual-v235`。

v236 重走播放器底栏“更多 → 换源”，原源第2集暂停113秒。详情等待终态和原重试后，实际请求序列为 `a2/A → b2/B → b3/B`；新源权威目录为3/2/1集，无额外详情或播放请求。三次native open、三次960×540首帧；换源实际原生续播113秒，b2暂停/SQLite252秒，点右侧第3集后b3暂停/SQLite110秒。两组暂停画面像素分别完全相同，超时旧画面也保持。

新源右侧显示3集、新源名称和完整3个集按钮；只有一条线路时按现有产品行为隐藏线路选择器，B身份由实际请求和native open证明。选集按钮蓝色像素：重试后第2集1081、第1/3集0；点第3集后第3集1056、第1/2集0。错误页、恢复画面、切第3集截图均目视检查。

22步成功，原Ask/Quit正常exit0，Job零8.0526598秒；七表/20原文件恢复，新增插件归档移除，HTTP夹具自然结束。两次运输等待超时后读取原receipt均成功，未重复操作。`details-sidebar-actual-v236/result.json` 为true，范围仅本次右侧同步与原重试；完整14/15/18仍false。

v236在请求80秒后才开始错误状态采样，最迟82.988秒读到终态；`deadlineTimingAccepted=false`，不能用这次读数证明精确45秒。v233的48.174秒边界及受控时钟测试证据仍保留。审计初稿错误地期待单线路选择器且只准65秒采样，未执行；修订依据、原稿SHA和新稿SHA保留于 `audit-revision.json`，没有放宽或冒充时限验收。

## Decision

详见正文记录的具体改动、实现方式与验证范围。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
