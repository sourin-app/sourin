# Agent Note: 修复搜索页按键劫持与 Windows 中文输入兜底丢字

Status: implemented

## Problem

前情笔记：[2026-12-18-search-focus.md](2026-12-18-search-focus.md)、[2026-10-28-windows-ime-composition-read-by-runner.md](2026-10-28-windows-ime-composition-read-by-runner.md)。

桌面端搜索页同时存在两项交互缺陷：
1. 搜索框外层 `MiuixCard` 传入了 `onPressed: focusInput`，导致其内部套了一层 `MiuixPressable`（含 `FocusableActionDetector` 与无条件 `CallbackAction<ActivateIntent>`）。当子 `EditableText` 持有主焦点时，`Enter`、`NumpadEnter` 与 `Space` 被外层快捷键提前消费并重复调用 `focusInput`，平台文本输入层收不到回车提交动作。
2. `lib/core/ime_fallback.dart` 的 `_ImeCommits` 存在三处丢弃提交的边界缺陷：`enqueue()` 在 `before.composing` 展开时直接丢弃 `commit`；同帧多段 `commit` 期间 `controller.value` 变化会覆写前一段 `_pending`；下一帧仅用 `controller.text != before.text` 防双插，当 Windows 引擎发出 `len=0` 空更新清空原有文本或清除拼音预览时误判为“引擎已提交”而跳过补插。

## Decision

1. 在 `lib/ui/search_page.dart` 移除搜索框外层 `MiuixCard` 的 `onPressed: focusInput`，改用 `TextFieldTapRegion`（默认 `groupId = EditableText`）+ `GestureDetector(behavior: HitTestBehavior.translucent, excludeFromSemantics: true, onTap: focusInput)` 包裹。点击放大镜与留白仍可聚焦输入框，已聚焦状态下再次点击不会触发 `EditableText.onTapOutside` 失焦或打断 IME 合成，且不再引入外层 `FocusNode` 与快捷键拦截。
2. 在 `third_party/flutter_miuix/lib/src/theme/miuix/foundation/miuix_pressable.dart` 为 `MiuixPressable` 增加全局防呆：将 `ActivateIntent` 处理器替换为受控 `_MiuixPressableActivateAction`，当 `FocusManager.instance.primaryFocus` 位于后代 `EditableText` 内部（且非自身焦点节点）时 `isEnabled` 与 `consumesKey` 返回 `false`，使按键透传给文本输入层，同时保持 `MiuixPressable` 自身获焦时的键盘激活行为。
3. 重构 `lib/core/ime_fallback.dart` 的 `_ImeCommits`：移除 `enqueue()` 时刻的展开态 `composing` 提前丢弃；对同一 `target` 与 `controller` 在下一帧前收到的多段 `commit` 持续累积不覆写；记录剥离 `composing` 区间后的基线文本与替换区间，下一帧按当前 `composing` 与文本状态准确区分“原生引擎已正常提交（不双插）”、“引擎空更新破坏原文本（恢复基线并插入）”与“引擎清掉/残留拼音未提交汉字（替换为中文）”。

## Alternatives considered

1. 仅在 `search_page.dart` 移除 `MiuixCard.onPressed`、不改 `MiuixPressable`：可解决当前搜索页，但仓库内其他页面若再把输入框放进可点击 `MiuixCard` / `MiuixPressable` 仍会复发同类按键劫持；在 `MiuixPressable` 增加后代 `EditableText` 焦点让位可一次根治。
2. 在 `ime_fallback.dart` 改为同步插入：历史真机取证已证实同步插入会被 Windows 引擎同毫秒的 `len=0` 空更新覆盖，故保留 `addPostFrameCallback` 推迟到下一帧落地，并修正基线记录与防双插判定。

## Consequences

- 搜索框聚焦后 `Enter` / `NumpadEnter` / `Space` 不再被外层消费，`TextInputAction.search` 稳定触发 `_doSearch()`；点击放大镜图标可聚焦且已聚焦时不闪断焦点。
- `MiuixPressable` 在自身获焦时维持原有键盘激活能力，在后代 `EditableText` 获焦时自动让位。
- Windows 中文输入兜底在已有文本遭空更新清空、`enqueue` 时存在展开态 `composing` 以及同帧多段提交场景下均不再丢字，原生引擎正常提交场景仍避免双插。
