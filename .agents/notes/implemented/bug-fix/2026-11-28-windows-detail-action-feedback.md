# Agent Note: Windows 播放页详情区操作反馈

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)06、15；[Toast 入口覆盖](../testing/2026-11-28-windows-toast-entry-coverage.md)。

## Problem

播放页嵌入的 DetailPage 收藏和追更失败时直接拼接异常，SQLite 占用会显示类名和 database is locked。退出动画或被另一页覆盖期间详情区仍 mounted，成功和失败提示会串到下一页。生产调用点是 MediaPage 内的详情区，不存在另一个待验的独立详情入口；v50 正常收藏证据继续沿用。

## Decision

收藏、追更使用统一错误显示入口，未知错误分别给出原按钮可重试的短提示。已确认的本地“写入收藏失败: database is locked”映射为“数据暂时忙，请稍后重试”，完整异常保留日志。详情区仅在所在路由仍为当前页时显示 Toast；后台结果仍按原规则同步或回滚按钮状态，不改变收藏与追更的独立存储语义。

## Verification

- `windows_detail_action_feedback_test.dart` 使用真实嵌入详情区、原按钮、Navigator 和 ToastHost，只替换异步核心传输。修改前14个业务 RED：四个开启/关闭数据库忙、八个离页/覆盖时成功/失败，以及两个未知异常。
- 修复后14项全部通过；失败回滚、另一状态保持、原按钮同参数重试成功，覆盖页返回后能看到实际结果。数据库错误2项、详情线路同步18项和 Toast 接线/真实弹窗15项通过，共49个不同场景；源码接线检查不当作实际页面验收。
- 首轮后继因漏导入而编译失败，r2 为48通过/1旧 mounted 文本扫描失败，均保留。mounted 和路由检查分成两条后，r3 的29项通过。分析首轮新测试缺少花括号，修正后与基线均5条既有诊断，无新增。
- 旧全局文案扫描仍在未改的 backup_panel.dart 报“期待4次、实际3次”；本次详情区异常拼接预算按实际从2降至0，不能把该全局扫描称为通过。
- 后继 v92 已生成并实际加载新 Windows AOT；对应产品提交 `d6e11c603566ca2167db31128c452e0e756f5784`，845产品输入、67运行成员与ZIP逐SHA匹配。

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。记录 `detail-action-feedback-red-v203`、`detail-action-feedback-green-v204`、`detail-action-feedback-green-v204-r2`、`detail-action-feedback-green-v204-r3`、`detail-feedback-analysis-v204-r2/result.json`、`detail-error-gate-v204`。

### 实际 Windows 后继

- v205 深色原收藏/追更按钮均遇真实SQLite写锁，失败前后收藏表相同；解除占用后原按钮各自重试，磁盘依次为收藏1/追更0、收藏1/追更1。收藏第12帧显示中文短提示，第19帧消失，两图仅提示矩形(495,750)-(705,798)不同。追更采样触及目录前100文件枚举上限，只完成前6帧，整轮false保留，不把未捕捉的追更提示当作已查看。15步、正常exit0、Job零8.015秒；样本已到结尾，不作为暂停连续性证据。
- v206 专门补浅色追更：20帧全部完成，第14帧中文提示、第19帧消失；详情按钮区和底部区域逐像素不变。失败不写，原重试只打开追更、收藏仍关闭。7步、正常exit0、Job零8.029秒。启动就绪前传输拒绝及后继日志同名两份工具失败原样保留；原第1步回执通过后从第2步继续，未重复动作。
- v207/v208 分别覆盖深色收藏、浅色追更在途返回：原操作后1.420/0.942秒调用原返回，真实写入失败随后进入日志。第6–19帧均为同一首页像素，没有旧Toast；返回同一作品仍为原关闭状态，原按钮重试成功且另一状态不变。各9步、正常exit0、Job零8.051/8.031秒。实际退出动画内的更窄时间窗口与覆盖路由成功/失败由14项真实Navigator回归证明，不把几秒后失败扩大为该时间窗口的原生实测。
- 四轮均恢复七张表和20个资料文件，插件字节保持，845产品输入/67包成员/ZIP仍一致；夹具正常退出，无宿主输入、焦点或桌面切换。写锁只执行BEGIN IMMEDIATE和rollback，最多20秒，不执行测试写入。两按钮快速返回助手新增36个资格正反控制，其余既有身份、边界、文本预算与来源控制均通过；未修改产品时长或守卫。

实际记录为 `detail-feedback-actual-v205` 至 `detail-feedback-actual-v208` 下的 `result.json`，对应相邻 `smoke-runs/w24-detail-feedback-v205` 至 `v208`。新包 `D:/WishProject/daidai_scripts/sourin-w24-build-v1/Sourin-Windows-v92-candidate-20261128.zip`，49,315,112字节，SHA256 `3472CD6442F9ADACDE5B2178CB5BEC98B8313F072A2B0D8980CC9A686F0A6ABD`。

## Alternatives considered

只检查 mounted 无法阻止退出动画中的串页。停止后台结果同步会使返回详情区后状态不准确；因此仅限制提示显示，并保持原同步/回滚和重试行为。

## Consequences

源码修复与原入口Windows失败/回滚/重试/离页后继完成；正常收藏沿用v50，不重复验收。合并06由[Toast覆盖索引](../testing/2026-11-28-windows-toast-entry-coverage.md)统一收口，完整15和18项仍开放。原失败记录保持，不涉及Android/TV、个人资料、推送或发布。
