# 源配置改回原值后拒收旧请求状态

Status: implemented; component regression passed, packaged Windows follow-up pending

Date: 2026-11-28

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)12；补充[源配置健康归属](2026-11-21-source-health-config-lease.md)，接续[聚合配置实测](../testing/2026-11-28-windows-subscription-config.md)。

## Problem

健康记录按配置内容指纹区分 A 和 B，但内容相同不能区分“原来的 A”和“改回来的 A”。原 A 请求尚未结束时，配置经列表观察或成功保存变为 B 再返回 A，迟到的带指纹成功/失败仍可覆盖此前已保存的 A 状态。单次请求和搜索观察均存在此问题；请求使用别名而核心实际选择另一源时也受影响。

## Decision

复用现有配置令牌，配置发布或失效时更新不可变快照；请求直接持有快照引用，不在每个请求开始时复制注册表。完成时按核心实际 lease 的源 ID 找到请求发出时的令牌：lease 与该旧令牌匹配、令牌却已失效，则不写入健康状态。搜索票据同样保留发出时的快照，结束或更换资料目录时释放。

已完成并保存的历史记录保持。未变配置的列表重载保留原令牌；请求开始时元数据仍是 A、实际核心 lease 已是 B 的响应仍可记录为 B。此前文档允许回到 A 重用历史的规则继续适用于已保存结果，不再允许已知旧配置下的在途请求在换配置后改写该历史。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `health-roundtrip-red-v172` 在修改前复现 8 项业务失败，两个正对照通过：单次/流式 × 成功/失败 × 列表观察/保存确认的 A→B→A。`health-roundtrip-routing-red-v172` 在独立基线工作区复现实际 lease 源与调用别名不同的第 9 项业务失败；基线健康生产文件 SHA 与修改前完全相同。
- `health-roundtrip-green-v172` 共 64 项通过；增加流式 B 正对照和路由源回归后，`health-roundtrip-final-v172` 新 12 项通过。去重后为 12 新项与 54 相邻项，共 66 个场景，不将两轮重复项相加。
- 检查包含实际 JSON 快照写盘、新请求继续生效、已有历史保持、真实 B lease、搜索票据释放、旧源状态、配置令牌和既有未管理源边界。没有修改既有测试预期来掩盖失败。
- `health-roundtrip-analysis-v172-r2` 按诊断多重集比较，前后均为 0 error/0 warning、同两条既有 info。首轮比较只做成员匹配而漏计重复括号提示；原日志保留，新增括号提示已修正。

这些是 Windows 上运行的组件/接口边界检查，尚不代表打包客户端实际配置切换通过。完整第 12 项仍开放，后续继续使用同一隔离资料和命名空间。

## Consequences

迟到结果不再只因地址改回原值就重新有效。快照按配置变化创建，多个在途请求共享；不增加网络请求、计时器或持久化格式。没有已知配置令牌的旧兼容响应仍沿用既有 lease/epoch 规则，其边界没有扩大为已验收范围。
