# 热门影片全量源巡检：CSP 插件侧解析修复

## 背景

在 24 部随机热门影片的全量源巡检中，定位到 3 类确定的插件侧解析与分类问题：

1. `csp_AppYsV2` 的直链媒体扩展名表缺少音频后缀，导致音频直链被误送入 HTML/视频解析链路并卡住。
2. 4 个纯音频插件（`QingtingFM`、`Djuu`、`TingBokan`、`TingJinxia`）未覆写 `CspSite::is_audio_only`，导致聚合搜索/筛选无法将其识别为纯音频源。
3. `csp_YunDuo` 解析播放地址时，`yun_duo_decode` 始终使用写死的默认 `finger` / `aid` / `sk` 常量，未应用 `ext` 中的覆盖值；且上游返回「线路暂时停用」时未映射为明确的可操作中文提示。

## 改动内容

1. **音频直链扩展名补全**（`rust/sourin_core/src/csp/app_ys_v2.rs`）
   - 在 `DIRECT_MEDIA_EXTS` 中补充 `.mp3`、`.m4a`、`.aac`、`.flac`、`.ogg`、`.wav`，使 `is_direct_media_url` 直接放行音频直链。
   - 新增离线单测 `direct_media_url_accepts_audio_extensions`。

2. **纯音频源标识补全**
   - 在以下 4 个插件的 `impl CspSite` 中补充 `fn is_audio_only(&self) -> bool { true }`：
     - `rust/sourin_core/src/csp/qingting_fm.rs`
     - `rust/sourin_core/src/csp/djuu.rs`
     - `rust/sourin_core/src/csp/ting_bokan.rs`
     - `rust/sourin_core/src/csp/ting_jinxia.rs`
   - 各插件新增离线单测 `site_is_marked_audio_only`。

3. **`YunDuo` 解码身份透传与停用线路提示映射**（`rust/sourin_core/src/csp/yun_duo.rs`、`rust/sourin_core/src/csp/yun_duo_decode.rs`）
   - `ExtCfg` 增加 `finger`、`aid`、`sk` 字段，优先读取 `ext` 配置，缺省时回退到 `yun_duo_decode` 内置默认常量。
   - `yun_duo_decode` 提供 `DecodeClientCfg` 与 `request_with_cfg` / `request_at_with_cfg`，由 `YunDuo::decode` 传入当前站点 `ext` 的身份参数。
   - `yun_duo_decode::response` 识别上游「线路暂时停用」提示，映射为「当前线路暂时停用，请切换其他线路」。
   - 新增离线单测 `cfg_overrides_decode_identity_and_changes_protobuf_signature` 与 `decode_response_maps_temporarily_disabled_line_message`。

## 关联笔记

- [CSP 诚实契约](../feature/2026-10-26-csp-honest-contract.md)
- [CSP 剧集直链播放修复](./2026-10-30-csp-episode-url-direct-play.md)
- [CSP 源线路与选中剧集修复](./2026-11-16-csp-source-lines-and-selected-episodes.md)

## 验证

使用 `CARGO_TARGET_DIR=.workspace/windows-csp-20261211/audit-cargo-target` 执行离线单测全部通过：

- `cargo test --manifest-path rust/sourin_core/Cargo.toml --locked --lib csp::app_ys_v2`
- `cargo test --manifest-path rust/sourin_core/Cargo.toml --locked --lib csp::qingting_fm`
- `cargo test --manifest-path rust/sourin_core/Cargo.toml --locked --lib csp::djuu`
- `cargo test --manifest-path rust/sourin_core/Cargo.toml --locked --lib csp::ting_bokan`
- `cargo test --manifest-path rust/sourin_core/Cargo.toml --locked --lib csp::ting_jinxia`
- `cargo test --manifest-path rust/sourin_core/Cargo.toml --locked --lib csp::yun_duo`
