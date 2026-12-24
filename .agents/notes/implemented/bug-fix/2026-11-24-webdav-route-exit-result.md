# Agent Note: WebDAV 连接结果不跨退场页面显示

Status: implemented

## Problem

合并计划 06 要求离开页面后的迟到结果不出现在新页面。已有 `mounted` 检查仅覆盖页面已经销毁的情况。真实 Navigator 弹出页面后，旧页面在退场动画期间仍保持 mounted，此时连接成功与失败都能把 Toast 显示到返回的页面上。

## Decision

`SyncPanel._testSync()` 在发起测试时保存所属 ModalRoute；异步结果返回时同时检查 State 存在和该原始路由仍为当前路由。退场页面不提交 Toast。未放在路由中的现有嵌入面板仍按 mounted 规则工作，按钮忙碌状态继续正常收口。

## Alternatives considered

- 仅等 dispose 后清理不能覆盖退场动画期间。
- 取消通用 FFI 命令会影响连接检查之外的传输，本问题只需要阻止离页结果跨页面显示。

## Consequences

- 用户离开测试页后，不会在返回页面收到该页面的迟到成功或错误提示。
- 本次 Dart 产品源码改变，需要重新生成匹配 AOT 并核查后继 Windows 包。此前 v7 包不能代表此修复。

## Verification

新增两个实际 Navigator widget 回归，设置一秒退场动画，确认旧 SyncPanel 仍在树中，然后完成成功或失败请求。修复前两个用例都失败，原 Toast 文本及日志保存在外置 `toast-route-red-v1`；修复后两个用例通过，正常成功、正常失败和销毁后迟到结果三个相邻回归也通过，合计五项，记录在 `toast-route-green-v1`。只运行受影响的 WebDAV 用例，没有重复已通过的 JS 保存、重开、取消不写或排序验收。

最终写法明确保留 mounted 条件，避免异步 context 检查告警；相同五项在 `toast-route-green-v2` 再次通过。定向分析没有错误或警告，仅原有一条 prefer_const_constructors 信息，记录在 `toast-route-analysis-v2.log`。最终源码以 green-v2 的输入哈希为准。

源码提交 c0ef969 的 Windows v8 核心与应用构建自然成功，实际重新执行 gen_snapshot；835 个产品/补丁源文件、59 个包文件与 9 个资源通过核对。新 AOT SHA256 为 E54434D4E742A032505A11D6A47CA9544668532B4CE928E5725FB237AB6E5141。候选包位于 `D:/WishProject/daidai_scripts/sourin-w24-build-v1/runtime`，完整记录为外置 `toast-route-package-v8.json`，旧包字节已归档核对。新包已经匹配源码，但完整页面验收与真实数据正常启动交付尚未完成。

上述是 Windows 上的组件回归，实际客户端的深色主题、去重和离页场景仍待验收。外置证据根目录为 `D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1/`。本条补充[WebDAV Toast 与连接时限](2026-11-24-webdav-connectivity-deadline.md)，沿用[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 06。
