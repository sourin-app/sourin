# Agent Note: Windows 搜索错误类型保留

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)13；接续[AppGet 分类错误类型](2026-11-26-windows-appget-catalogue-error-kind.md)和[正常空搜索健康](2026-11-26-windows-empty-search-health.md)。

## Problem

生产 Provider 已区分解析和网络错误，但 Registry 将失败缩成字符串，命令通道和 Dart 健康记录、页面再次固定为 other。AppGet 坏格式搜索因此只显示通用失败，磁盘也丢失类型。

## Decision

并发搜索内核保留 ProviderError；正常空页保留独立 None 语义。原 reason-only 调用入口保持兼容，原取消与并发调度共用同一份内核。命令流添加可选 error_kind，沿原 FFI JSON 到 SearchStreamEvent，再交给既有白名单安全摘要与健康持久化。既有配置租约随同一次响应原样传递。

## Verification

外置证据根为 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `search-kind-core-red-v70`：真实AES HTTP响应通过生产Provider、Registry和命令事件后，parse/network两项缺类型，正常空页通过。后继 `search-kind-core-green-v70` 三项通过，并核对原配置租约与旧批量结果。
- `search-kind-registry-green-v70` 七项覆盖首条立即交付、有界并发、错误隔离、隐藏/聚合参与与立即取消，均通过。
- `search-kind-dart-red-v70` 明暗页面和两种健康持久化四项失败。修复后 `search-kind-dart-green-v70-r2` 58项通过，含未知类型安全摘要、失败→空成功、拒收不改状态、健康租约与源参与；另原Windows输入/提交入口三项通过。
- 首轮后继 `search-kind-dart-green-v70` 57通过1失败原件保留：旧空结果测试假定一次零时等待足以完成冷读。测试现先完成健康加载，专门的冷读不阻塞/读取失败用例仍保留并通过；未改变产品异步行为。
- 当前与HEAD完整lib副本使用同一依赖分析，均95条既有诊断，代码/文本计数新增0。新核心、新AOT及实际Windows后继继续，完整13/18未关闭。
- v58新核心与新AOT实际搜索通过：原输入框/搜索按钮依次收到坏格式、503、空成功，页面与磁盘分别为parse、network/503、succeeded=true，恢复后旧错误消失。17业务步、18命令，原Ask/Quit自然exit0、150次Job零成员8.016秒，七表/三个JS/开关及842源码/67成员/ZIP一致。`search-kind-actual-v70/result.json`整体false保留：随后“查看全部”分类列表503被误显示“这个分类暂无内容”，缺原重试。工具过早读取ready的未执行失败也保留，未改守卫。该分类列表缺口继续修复，搜索类型子链已通过，不关闭完整08/13/18。

## Alternatives considered

重新猜错误文字会丢失生产Provider已知的事实；仅修页面会让磁盘持续错误。全部替换旧搜索接口会扩大兼容面，故保留旧入口，新增类型化内核出口与可选事件字段。

## Consequences

搜索页能区分解析失败和网络失败，不显示原始响应或私密请求内容。没有结果仍是成功，取消/迟到与配置归属规则保持。新字段同时改变核心和Dart，交付必须重建两者，不复用旧AOT冒称匹配。
