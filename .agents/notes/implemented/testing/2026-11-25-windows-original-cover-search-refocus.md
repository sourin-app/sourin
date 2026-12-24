# Agent Note: 原封面搜索后的输入激活

Status: implemented

日期：2026-11-25

## Problem

[合并计划](../../proposed/feature/2026-11-24-windows-client-feedback-9-items.md) 01 的 v27 包在 v36 实际搜索中显示“潜伏：附身”的原海报。搜索后直接执行第二个关键词的原 MSAA SetValue 返回 E_FAIL；七步通过、第八步失败，原件保留。不能据此宣称另外六张封面通过。

## Decision

实际截图回执中，原编辑节点 focused=false、setText=false、tap=true。搜索结果页面上的原输入框可以被再次点击。后继采用原编辑节点的默认 tap，再重新读取并执行 SetValue；不调用宿主输入、原生 SetFocus、窗口激活或放宽身份守卫。本轮不改产品输入行为，不重建相同 AOT。

## Verification

证据根：`D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/windows-feedback-20261124-v1`。

- `windows-original-cover-search-red-v36.json`：第一张实际海报已查看，第二次 SetValue 原失败保留；应用正常退出 0、147 次连续 Job 零成员、无强制清理，driver/wrapper 业务仍为 false。该轮宿主为已解锁状态，锁定观察为 0；独立桌面未切换。837 个源码、59 个包成员与 v27 ZIP 重新核对。
- 原截图的进程回执确认编辑节点不聚焦且不提供 setText，仍提供 tap；原 MSAA 聚焦标记不用于推定 Dart 当前焦点。
- `search-refocus-after-results-v36`：新针对性测试误把 EditableText 与结果卡片同文案计为一个，整轮失败保留；不算产品故障。改为定位结果 Text 后，`search-refocus-after-results-v36-r2` 一项通过，真实 SearchPage 的原 tap、重新读取、setText、提交和两个关键词结果均通过。没有改产品源码。

另六张原封面、首页刷新与完整 01/18 的实际后继继续推进。现有 JS 全文保存、重开、取消与排序不重测；只验 Windows，不 push 或发布，不派代理。

## Consequences

详见正文记录的验证结果、影响范围与遗留边界。

## Alternatives considered

历史记录未单独记录备选方案；当前保留原笔记正文内容与既有结论不变。
