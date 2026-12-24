# Agent Note: 跨插件分享解析鉴权失败透传登录插件归属与登录类别

Status: implemented

Independent: 修复聚合内容源经独立分享解析插件取流报 `unauthorized` 时丢失登录目标插件与登录类别导致播放页不显示「登录」按钮的问题，不推翻既有登录入口能力门控与非登录错误分流约束。

## 问题

1. 聚合内容源本身无登录能力（`showLoginEntry == false`），当其剧集经 `share-v1:` 交由独立分享解析插件执行 `resolve_share` 并抛出 `unauthorized` 时，`rust/sourin_core/src/playback/share.rs` 直接上抛错误而未附带分享解析插件 ID；播放页 `_isAuthError` 仅核对当前播放源的 `_loginEnabledProvider`，直接拦截登录按钮渲染，且 `_loginAndRetry()` 也仅打开当前播放源登录弹窗。
2. JS 插件错误映射 `map_js_error` 对 `unauthorized` 未写入 `login_kind`，导致具备登录能力的插件报错时回落到 `PlaybackFailureKind.permission`（会员/地区提示）而非 `PlaybackFailureKind.accountSignIn`（请先登录内容源）。

## 决策

1. **Rust 错误模型与 FFI 透传**：
   - `rust/sourin_core/src/model.rs`：`ProviderError` 新增可选字段 `login_provider: Option<String>`（`skip_serializing_if = "Option::is_none"`，无该字段时保持序列化格式不变）。
   - `rust/sourin_core/src/plugins/mod.rs`：新增 `JsPluginProvider::map_provider_js_error`，当插件声明 `login_required || login_supported` 且错误为 `Unauthorized` 时补齐 `login_kind = Some("site:<id>")`。
   - `rust/sourin_core/src/playback/share.rs`：在 `resolve_share` 失败时，若分享解析插件支持登录入口，则为鉴权错误写入 `login_provider = Some(owner.manifest().id)` 与 `login_kind`。
   - `rust/sourin_core/src/playback.rs` 与 `rust/sourin_core/src/ffi.rs`：在 `provider_err_to_string`、`ProviderError::into_ffi_json` 与 `err_json` 中无损透传并剥离 `login_provider` 标记。
2. **Flutter 播放页跨插件就地登录**：
   - `lib/core/ffi.dart`：`SourinCoreException` 与 `_decodeReply` 解析可选 `loginProvider`。
   - `lib/ui/player_page.dart`：缓存具备 `showLoginEntry` 的插件集合与 `_errorLoginProvider`（随 `_errorLoginKind` 同生命周期置空/赋值）；抽离顶层纯函数 `resolveAuthLoginTargetProvider` 与 `canShowPlayerLoginAction`，在 `_isAuthError` 与 `_loginAndRetry` 中优先校验并打开 `loginProvider` 对应的插件登录窗口。

## 备选方案

- 方案 A（未采用）：在播放页仅靠错误文案或当前线路标签猜测需要登录的分享插件。该做法容易在多分享插件并存或线路命名变更时误判目标插件，违背结构化归因原则。
- 方案 B（已采用）：由 Rust 分享解析执行点直接标注真实 `owner.manifest().id` 作为 `login_provider` 并经 FFI 透传，Flutter 端只按结构化字段与 `showLoginEntry` 能力门控渲染按钮。

## 影响与验证

- 影响范围：仅在具备登录能力的 JS 插件或分享解析插件返回 `Unauthorized` 时生效；不支持登录的源与普通权限/会员错误行为保持不变。
- Rust 单测：`share_unauthorized_carries_share_owner_login_provider_and_kind`、`share_selection_proxy_order_and_login_are_enforced`、`login_kind_marker_tests` 全绿。
- Flutter 单测：`test/ui/playback_segment_seam_test.dart`、`test/cycani_login_state_test.dart`、`test/zz_t1057_playback_failure_owner_test.dart`、`test/zz_feedback_source_health_lease_test.dart`、`test/t20261105_playback_error_privacy_test.dart` 全绿（76/76）。
- 零站名门禁：`test/t98_no_site_names_test.dart` 干净快照 9/9 通过（`offenders=0`、`空豁免条数=0`）。
