# Agent Note: 修复夸克 4K 片源原画 UA、token 回退重试与清晰度映射排序

Status: implemented

## Problem

相关笔记：[2026-11-04-quark-selected-file-video-api-fallback.md](2026-11-04-quark-selected-file-video-api-fallback.md)。

在夸克网盘播放 4K 片源时，存在三处根因导致无法获取原画直链或最高仅能播放 720P/低清转码流：
1. `PanDrive` 对夸克 `acquire_dl_token`、`file/download`、`file/v2/play` 及返回给播放器的 `CspPlay.headers` 均携带纯浏览器 UA（`UA` / `PAN_UA`），夸克接口与 CDN 会据此触发 `code=23018` 或拒绝高码率流；同时 `file/download` 在附带 `download_token` 失败时未做纯 `fids` 回退重试，直接落入 `video_play`。
2. `video_play` 将 `resolution == "normal"` 误映射为 `"原画"` 并赋予最高优先级（rank 0），而夸克协议中 `normal` 实际对应标清档位，导致即使存在 `4k`/`2k`/`super`/`high`，默认仍优先选择 `normal`；同时在 `file/download` 成功合并 `video_play` 档位时，`normal` 因同名 `"原画"` 被误去重。
3. `video_play` 请求的 `supports` 未包含 `fmp4_av` 与 `dolby_vision`，且仅放行 `trans_status == "success"`，漏掉了 `trans_status == "raw"` 的原画直出流，排序亦未考虑 `video_info.height` 实测分辨率高度。

## Decision

1. 在 `rust/sourin_core/src/csp/pan_drive.rs` 新增夸克桌面客户端 UA 常量 `QUARK_CLIENT_UA`（`quark-cloud-drive/2.5.56`）与 `PanDrive::effective_ua(&self)`：`PanKind::Quark` 统一在 `acquire_dl_token`、`file/download`、`file/v2/play` 请求头及 `CspPlay.headers` 中使用该桌面客户端 UA；`PanKind::Uc` 保持原有 `UA` / `PAN_UA` 行为不变。
2. 在 `play_with_cookie` 调用 `file/download` 时，若 `download_token` 返回 `Some(token)`，请求体携带 `{"fids": [&fid], "token": token, "speedup_session": ""}`；当带 `token` 的请求返回非 2xx 或非 0 业务码且不属于登录失效（`31001`/登录提示）或文件不存在（`21001`）时，先回退重试一次不带 `token` 的 `{"fids": [&fid]}` 请求，仅在最终仍返回 `code == 23018` 时回退 `video_play`，并在 `applog::write_file_log("PAN", ...)` 记录脱敏诊断日志。
3. 在 `video_play` 中将 `supports` 更新为 `"fmp4,fmp4_av,m3u8,dolby_vision"`，放行 `trans_status == "raw"` 与 `"success"`（仍校验 `accessable == true` 与 HTTPS URL）：`raw` 映射为 `"原画"` 且排第 0 位；其余映射为 `4k -> "4K"`、`2k -> "2K"`、`super -> "超清"`、`high -> "高清"`、`normal -> "标清"`、`low -> "流畅"`；排序按 `!is_raw`、`Reverse(effective_height)`（优先取 `video_info.height > 0`，缺失时按档位默认高度 2160/1440/1080/720/480/360 回退）、语义等级 rank 及 `default_resolution` 升序排列，并写入脱敏档位摘要日志。
4. 更新 `pan_drive_video_tests.rs` 与 `pan_episode_proxy_tests.rs`，修正原先将 `normal` 视为 `"原画"` 的断言，并补齐桌面 UA、`token` 回退重试、`raw` 与 `height` 排序、原画与转码档位合并单测。

## Alternatives considered

- 直接修改全局 `client_builder()` 的默认 UA：会影响共用 `PanDrive` 的 UC 网盘与既有代理测试契约，因此通过 `effective_ua()` 按 `PanKind` 精确分流。
- 仅按 `video_info.height` 数值降序排序：当响应中部分高档位（如 `4k`）省略 `height` 字段而低档位携带 `height=720` 时会出现排序倒挂，因此引入按档位回退的 `effective_height` 保证单调性。

## Consequences

- 夸克 `file/download`、`acquire_dl_token`、`file/v2/play` 及播放器请求头统一携带桌面客户端 UA，`token` 异常时可平滑回退纯 `fids` 获取原画直链，降低误触 `23018` 降级的概率。
- `video_play` 支持 `raw` 原画直出流，修正 `normal` 标签为 `"标清"`，在原画直链合并与 `23018` 回退路径下均优先选择最高清晰度且不误丢 `normal` 档位；UC 网盘现有协议与测试保持不变。
- `pan_drive` 与 `pan_episode` 单元测试及 notes 门禁全部通过。
