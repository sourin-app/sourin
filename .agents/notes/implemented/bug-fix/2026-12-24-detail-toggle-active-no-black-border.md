# Agent Note: 修复详情页收藏与追更开态按钮误绘黑色实线边框

Status: implemented

Independent: 修复详情页 `_ToggleButton` 在开态（已收藏/追更中）误将 `BorderSide.none.color`（默认纯黑）传给 `AppOutlinedButton.borderColor` 导致渲染纯黑色实线描边的视觉缺陷，不推翻关态 `outlineVariant` 描边与四枚操作按钮同源同档契约。

## 问题

1. `lib/ui/detail_page.dart` 中 `_pillBorderStyle(colors, on: on)` 约定开态返回 `BorderSide.none`（无描边，靠底色与前景色区分），关态返回 `BorderSide(color: colors.outlineVariant)`。
2. 调用点（`_ToggleButton`、换源、下载）向 `AppOutlinedButton.icon` 传入的是 `_pillBorderStyle(colors, on: on).color`。由于 Flutter 中 `BorderSide.none.color` 的默认值是非空的 `Color(0xFF000000)`，`AppOutlinedButton` 收到非空 `borderColor` 后重新构造了 `BorderSide(color: borderColor!)`（默认 `BorderStyle.solid`、`width: 1.0`），导致已收藏与追更中按钮出现一圈纯黑色实线边框。

## 决策

1. **在 `lib/ui/detail_page.dart` 增加 `_pillBorderColor` 辅助函数并统一替换三处调用**：
   - 当 `_pillBorderStyle(colors, on: on).style == BorderStyle.none` 时返回 `null`；关态仍返回 `colors.outlineVariant`。
   - `AppOutlinedButton` 收到 `borderColor: null` 时传入 `side: null`，`_ActionButton` 跳过前景 `MiuixSquircleBorder` 描边绘制；关态行为与颜色来源保持不变。
2. **补齐开态无描边回归测试**：
   - `test/zz_t66_glass_detail_outlined_test.dart`：在最小侧栏双三字态用例中同步断言开态「已收藏」「追更中」不存在实线描边，关态「换源」「下载」保留实线描边。

## 备选方案

- 方案 A（未采用）：给 `AppOutlinedButton` 改为直接接收 `BorderSide?`。会扩大公共组件签名变更面，且现有其它调用方并无该需求。
- 方案 B（已采用）：在 `detail_page.dart` 侧将 `BorderSide.none` 正确映射为 `borderColor: null`，改动最小且保持 `AppOutlinedButton` 签名与关态行为完全兼容。

## 影响与验证

- 影响范围：仅影响详情页操作行开态（「已收藏」「追更中」）按钮边框，移除异常纯黑实线描边；关态按钮与其余页面无变化。
- Flutter 回归测试：`test/t27_w3_download_button_style_test.dart`、`test/zz_t66_glass_detail_outlined_test.dart`、`test/zz_feedback_controls_detail_test.dart`、`test/windows_detail_action_feedback_test.dart`、`test/t58_media_page_layout_test.dart` 全绿。
- 零站名门禁：`test/t98_no_site_names_test.dart` 干净快照全绿。
