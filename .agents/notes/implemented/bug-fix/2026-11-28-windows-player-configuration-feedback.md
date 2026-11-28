# Windows 播放请求配置更新提示

Status: implemented; component checks passed; packaged Windows successor pending

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)12、14；接续[内容请求归属](2026-11-28-windows-source-content-roundtrip.md)。

## Problem

播放解析已拒绝 A→B→A 之前的结果，但播放器将结构化 source_changed 当成普通源失败，显示“这个源没有返回可播放地址”“插件侧问题”，建议换源。配置被用户更新不等于插件故障。

## Decision

为已确认的配置更新增加独立提示和归属，明确建议用原“重试”重新取当前地址。仅由结构化类型触发，不从上游文字推测；旧 HTTP 错误不能覆盖配置归属，普通网络错误保持。

## Verification

证据根：D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1。

- `player-config-attribution-red-v216`：真实归因函数将配置作废归到插件，业务断言失败，自然 exit1。
- `player-config-green-v216-r2`：68项通过。新增真实 PlayerPage 的首次加载、重载、换源三个入口，各覆盖旧成功/503；旧结果不进入 native open、不注册缓存、不起播，loading结束，页面明确配置更新，原 FilledButton“重试”后仅打开一次当前地址。真实 libmpv 构造及健康 lease 解码执行；纹理适配和最终 open 边界由测试观察，不称为实际画面或声音验收。
- 同轮覆盖内容归属正反对照、所有错误归属及徽标显示、原错误净化和起播超时归因。配置更新优先于旧错误文字，普通 HTTP503 和无结构化类型的文字不误判。
- `player-config-analysis-v216-r2`：修改前后各90条既有诊断，新测试0，无新增；首轮新测试缺const的info保留。
- 保留测试工具失败：v215/r2的异步回调断言与pump守卫冲突；r3错误正文包含作品上下文而精确文本finder未匹配；r4未推进按钮手势的模拟时间；v216首轮未清各场景健康记录，及新归属遗漏文案主体列表。后继分别修正测试设施，不将这些误记为产品业务RED。

## Consequences

没有修改播放请求、缓存、超时和重试策略。实际 Windows 解析退出/配置更新/重开后继继续，完整12与18项交付保持开放；不替代网盘、性能或最终真实资料启动。
