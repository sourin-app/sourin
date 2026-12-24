# Agent Note: 阶段 3——安全红线加固与代理/插件/跨平台闭环

Status: implemented

Related: [2026-12-24-stage2-core-cache-error-transparency-and-ui-polish.md](2026-12-24-stage2-core-cache-error-transparency-and-ui-polish.md) — follows Stage 2 core/cache governance with security hardening, proxy/health invalidation consistency, plugin isolation, and cross-platform download/archive safeguards.
Related: [../bug-fix/2026-12-24-stage1-player-danmaku-backup-hotfix.md](../bug-fix/2026-12-24-stage1-player-danmaku-backup-hotfix.md) — completes the three-stage core stabilization and security baseline prior to Stage 4 hygiene and release rebuild.

## Problem

1. **DLNA 投屏代理与流代理网络暴露面（P0-7、P0-8）**：
   - `lib/core/dlna/referer_proxy.dart` 监听 `0.0.0.0`，其 `/x/<port>/<rest>` 回环中转路由无 token 鉴权且放行任意 `1..65535` 端口；`/m/<token>/<rest>` 子路径解析允许通过绝对 URL 或协议相对路径（`//...`）切换主机并携带原流敏感请求头（`Cookie`/`Authorization`/`Referer`）；日志未脱敏原始目标 URL（P2-6）。
   - `rust/sourin_core/src/streamproxy.rs` 的 `/p/<token>/<scheme>/<host>/<path>` 允许跨源访问回环/私网地址并携带敏感头；`new_token()` 非密码学随机；`streamproxy.rs` 与 `playback_disk_cache.rs` 响应头存在通配 `Access-Control-Allow-Origin: *`。
2. **JS 插件运行时 SSRF、OOM、目录穿越与并发覆写（P0-9、P1-14、P2-5）**：
   - `plugins/mod.rs` 的 `do_http` / `do_http_full_raw` / `probe_url` 未校验公网地址与重定向目标，正文读取与 raw-deflate 解压无上限；`from_source` / `store_path` / `save_plugin_source` 未全路径强制校验 `valid_plugin_id`。
   - `store_write_atomic` 共享固定 `.tmp` 易并发撞名；`registry_store.rs` 市场缓存无锁读写；热重载路径缺少 `check_js_epoch_locked` 与原子写；本地预检仍执行插件顶层代码；`load_plugins` 底层未跳过历史 `demo.js`。
3. **更新包路径穿越与凭据明文落盘/Android 备份泄露（P0-10、P0-11）**：
   - 更新模块未校验 `asset.name` 为纯 basename 及目录边界；覆盖落盘采用先删后改名。
   - `UiPrefs` 弹幕密钥/令牌/代理地址明文落盘 `ui-prefs.json` 且 Android 备份/换机规则仅排除 `keyring-default.xml`。
4. **局域网遥控鉴权与限流缺失、代理健康/缓存/路由不一致与恢复失败无清理闭环（P1-11、P1-12、P1-15、P1-17、P1-18、P2-5、P2-6）**：
   - 遥控 6 位 PIN 使用弱时钟随机且无按 IP 失败锁定，多个 `/api/*` 读写接口未强制 PIN 鉴权。
   - `health_config.rs` 计算 `configTag` 未混入代理策略，且 `source_health.dart` 清理忽略非空 `configTag` 的 TVBox/CSP 源；切换代理未清理豆瓣、App99 握手及插件市场缓存；`JsCspAdapter` 未将子源 ID 透传给代理路由。
   - `restore-failures.json` 缺少删除持久化失效源的底层命令与 UI 清理按钮；缺配 CSP 源恢复时未校验 `validate_config`。
   - `backup.rs` 与 `archive.dart` 解压缺少 Zip Bomb 限额；Windows 保留文件名与超长扩展名截断越界；`hls_download.dart` 用 Latin-1 解码 m3u8；`fm_net_request.dart` 自动跟随重定向绕过主机校验；`ffi.dart` 与 `proxy_download.rs` 存在未脱敏诊断输出与弱票据随机性。

## Decision

1. **DLNA 与 `streamproxy` 安全边界加固**：
   - `referer_proxy.dart` / `dlna_http.dart` 升级为 `/x/<128bit-token>/<whitelisted-port>/<rest>`，新增同源相对路径解析、最多 5 跳手动重定向跨源剥头及日志 URL 脱敏；同步更新 `test/t69_dlna_test.dart`。
   - `streamproxy.rs` / `playback_disk_cache.rs` 全面移除通配 `ACAO: *`（仅对可信回环/Tauri Origin 回显 `ACAO` + `Vary: Origin`），`new_token()` 与 `proxy_download.rs` 票据改用 `ring::rand::SystemRandom`（128-bit hex）；`/p/` 对跨源目标阻断回环/私网/DNS Rebinding 并剥离 `Cookie`/`Authorization`/`Proxy-Authorization`。
