# Agent Note: Windows 本地保存占用提示

Status: implemented

Relations: [Windows合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)06、17；延续[Toast入口覆盖](../testing/2026-11-28-windows-toast-entry-coverage.md)和原片头片尾快照保存语义。

## Problem

v83实际Windows弹窗在SQLite写锁占用时，Toast和行内错误直接显示“写入跳过点失败: database is locked”。原保存失败保留草稿、解除占用后原按钮重试均工作，但用户收到的是内部诊断，违反简短易读的错误提示要求。

## Decision

统一错误显示入口只识别已确认的本地跳过点/进度写入锁占用诊断，显示“数据暂时忙，请稍后重试”，完整原异常进入日志。源自己的错误原文继续保留，未改保存、重试、事务或超时行为。

## Verification

- 原v149：原已缓存入口播放专用合成样本，主播放器暂停58秒；原片头开始输入从10改12，另三点50/500/550不变。独立SQLite连接只执行BEGIN IMMEDIATE和rollback，最多占用20秒，不写数据；原确认触发真实核心写入失败，实际截图出现英文诊断。失败后数据库仍10秒、弹窗草稿12秒；锁释放后原确认保存12秒，弹窗关闭、主进度保持58秒。
- 21步driver/wrapper通过、原Ask/Quit自然exit0、Job零8.006秒；七表、偏好恢复，JS和媒体样本不变，845源码/67包成员/ZIP匹配。业务整体保持false，截图`toast-skip-save-failure-10.png`和`cache-toast-actual-v149/result.json`保留。
- v150两个新增测试均RED，分别复现统一显示入口和真实SkipMarkerDialog把英文诊断原样显示。v151测试筛选参数被当作普通文本，没有运行任何测试，失败保留。
- v152修复后25项Toast/弹窗/边界回归及4项原错误显示回归通过；验证诊断留日志、非数据库源错误不变、草稿保持、确认按钮可见、原按钮重试关闭。
- 静态分析为0 error、1既有warning、2既有info，前后比较无新增。组件测试不启动原生媒体，实际新包后继仍待完成。

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。测试记录`skip-database-toast-red-v150`、`skip-database-toast-green-v151`、`skip-database-toast-green-v152`、`user-error-existing-green-v152`；分析对照`skip-database-toast-analysis-v152/comparison.json`。

## Alternatives considered

把所有核心异常替换为通用文案会丢掉源提供的有效原因；直接在一个弹窗替换字符串会使相同本地错误在其他入口仍显示内部诊断。当前只映射实际观测到的两类本地写入错误。

## Consequences

需要新AOT与同路径原生验收，原v149不追认为通过。完整06、17及18项继续；本轮不涉及Android/TV、发布或个人资料。
