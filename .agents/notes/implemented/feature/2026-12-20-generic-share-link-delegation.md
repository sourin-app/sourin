# Agent Note: 外部分享解析与选集绑定

Status: implemented

Related: [订阅能力](2026-12-20-external-csp-delegation-and-probe.md)

## Problem

分享页不是媒体。单独替换取流 URL 会丢失用户选择的文件；向全部插件广播完整地址会泄漏私有参数。

## Decision

rust/sourin_core/src/playback/share.rs 按启用排序匹配，优先检查声明主机并限制旧插件探测信息。内容源缓存保留原始剧集；映射以媒体、线路、分享、解析器和子集组合生成稳定标识。播放前重新确认匹配和实例，复用现有媒体代理。

## Alternatives considered

仅保存临时数组下标会在重新排序后播放错误文件；把请求头与原始链接一起传给插件扩大数据暴露范围。

## Consequences

解析器缺失、来源变更或剧集不唯一时拒绝旧选择。回环测试实际读取第二集代理响应并断言转发头、排序、未授权、停用与旧选择失效。
