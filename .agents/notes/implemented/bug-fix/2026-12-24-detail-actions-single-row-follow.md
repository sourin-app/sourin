# Agent Note: 详情页紧凑操作按钮与间距收紧防追更态折行

Status: implemented

Independent: 修复详情页侧栏在最小宽度（348px，内容宽 300px）下显示「追更中」或同时处于「已收藏 + 追更中」双三字态时，第四枚「下载」按钮被挤到第二行的问题，不推翻四枚按钮同源同档与 `Wrap` 防溢出契约。

## 问题

1. 详情侧栏宽度由 `lib/ui/media_page.dart` 计算为 `(width * 0.30).clamp(348.0, 440.0)`，扣除左右内边距 `24 × 2` 后最小内容宽为 `300px`。
2. 既有 `AppOutlinedButton` 水平内边距为 `10px`、`_ActionButton` 图标文字间距为 `8px`、详情页 `_Info._rest` 操作行 `Wrap` 水平间距为 `8px`。当「追更」切换为三字「追更中」（或与三字「已收藏」并存）时，四枚按钮总宽度超过 `300px`，导致第四枚「下载」按钮折行到第二行。

## 决策

1. **统一收紧紧凑描边按钮水平留白，保持四枚按钮同源同档**：
   - `lib/design/widgets/app_outlined_button.dart`：将 `padding` 水平内边距由 `10` 收紧为 `7`（`EdgeInsets.symmetric(horizontal: 7, vertical: padded ? 6 : Sp.x2)`），四枚操作按钮继续共用同一 `AppOutlinedButton.icon` 组件，平台高度差（Windows/macOS 32px、Android 36px）与圆角/描边/字重完全不变。
   - `lib/ui/widgets/miuix_controls.dart`：`_ActionButton` 仅对紧凑尺寸按钮（`size != null && size.height <= 32`）将 `iconGap` 收紧为 `Sp.x1`（`4.0`），其余尺寸按钮维持 `6.0` / `Sp.x2`（`8.0`）。
2. **收紧详情页操作行 `Wrap` 水平间距并保留换行兜底**：
   - `lib/ui/detail_page.dart`：`_Info._rest` 操作行 `Wrap` 的 `spacing` 由 `Sp.x2`（`8`）收紧为 `Sp.x1`（`4`），继续保留 `Wrap` 与 `runSpacing: Sp.x2`，确保极窄视口仍安全换行不溢出。
3. **补齐最小侧栏宽双三字态回归测试**：
   - `test/zz_t66_glass_detail_outlined_test.dart`：新增 `four detail actions stay on one row at minimum sidebar width (348px) with 3-char active labels`，断言在 `348px` 侧栏宽度（内容宽 `300px`）下「已收藏 + 追更中 + 换源 + 下载」四枚按钮位于同一行（`top` 差值 `< 1.0` 且不超出容器右边界）。

## 备选方案

- 方案 A（未采用）：调宽详情侧栏最小宽度或将「追更中」缩短为两字。调宽侧栏会压缩左侧视频画面比例；改文案会削弱已开启追更的状态辨识度。
- 方案 B（未采用）：改为 `Row` + `Expanded` 强制单行平分。会导致窄屏下文字截断或溢出，且破坏既有 `Wrap` 防溢出与二字态等宽契约。
- 方案 C（已采用）：通过微调 `AppOutlinedButton` 水平内边距、32px 紧凑按钮图标间距与操作行 `Wrap` 水平间距，在不改侧栏宽度与文案的前提下，使最小侧栏宽双三字态总宽控制在 `300px` 以内。

## 影响与验证

- 影响范围：使用 `AppOutlinedButton` 与高度 `<= 32` 的紧凑 `_ActionButton` 水平留白略微收紧；Windows/macOS 与 Android 高度差异、四枚按钮同源同档与极窄视口自动换行均保持不变。
- Flutter 回归测试：`test/t27_w3_download_button_style_test.dart`、`test/zz_t66_glass_detail_outlined_test.dart`（含新增 348px 双三字态单行断言）、`test/zz_feedback_controls_detail_test.dart`、`test/windows_detail_action_feedback_test.dart`、`test/t58_media_page_layout_test.dart` 全绿。
- 零站名门禁：`test/t98_no_site_names_test.dart` 干净快照全绿。
