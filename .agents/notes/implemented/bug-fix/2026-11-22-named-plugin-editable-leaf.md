# Agent Note: 插件编辑输入叶的稳定语义名称

Status: implemented

日期：2026-11-22。范围是插件编辑表单 → 应用适配层 → 已 vendor 的实际 SDK Material TextField 叶；原输入回调、可见样式和保存协议保持不变。此决定不改写 [原提交身份决定](<2026-11-16-source-address-submission-semantics.md>) 的 disabled/pointer-only 身份约束。

## Problem

当前包实机源码/链接往返中，可见标签是独立 static-text sibling，实际 editable role42 的 name 为空。现有严格命名 setter 因此没有目标；把匿名按钮资格扩大到输入框或用直接 controller 赋值会混淆真实编辑行为。旧实机仅确认 4096 字 getter 往返见证，没有输入、保存或重启持久化证据。

## Decision

[插件编辑器](<../../../../lib/ui/widgets/plugin_edit_dialog.dart>) 对当前模式传入“插件 JS 源码”或“插件链接”的可选 semanticLabel；[应用适配层](<../../../../lib/ui/widgets/miuix_controls.dart>) 原样透传至 [实际 Miuix 输入叶](<../../../../third_party/flutter_miuix/lib/src/theme/miuix/components/miuix_textfield.dart>)。非 null 的名称仅在原 SDK TextField 周围以 Semantics(label: label, child: field) 合并；null 返回原 subtree。

原 EditableText 仍拥有 value、setText/tap、controller、onChanged、onSubmitted 和 enabled/readOnly/focus。可见 labelText/hint、布局、颜色与 pointer-only 外层手势均保留。不添加 onSetText、不直接写 controller、不 ExcludeSemantics 输入叶，也不扩宽原 Win32 setter 的命名资格。

vendor 的原始 CRLF 文件与可逆补丁按 exact bytes 留证，不能用归一化摘要替代 raw SHA；[vendor 门禁](<../../../../tools/verify_miuix_vendor.py>) 同时验证当前完整补丁和认证的旧 focus-only 前驱。原上游 manifest 保持原件。本批既有 Slider/Snackbar/Pressable 均以认证上游原始 bytes 到当前源的完整一文件可逆补丁登记；不通过跳过 changed file、修改原 manifest 或信任任意 current hash 放行。

## Alternatives considered

- **仅命名表单外层 wrapper**：应用侧改动最少，不必增加适配层参数。未采用：本次有独立可见 label sibling，名称落在 group 不证明 role42 得到名称；命名最终 editor 叶才能以真实语义树断言。
- **直接赋 controller 或添加 onSetText**：容易保证读回值立即变化。未采用：它可能跳过原 onChanged 和父表单 Save 状态更新，不能作为原编辑链的证明。
- **允许匿名 role42 setter**：复用刚接通的匿名按钮操作看似方便。未采用：输入是另一种契约；保留既有严格命名入口，避免第一匹配或坐标回退。

## Consequences

收益是稳定名称位于真正 editable 叶，原输入链仍可通过真实 SemanticsAction.setText 到达，Save 空/非空状态与当前草稿提交得以独立验证。代价是新增一个可选跨层参数和 vendor exact-byte 补丁维护；Flutter 宿主通过还不证明 Windows COM 输入、原生保存落盘或新 PID 重开。

## Verification

- [原生产 RED](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/plugin-input-leaf-red.log>) / [exit1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/plugin-input-leaf-red.exit>) 真实进入 Settings → Source → PluginEditDialog，命中 NAMED_EDITABLE_LEAF_REQUIRED：Expected 1、Actual []。不是编译失败。
- [首 GREEN 尝试](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/plugin-input-leaf-green.log>) 为 3 passed / 1 failed：测试全树 FilledButton finder 包含多个控件。Root 将它限定到真实 PluginEditDialogBody 内的 Save 控件，原命名叶、原 setText、disabled/enabled 和父回调断言保留，失败原件不覆盖。
- [命名输入宿主](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/plugin-input-leaf-green-v2.log>) / [exit0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/plugin-input-leaf-green-v2.exit>)：4 passed。使用 [真实生产宿主测试](<../../../../test/zz_feedback_plugin_input_semantics_test.dart>) 的原 EditableText 语义 action，确认名称确在 isTextField 叶、value/controller、父 Save 空→非空、双草稿往返、原 file/id dispatch 及失败提示分支。传输替身不是原生 JS 校验或磁盘保存。
- [合并原控件回归](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/plugin-input-source-controls-green.log>) / [exit0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/plugin-input-source-controls-green.exit>)：42 passed，包含前述 4 例及原 source submission/drafts/cards/Miuix controls；不与其他旧计数相加冒充新产品覆盖。
- [vendor 初次真门禁](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/named-input-vendor-gate.log>) / [exit1](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/named-input-vendor-gate.exit>) 报本批既有 Slider 未登记改动；不能称门禁通过。其 authenticated 原始 tracked base 精确匹配上游 manifest；可逆 Slider/Snackbar 后继补丁及根实际门禁仍按回执更新。

[最终完整 vendor 真门禁](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/named-input-vendor-gate-v3.log>) / [exit0](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/named-input-vendor-gate-v3.exit>) 使用固定公开 release archive，核全部136 included/22 excluded上游entry，并对六个完整补丁和TextField旧focus-only前驱逐项exact apply/reverse；archiveVerified=true，所有round-trip为true。前两次Slider/Pressable未登记的失败原件保持。源码空格检查保留真实CRLF；统一diff空context前缀是合法语法，由这个exact artifact门核验，不宣称默认git diff-check通过。

新包 `2922A5C719CE6E5867657A9B6A57DF283CECAE3C4E547834D37DC84F01A3CCBB` 已合批构建并绑定60成员。root 在 [实机编辑器](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/next-input-save-v1/named-js-editor-loaded.png>) 与 [fresh tree](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/next-input-save-v1/step-005.done.json>) 看到实际 name=插件 JS 源码、role42。原严格 MSAA put_accValue 的 [空值尝试](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/smoke-runs/next-input-save-v1/step-006.done.json>) 返回 E_FAIL/exit21，独立step007仍是原4096字符getter且Save enabled；完整6028-byte源文件SHA未变，未执行Save。后续iconic窗口guard使run强制结束，不能归因为setter。

[平台独立复核](<D:/WishProject/daidai_scripts/sourin-feedback-20261121-batch1/resume-current/named-input-msaa-setter-failure-review.md>) 将实际Release engine的8BD7…B5251摘要绑定到SDK3.47.5/engine af7e796e…9ded，核common delegate没有kSetValue→SetText映射；MSAA与UIA ValuePattern同走kSetValue，因此只换客户端不证明可写。源码解释与现场HRESULT分层，未冒称现场函数栈。实际输入/Save/完整文件读回/自然退出及新PID不reseed重开仍待；组件Semantics.setText通过不能替代这个平台桥。旧绑定包与失败原件保持历史范围，不标17项或原生持久Save完成。

## Relations

- [Miuix 适配与桥接](<../feature/2026-11-08-miuix-controls-and-framework-bridge.md>)：原视觉标签和适配层所有权保持。
- [原源提交身份](<2026-11-16-source-address-submission-semantics.md>)：原输入叶与 pointer-only 外层手势约束保持；本次只增加名称。
