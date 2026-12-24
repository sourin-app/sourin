# Agent Note: 开放插件市场与同源更新

Status: implemented

Related: [订阅能力](2026-12-20-external-csp-delegation-and-probe.md), [脚本执行](2026-12-20-js-host-crypto-and-runtime-reuse.md)

## Problem

单仓安装无法聚合自选索引、按缺失类发现插件或安全地区分不同仓库的同名插件。

## Decision

rust/sourin_core/src/plugins/github.rs 扩展可选清单并仅在缺失时有界读取脚本头。registry_store.rs 原子保存自选源，隔离单源失败，限定授权仅供公开仓库搜索。commands_remote.rs 与 commands_provider.rs 在下载和写入前后核对安装身份、来源和版本。lib/core/plugin_marketplace.dart 及市场弹窗处理预览、筛选与批量操作；源卡片保留确认更新和示例只读。

## Alternatives considered

强制一个中心仓库会限制发现；仅按插件 ID 更新会混淆来源；无视损坏清单会误装普通文件。

## Consequences

市场默认无预设源；脚本头需在前 2048 字节内。清单不是信任签名，用户仍须选择可信来源。合成回环和控件测试覆盖预览、并发聚合、限流、冲突、配置保留、缺少能力、方向键和安装失败重试。
