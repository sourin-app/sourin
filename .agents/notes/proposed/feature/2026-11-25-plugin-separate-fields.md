# Agent Note: 插件链接与 JS 独立字段

Status: implemented; Windows package acceptance pending

Relations: [Windows 合并计划](2026-11-24-windows-client-feedback-9-items.md)第 10 项。

## Problem

用户要求源链接和 JS 不再共用输入框，选中哪一种就使哪一种生效。现有两个 controller 只保留弹窗草稿，保存和重开仍不能保留独立源码与选择状态。

## Decision

同一表单显示两个固定字段，两份内容和选择状态一起持久化。仅验证和使用选中字段；未选内容原样保留。旧资料按实际安装来源迁移。源码模式不允许链接更新覆盖运行脚本。保留现有身份、并发与排序规则，并接通新增和编辑入口。

## Verification

旧提交 `6f9fd37` 纯净副本的新测试实际 RED：源码选中时找不到独立链接输入框。环境准备失败保留，只有 `plugin-separate-fields-red-v33-r3` 是业务反例。

`plugin-separate-fields-widgets-v33-r3`：21 项 Windows 组件回归通过，包含源管理新增入口、设置编辑入口、两份独立文本、取消、仅切换模式的未保存提示与真实输入语义。首轮去掉自动聚焦后 4 项语义回归失败；补上各自 FocusNode 和模式对应焦点后通过。

`plugin-editor-core-v33-r3`：4 项核心回归通过，涵盖本机 HTTP 下载、源码→链接→源码、重启读回、未选字段无效仍可保留、源码模式无更新请求、写入失败恢复、删除清理、旧资料迁移，以及迟到的链接请求不得覆盖新的本地选择。相邻 JS 生命周期 10 项与链接身份 9 项通过。首轮测试夹具返回类型编译失败、一次错误筛选产生 0 项测试，均保留且不计通过。

核心双文件提交捕获错误后恢复原字节；它不是断电恢复日志。新核心和 AOT 包的实际保存、切换与重开仍待执行。只验 Windows。

## Alternatives considered

只拆输入框不能解决重开丢值；只存选中值不能保留另一份内容。

## Consequences

新增兼容旧资料的编辑配置。此次行为取代原单框自动识别；历史验证保留，不作为新需求通过证据。
