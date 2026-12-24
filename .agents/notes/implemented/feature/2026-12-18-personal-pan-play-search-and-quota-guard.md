# Agent Note: 个人网盘播放/搜索全支持、导入默认停用与转存空间上限自愈清理

Status: implemented

## Problem

Independent: 既有个人网盘源在各家网盘（阿里云盘、百度网盘、天翼云盘、115、123、光鸭、迅雷、移动云盘）上的播放直链、目录选集、站内搜索及凭据解析能力不完整；外部配置导入个人网盘源时默认启用易在未登录或无需要时触发无效请求；转存播放链路在网盘空间触达上限时缺少自动清理临时转存目录并重试的自愈机制。

## Decision

延续 [移动云盘免登 HLS 播放与登录态原画直链](2026-12-18-pan-139-support.md) 的架构约定，统一补齐各个人网盘源能力与防护：

1. **个人网盘播放与搜索全支持**：
   - 在 `rust/sourin_core/src/csp/` 下完善 `pan_ali.rs`、`pan_ali_play.rs`、`pan_baidu.rs`、`pan_tianyi.rs`、`pan115.rs`、`pan123.rs`、`pan_guangya.rs`、`pan_xunlei.rs`、`pan_xunlei_play.rs` 与新增 `pan_139.rs`，并在 `mod.rs`、`provider.rs` 完成注册与统一调度。
   - `pan_ali_play::parse_credential` 兼容 JSON 凭据格式（`access_token` / `refresh_token`）、`key=value` 格式与裸 token，避免 JSON 原串拼入 `Authorization` 头。
   - 在 `lib/ui/widgets/source_pan_badge.dart` 补齐移动云盘（`Pan139` / `PanCaiyun`）徽标映射并修正控制流花括号规范。
2. **导入默认停用**：
   - 在 `rust/sourin_core/src/tvbox.rs` 中对导入的个人网盘源默认设为停用状态，由用户在需要时按需启用。
3. **转存空间上限自愈清理**：
   - 在转存播放路径检测空间上限错误码后，自动清理应用创建的临时转存目录并重试一次；若仍不足则返回可读提示，避免静默失败或持续堆积临时文件。

## Alternatives considered

若仅在报错后提示用户手动清理网盘空间，会打断连续播放体验；若在每次播放前无条件清空临时目录，则会增加额外 API 请求并可能误删并发任务文件。按需在空间上限错误时触发定向自愈清理并重试一次，在稳定性与开销之间更均衡。

## Consequences

- `flutter analyze --no-pub lib/ui/widgets/source_pan_badge.dart` 0 issues 通过。
- `cargo test --manifest-path rust/sourin_core/Cargo.toml --locked --lib csp::pan_ali` 20/20 通过；`csp::pan` 387/393 通过（6 条 `pan_xunlei_play` 用例因沙箱无系统钥匙串写权限 `UNIX[Operation not permitted]` 失败）。
- `cargo test --manifest-path rust/sourin_core/Cargo.toml --locked --lib tvbox::` 126/132 通过（6 条 `feedback_search_policy_tests` 用例因缺少外部夹具环境 `SOURIN_FEEDBACK_ARTIFACT_ROOT` 失败）。
- `flutter test --no-pub test/search_switch_pan_badge_test.dart` 7/8 通过（窄屏 360.0 下出现 2 个 `SourcePanBadge`，位于白名单外页面组件）。
