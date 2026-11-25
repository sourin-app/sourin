# Agent Note: 插件链接与 JS 独立字段

Status: implemented

Relations: [Windows 合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md)第 10 项；[旧双方向草稿验收](../testing/2026-11-25-windows-js-mode-drafts.md)记录旧交互的独立历史证据，部分重叠，保留互链。

## Problem

用户要求源链接和 JS 不再共用输入框，选中哪一种就使哪一种生效。现有两个 controller 只保留弹窗草稿，保存和重开仍不能保留独立源码与选择状态。

## Decision

同一表单显示两个固定字段，两份内容和选择状态一起持久化。仅验证和使用选中字段；未选内容原样保留。旧资料按实际安装来源迁移。源码模式不允许链接更新覆盖运行脚本。保留现有身份、并发与排序规则，并接通新增和编辑入口。

## Verification

旧提交 `6f9fd37` 纯净副本的新测试实际 RED：源码选中时找不到独立链接输入框。环境准备失败保留，只有 `plugin-separate-fields-red-v33-r3` 是业务反例。

`plugin-separate-fields-widgets-v33-r3`：21 项 Windows 组件回归通过，包含源管理新增入口、设置编辑入口、两份独立文本、取消、仅切换模式的未保存提示与真实输入语义。首轮去掉自动聚焦后 4 项语义回归失败；补上各自 FocusNode 和模式对应焦点后通过。

`plugin-editor-core-v33-r3`：4 项核心回归通过，涵盖本机 HTTP 下载、源码→链接→源码、重启读回、未选字段无效仍可保留、源码模式无更新请求、写入失败恢复、删除清理、旧资料迁移，以及迟到的链接请求不得覆盖新的本地选择。相邻 JS 生命周期 10 项与链接身份 9 项通过。首轮测试夹具返回类型编译失败、一次错误筛选产生 0 项测试，均保留且不计通过。

静态分析与纯净基线比较新增诊断 0 条、无 error；131 条既有诊断保留，不能称全绿。只验 Windows。

笔记总门禁仍因其他既有笔记格式失败：纯净 HEAD 快照为 44 条，本次迁入 implemented 并修正状态后为 39 条，新增 0 条；`notes-gate-comparison-v33.json` 保留对照，不把总门禁记为通过。

源码 `cc636d8` 构建 v33 核心与 AOT。实际 900×600 Windows 表单同时显示链接、源码和选择按钮；原保存入口使本地脚本与远程脚本分别生效，另一份文本保持不变。源码保存没有 HTTP 请求，链接保存仅请求一次，切回源码没有新增下载。

`w24-js-separate-save-v33` 的 21 个业务动作通过，但隔离守卫原子写入状态失败（1175）后强制清理；该轮整体仍为 false，原结果不改写。后继 `w24-js-separate-reopen-v33` 在新进程逐字符读回两字段、默认链接，切回源码后核对实际运行文件及源名称；`w24-js-separate-source-restart-v33` 再次新进程逐字符读回两字段、默认源码。两次后继均通过原 Ask/Quit 自然 exit0、Job 连续至少 8 秒无成员、无强制清理。没有注入宿主输入或切换宿主桌面。

原始证据在外置 `resume-current/smoke-runs/`；汇总 `windows-feedback-20261124-v1/windows-plugin-separate-fields-v33.json`。840 个产品源文件、67 个包成员与 ZIP 逐 SHA 核对；包 `Sourin-Windows-v33-candidate-20261125.zip` 的 SHA256 为 `2AAD1411FBEFE5C12DC6FB16DD4FD9D3F341F2A81893DC4D5419017BBE1450A3`。完整 18 项与真实资料普通启动继续开放。

## Alternatives considered

只拆输入框不能解决重开丢值；只存选中值不能保留另一份内容。

## Consequences

新增兼容旧资料的编辑配置。此次行为取代原单框自动识别；历史验证保留，不作为新需求通过证据。核心双文件提交捕获错误后恢复原字节；它不是断电恢复日志。
