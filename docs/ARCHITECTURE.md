# 架构设计

> 适用于 `dev/next`（2026-12-22 核对）。文档导航见 [docs/README.md](README.md)。

---

## 整体分层

源影采用 **Flutter UI + Rust 原生业务核心** 的双层架构，两侧通过 **Dart FFI（C ABI）** 直接调用，无需额外进程或 HTTP IPC 往返。

```text
┌────────────────────────────────────────────────────────────────────┐
│  Flutter 界面层 (Dart)                     lib/                     │
│  ┌──────────────────────────────────────────────────────────────┐  │
│  │  shell.dart              产品入口 / 桌面标题栏 / 导航壳       │  │
│  │  ui/player_page.dart     播放页（控制条 / 弹幕 / 字幕 / 换源）│  │
│  │  ui/detail_page.dart     详情页（线路清晰度 / 选集 / 下载）   │  │
│  │  ui/live_page.dart       直播页（分组频道 / EPG / 内嵌播放）  │  │
│  │  ui/settings/            设置（源管理 / 生态市场 / 同步 / 代理）│
│  │  core/                   FFI 封装、SourinApi、偏好与缓存状态  │  │
│  └──────────────────────────────────────────────────────────────┘  │
└───────────────────────────────┬────────────────────────────────────┘
                                │ dart:ffi（7 个 C ABI 导出符号）
┌───────────────────────────────▼────────────────────────────────────┐
│  Rust 业务核心 (cdylib)                    rust/sourin_core/        │
│  ┌──────────────────────────────────────────────────────────────┐  │
│  │  ffi.rs                  C ABI 命令分发入口                   │  │
│  │  registry.rs             内容源注册表与路由租约               │  │
│  │  plugins/                QuickJS 沙箱、统一清单市场、私有鉴权 │  │
│  │  tvbox.rs / csp/         通用订阅解析（CMS / XBPQ / App / …） │  │
│  │  playback.rs             详情/选集/取流缓存与线路探测         │  │
│  │  streamproxy.rs          本地流代理（头改写 / HLS 磁盘缓存）  │  │
│  │  store.rs                SQLite 持久化（收藏/追更/历史/进度） │  │
│  │  sync/                   WebDAV 双向同步与加密凭据备份        │  │
│  │  remote/                 局域网遥控与设备发现服务             │  │
│  └──────────────────────────────────────────────────────────────┘  │
└────────────────────────────────────────────────────────────────────┘
```

---

## 为什么把业务逻辑下沉到 Rust

1. **性能与资源可控**：QuickJS 插件沙箱（每次调用独立上下文、24 MiB 堆上限与墙钟熔断）、SQLite 数据库、HLS 流代理与磁盘缓存全部运行在原生侧，不阻塞 Flutter UI 渲染线程。
2. **多端同一份核心**：同一套 Rust 代码编译为 Windows `sourin_core.dll`、macOS `libsourin_core.dylib` 以及 Android `arm64-v8a / armeabi-v7a / x86_64` 的 `libsourin_core.so`，各平台行为一致。
3. **无 UI 可独立测试**：全部源解析、代理缓存、插件沙箱与安全边界都可直接用 `cargo test` 配合本地回环服务验证，无需拉起桌面或移动端界面。

---

## 生态索引与公私隔离设计

源影的扩展与订阅索引基于**同一份静态清单协议（`sourin-index.json` v2，向下兼容 `plugins.json`）**，但在传输与凭据层拆成两条物理隔离的通道：

- **公开生态通道**：面向社区共享仓库（`owner/repo`、HTTPS 清单、GitHub `topic:sourin-repo` / `topic:sourin-plugin`），支持单条容错、`ETag` 条件缓存、可选加速镜像与 `jsDelivr` 回退，并以 `sha256` 校验确保镜像无法篡改内容。
- **私有索引通道**：面向个人或小圈子自建内容，支持 GitHub Private Repo（仅限单仓 `Contents: Read-only` 的 PAT）、自建 HTTPS（Bearer Header）与 WebDAV 目录。凭据按 `registry_id` 独立存放在系统钥匙串（`CredentialRole::PluginRegistry`），明文 JSON 零密钥；私有源严禁经过任何公开加速镜像，其中 GitHub 私有仓强制仅走 `api.github.com`。

详情与边界见 [TVBOX-PAN-STATUS.md](TVBOX-PAN-STATUS.md) 与 [PLUGINS.md](PLUGINS.md)。

---

## FFI 契约

Rust 核心导出 **7 个 C ABI 符号**（见 `rust/sourin_core/src/ffi.rs`）：

```text
sourin_core_version()     返回核心版本字符串
sourin_start(json)        按 dataDir 等参数初始化核心状态
sourin_call(json)         同步执行轻量命令
sourin_call_async(json)   异步执行网络/IO/插件命令（经 spawn_blocking 隔离）
sourin_call_stream(json)  流式返回增量结果（跨源并发搜索等）
sourin_cancel_stream(id)  取消在途流式调用
sourin_free(ptr)          释放 Rust 分配的返回字符串
```

> **并发红线**：`sourin_call_async` 必须经 `spawn_blocking` 分派，不得在 Tokio worker 线程中直接 `block_on`，否则高并发下会饿死异步运行时。