2. **JS 插件运行时、存储并发与 CSP 子源代理**：
   - `plugins/mod.rs` 增加 `validate_plugin_http_url`、`send_with_ssrf_redirects`、流式读取上限（文本 8 MiB / 二进制 16 MiB）与 `decompress_limited`，全路径强制 `valid_plugin_id`，`store_write_atomic` 改为唯一临时名，`load_plugins` 跳过历史 `demo.js`。
   - `plugins/csp_adapter.rs` 向派生实例注入子源代理 ID；`plugins/registry_store.rs` 为市场缓存读写加互斥锁、原子写并导出 `clear_marketplace_cache`；`local_plugin_dev.rs` 与 `commands_provider.rs` 补齐 `check_js_epoch_locked`、原子写与无副作用 `validate_source_syntax`。
3. **更新路径安全、安全凭据存储与 Android 备份排除**：
   - `app_update/*` 增加 `isValidReleaseAssetName`、`resolveUpdateAssetPath`、`validateInstallFile` 与 `.bak` 可回滚替换。
   - Rust `ffi.rs` 暴露 `ui.` 白名单前缀的 `secret_get` / `secret_set` / `secret_delete`（复用既有安全钥匙串存储）；`ui_prefs.dart` / `sourin_api.dart` / `shell.dart` 接入 `UiSecretBackend` 并实现启动无感迁移抹除明文；Android `backup_rules.xml` 与 `data_extraction_rules.xml` 补充排除含凭据的本地配置与插件数据目录。
4. **遥控鉴权、代理健康/缓存联动、`restore-failures` 闭环与跨平台防御**：
   - `remote/mod.rs` / `remote/server.rs` / `remote/page.html` 改用 CSPRNG 6 位 PIN、按 IP 5 次失败锁定 5 分钟（429），并对除 `/` 与 `/api/info` 外的接口统一强制 `X-Sourin-Pin` / query / body 鉴权。
   - `health_config.rs` / `ffi.rs` / `source_health.dart` 将代理策略与 `policy_revision` 混入 `configTag` 并在切换代理时清理含非空 `configTag` 的健康记录；`commands_backup.rs` 联动清理播放、豆瓣（`clear_douban_cache`）、App99 握手（`clear_handshake_cache` + `policy_revision` 绑定）与市场缓存。
   - `persist.rs` / `ffi.rs` / `sourin_api.dart` / `tvbox_source_panel.dart` 打通 `clear_restore_failures` 命令与「一键清理不可用源 / 逐条移除」UI 闭环；`state.rs` 启动恢复校验 `validate_config`。
   - `backup.rs` 与 `archive.dart` 加入 Zip Bomb 条目/单文件/总量上限与路径穿越校验；`subtitle_store.dart` / `clip_download.dart` / `hls_download.dart` 加固 Windows 保留名、安全截断、`.bak` 原子替换与 m3u8 UTF-8 解码；`fm_net_request.dart` 改为手动逐跳重定向校验；`ffi.dart` 脱敏调试诊断输出。

## Alternatives considered

1. **DLNA `/x/` 路由仅限制端口范围而不引入随机 token**：无法阻断局域网其他设备直接探测已开放的内部回环端口，因此采用 128-bit CSPRNG token + 已注册端口白名单双重约束。
2. **在 `UiPrefs` 全面改为异步 getter 以直连系统钥匙串**：会大面积破坏现有同步 UI 读取与几十份既有单元测试，因此保留同步内存镜像，仅在持久化层过滤敏感键并通过 `UiSecretBackend` 异步读写与启动无感迁移。
3. **直接阻断 Rust `#[cfg(test)]` 下全部回环地址**：会破坏大量本地 mock 单元测试，因此生产编译恒定拦截回环/私网，仅在 `#[cfg(test)]` 中通过 `tokio::task_local!` 提供可切换的严格 SSRF 模式测试。

## Consequences

- **正面收益**：DLNA 投屏代理、本地流代理、JS 插件运行时、应用更新、局域网遥控、压缩包解压与跨平台下载均达到公开发布安全基线；代理切换后健康状态、豆瓣/App99/市场缓存与 CSP 子源代理路由彻底一致；`restore-failures` 具备前后端清理闭环。
- **边界与注意**：`t69_dlna_test.dart` 已同步更新为带 token 的 `/x/` 契约；Android 备份/换机排除规则覆盖敏感配置文件与 `plugins/.data`；跨层真核心 `secret_*` 与 `clear_restore_failures` 将随阶段 4 后的离线重编重签一并实机验收。

## Verification

- Rust 受影响模块 408 项单元测试：`cargo test --offline --lib`（含 `streamproxy`、`remote`、`health_config`、`csp::douban`、`csp::app99`、`backup`、`persist`、`state`、`proxy_download`、`plugins`、`plugins::csp_adapter`、`plugins::registry_store`、`local_plugin_dev`、`commands_provider`、`ffi`）**403 passed, 0 failed, 5 ignored**。
- Flutter 阶段 3 新增与关联回归套件：`test/t20261224_stage3_dart_security_and_crossplatform_test.dart`、`test/t20261224_stage3_secrets_health_and_restore_ui_test.dart`、`test/t69_dlna_test.dart` 及 25 套既有更新/下载/字幕/健康/恢复单测全部通过；改动文件 `flutter analyze --no-pub` 0 新增告警。
- 干净快照 `test/t98_no_site_names_test.dart` 全仓零违禁词通过，暂存区三道决策笔记门禁（`notes-gate`、`notes-coverage`、`notes-supersession`）全部通过。
