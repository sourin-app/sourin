# Agent Note: 按声明委派订阅能力与有界协议识别

Status: implemented

Related: [独立脚本上下文](2026-12-20-js-host-crypto-and-runtime-reuse.md)

## Problem

订阅导入早于构造阶段过滤未知类，且未知参数可能被误当作远程规则。只改最终构造会遗漏预览、刷新和恢复。

## Decision

在 rust/sourin_core/src/tvbox.rs 与 tvbox/delegation.rs 中统一按内置实现、已启用声明、明确规则或有界协议请求处理。plugins/csp_adapter.rs 用弱引用检查当前插件，隔离媒体身份；state.rs 启动时先应用启停与排序，commands_provider.rs 在插件变化后重建。协议请求沿用代理配置，CMS 不再在代理失败时直连。

## Alternatives considered

按订阅类名推测站点或执行未知程序无法控制兼容性和数据边界。仅凭一个 URL 也不足以认定协议。

## Consequences

同一插件可复用账号配置，子源各自接收运行参数。无可用实现的条目明确跳过，支持恢复并不保证远端可用。合成测试覆盖双子源、搜索详情、播放、重载与重启、非地址参数不外发及回环分类。
