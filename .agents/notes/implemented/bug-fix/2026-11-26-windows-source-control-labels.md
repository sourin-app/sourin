# Agent Note: Windows 源列表搜索与开关名称

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)12、13、15；接续[源卡片同行等高](2026-11-25-windows-source-card-row-height.md)。

## Problem

v49实际首页切源、缓存刷新失败和原重试恢复通过，但源列表搜索输入和每个开关没有独立无障碍名称。第12步的命名控件工具在参数资格检查阶段拒绝空名称，整轮失败并触发守卫清理。没有执行输入，也没有正常退出；前三个业务子项不能代替整轮通过。

## Decision

搜索输入显式命名为“搜索源名称”。每个源的开关增加独立语义容器，名称为“启用 + 源名”，沿用原开关状态和动作，不额外复制点击回调。

## Verification

真实 SourceManagerPage 回归先通过原语义点击聚焦，再通过原 setText 筛选；原语义开关仅写入对应源一次，并验证状态和一次配置通知。与源选择及通用开关共27项Windows回归通过，记录 source-control-semantics-green-v51-r4。搜索缺名、未先聚焦、开关名称合并和测试资源释放顺序的原失败全部保留。静态分析仅有源页原有6条info。

v51原实际整轮false为外置 home-source-actual-red-v51/result.json；新AOT和实际后继继续。相关59项首页与源状态回归通过，不重做已验收的JS全文及排序。

v50实际后继确认命名搜索原聚焦及SetValue、筛选B、原B开关停用和状态读回；首页只余A、搜索只发一次A请求，B没有继续参与。41步原动作及原Ask/Quit自然exit0，149次Job零成员8.041秒，七张业务表和插件字节不变。842产品文件、67运行成员和ZIP逐SHA匹配30afcce。整体home-source-actual-v52/result.json仍false，因为后续全部关闭时搜索页写死了无关电视台原因；本项无障碍修复的实际子项通过，错误文案另行修复。

## Alternatives considered

放宽工具允许匿名输入不能解决用户读屏无法区分控件的问题。重复增加toggle状态或回调可能暴露两个动作，因此只为现有原控件提供独立名称。

## Consequences

搜索和开关能被读屏及命名操作准确识别；源管理的可见内容、同行高度和原保存路径保持原行为。实际后继完成前不关闭12、13、15或整份18项计划。
