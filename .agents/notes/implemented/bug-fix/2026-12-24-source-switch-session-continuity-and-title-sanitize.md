# Agent Note: 换源弹窗选源后后台续跑复接与默认搜索词画质噪声清洗

Status: implemented

Related: [../architecture/2026-12-24-stage2-core-cache-error-transparency-and-ui-polish.md](../architecture/2026-12-24-stage2-core-cache-error-transparency-and-ui-polish.md) — extends the Stage 2 `WorkSearchCache` pipeline so mid-search source switching preserves earlier hits and writes complete results into cache.

## Problem

连续两次跨源换源时，如果在第一次换源搜索尚未完成前就点选了某个候选源切走，随后再次点开换源，会出现前半程已搜到的候选结果全部丢失、甚至整批结果大幅减少的问题。根因有两点：

1. `lib/ui/widgets/source_switch_dialog.dart` 在用户点选候选源关闭弹窗时直接置 `_closed = true`，向流式搜索回调返回 `false` 立即中止搜索，同时因搜索被标记为 cancelled 而跳过写入 `WorkSearchCache`，导致前半程结果直接丢弃。
2. 切到标题末尾附带清晰度/配音/版本标注（如 `4k`、`1080P`、`(高清中字)`）的候选源后，第二次打开换源直接把带噪声的片名作为默认搜索词，既无法命中先前缓存键，也会让绝大多数第三方源搜不到结果。

## Decision

1. 在 `lib/ui/widgets/source_switch_dialog.dart` 引入 `_SwitchSearchSession` 与单例句柄 `_activeSwitchSearchSession`：
   - 仅当用户通过 `_pick` 选源关闭弹窗时调用 `detachForPick()`，让该次搜索在后台继续接收剩余事件，全部完成后写入 `WorkSearchCache`。
   - 若用户未选源直接取消关闭弹窗，仍调用 `detachAndCancelIfUnpicked()` 立即中止搜索且不写半成品缓存，保持原有契约不变。
   - 同一作品在后台搜索未完成前再次打开换源时，校验归一化关键词、源指纹与 `sourceRevision` 一致后直接复接 `_activeSwitchSearchSession`，立即重放已到达的 `hit`/`miss` 事件（按新的 `currentProvider` 排除当前源）并持续接收后续事件；若后台已完成则直接命中 `WorkSearchCache`。
   - 切换不同作品、主动强制重搜或测试复位 `debugSetSwitchSearchRunner` 时立即取消残留后台会话。
2. 在 `lib/core/title_match.dart` 新增 `sanitizeSwitchSearchTitle(String raw)`，在换源弹窗初始化默认搜索词时剥离片名末尾由第三方源拼接的画质/配音/版本/集数标注（含括号包裹），同时保留季数、部数、剧场版、年份等作品身份信息；若剥离后为空则回退原文。
3. 在 `test/t20261224_source_switch_session_continuity_test.dart` 补齐清洗函数单测、搜到一半选源后台续跑与脏标题二次打开复接测试、以及后台落缓存后二次秒中测试。

## Alternatives considered

1. **在点选源时直接把半成品结果写入 `WorkSearchCache`**：会导致后续再次打开换源误把不完整列表当成完整缓存命中，漏掉尚未返回的源，破坏缓存完整性契约。
2. **在弹窗关闭时无条件保留所有搜索在后台继续跑**：会改变用户主动取消弹窗即停止网络请求的预期，也会破坏既有“关闭打断未完成搜索不写缓存”的回归测试。
3. **直接用 `extractCoreWorkTitle` 作为换源搜索词**：会连同季数、剧场版等区分不同作品的修饰词一并删掉，反而引入大量错季/错片噪声。

## Consequences

- 搜到一半切源后再二次换源，既能立刻看到第一次已搜出且非当前源的候选，也能无缝续接剩余源结果并在完成后沉淀到 `WorkSearchCache`。
- 切到带 `4k` 等后缀的源后再次换源，搜索框默认填入清洗后的干净片名，命中缓存与搜索召回率恢复正常；用户仍可手动改词搜索。
- 后台最多仅保持 1 个活跃换源搜索会话，切作品、手动重搜或完成后自动清理，无泄漏风险。
