# Agent Note: 修复音频直链被误送 HTML 解析器卡死及 YunDuo 透传与线路提示

Status: implemented

## Problem

相关笔记：[2026-10-30-csp-episode-url-direct-play.md](2026-10-30-csp-episode-url-direct-play.md)。

多源实测巡检发现三类插件侧解析缺陷：
1. `app_ys_v2::DIRECT_MEDIA_EXTS` 缺少常见音频直链后缀（`.mp3`/`.m4a`/`.aac`/`.flac`/`.ogg`/`.wav`），且 `QingtingFM`、`Djuu`、`TingBokan`、`TingJinxia` 未声明 `is_audio_only() -> true`，导致无限电台 MP3 流或音频直链被 `CspProvider::resolve` 误送进 HTML 解析器读取响应体并超时卡死。
2. `YunDuo` 未从 `ext` 读取 `finger`/`aid`/`sk` 覆盖默认签名身份，且上游返回安全提示「线路暂时停用」时被吞为通用错误码。

## Decision

1. 在 `rust/sourin_core/src/csp/app_ys_v2.rs` 的 `DIRECT_MEDIA_EXTS` 补充 6 种音频后缀；在 `qingting_fm.rs`、`djuu.rs`、`ting_bokan.rs`、`ting_jinxia.rs` 覆写 `fn is_audio_only(&self) -> bool { true }`。
2. 在 `yun_duo.rs` 与 `yun_duo_decode.rs` 中支持 `ext` 覆盖 `finger`/`aid`/`sk`，并将上游「线路暂时停用」映射为明确中文提示「当前线路暂时停用，请切换其他线路」。

## Alternatives considered

仅在单站点拦截解析器无法保护其他音频直链；同时补齐 `DIRECT_MEDIA_EXTS` 音频后缀与站点 `is_audio_only` 可在协议层与站点层双重防护。

## Consequences

音频电台与听书直链不再触发 HTML 响应体下载超时，`YunDuo` 支持配置覆盖并能准确提示切换线路；对应 6 组模块离线单元测试全部通过。
