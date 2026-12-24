<div align="center">

<img src="assets/logos/01-orbit.png" width="112" alt="源影 Sourin Logo" />

# 源影（Sourin）

**开源、可扩展的跨平台本地与聚合视频播放器**

[![构建](https://github.com/sourin-app/sourin/actions/workflows/build.yml/badge.svg)](https://github.com/sourin-app/sourin/actions/workflows/build.yml)
[![许可证](https://img.shields.io/badge/license-AGPL--3.0-blue.svg)](LICENSE)
[![Flutter](https://img.shields.io/badge/Flutter-3.47.5-02569B.svg)](https://flutter.dev)
[![Rust](https://img.shields.io/badge/Rust-1.85%2B-000000.svg)](https://www.rust-lang.org)

Windows · macOS · Android · Android TV

</div>

---

## 项目简介

**源影（Sourin）** 是一款完全由用户自主配置内容来源的跨平台视频播放器，将本机视频目录、个人媒体库、直播播放列表、开放社区插件与自定义订阅聚合到统一界面中，提供跨源搜索、智能选线、播放、弹幕、下载与多端同步能力。

- **壳与内容彻底分离**：主程序不内置任何具体第三方影视站点、商业网盘私有协议或默认公网解析服务，所有内容源均由用户自行添加与管理。
- **Flutter + Rust 原生双层架构**：界面使用 Flutter 绘制，播放内核基于 **libmpv（media_kit）** 原生硬件解码；核心业务（插件沙箱、流代理、HLS 缓存、SQLite 存储、云同步、网络鉴权）全部在 Rust 中实现，经 **Dart FFI** 直接调用。
- **公私隔离的生态索引**：既支持社区公开的 GitHub 仓库索引（`sourin-index.json` / `plugins.json`），也支持维护者自用的私有索引源（GitHub 私有仓库只读 PAT、自建 HTTPS 口令、WebDAV 目录），两者物理隔离。

---

## 核心功能

### 1. 开放生态与私密索引市场
- **统一清单协议（`sourin-index.json` v2，兼容 `plugins.json`）**：单个仓库即可同时索引 JS 插件、聚合点播订阅、直播列表与推荐子仓（多仓导航）；解析支持单条容错，单条写错不影响整仓读取。
- **公开社区发现与加速防篡改**：支持按 `topic:sourin-repo` / `topic:sourin-plugin` 发现活跃公开仓（自动过滤归档与 Fork 仓库），支持 `ETag` 条件刷新、可选 HTTPS 加速镜像与 `jsDelivr` 回退，并以 `sha256` 校验确保脚本与订阅不被篡改。
- **源与插件一键联动**：导入聚合订阅源时，若检测到 `requiresPlugins` / `requiresCsp` 依赖缺失且市场中存在对应插件，可一键安装配套插件并完成订阅导入。
- **私有索引通道**：支持接入 **GitHub Private Repo（单仓只读 PAT）**、**自建 HTTPS + Bearer 口令**、**WebDAV 目录**；凭据按来源独立存入系统钥匙串（不落明文配置），严禁私有流量经过任何公开加速镜像。

### 2. 内容聚合与源管理
- **清晰分组管理**：「设置 → 源」按 **网盘 → 需要登录 → 免登录源 → 各聚合订阅源（每条订阅独立分组并在内部二次拆分）** 有序展示，支持独立开关、测速、自定义排序与编辑；示例源仅可查看不可启用。
- **TVBox 通用订阅兼容**：支持导入地址或粘贴 JSON，按通用 CMS、XBPQ 规则、通用 App 协议、WebDAV 与 AList 路由解析，不执行外部 JAR；遇到未内置的 `@csp` 能力可委派给用户已安装的 JS 插件处理。
- **QuickJS 插件沙箱**：单文件 JS 插件独立上下文执行，支持 24 MiB 堆上限与墙钟时间熔断、声明式配置与登录、版本归档与一键回滚。
- **个人媒体库、直播与本机文件**：支持 Emby、WebDAV、AList、M3U/TXT 直播频道表（含分组、EPG 与方向键切台）、本机目录浏览与直链推送播放。
- **跨源搜索与高画质换源**：并发搜索已启用源并实时聚合结果；播放页与详情页支持按清晰度实测自动择优线路，换源时自动迁移播放进度。

### 3. 播放、缓存与下载
- **原生解码与全格式支持**：基于 libmpv（d3d11va / VideoToolbox / MediaCodec），原生支持 HEVC / H.264 / AV1、AC3 / DTS / AAC、内封与外挂 ASS / SRT 字幕。
- **快启与流畅缓存**：内置本地流代理支持防盗链头改写、无后缀 HLS 自动落盘缓存、90 秒解析快启与精确续播定位。
- **弹幕与字幕**：支持外挂弹幕、自定义弹幕服务器与弹幕样式（速度 / 透明度 / 密度 / 区域）调节，以及字幕库检索。
- **整片下载与片段缓存**：支持单集或串行批量整片合并下载，以及播放页独立上限淘汰缓存。
- **跨端交互**：支持桌面托盘、自绘/系统标题栏、窗口几何记忆、画中画、DLNA 投屏、局域网手机扫码遥控，以及一套 APK 自动适配 Android 手机、平板与 Android TV（遥控器焦点导航）。

### 4. 数据安全与云同步
- **WebDAV 双向同步**：支持坚果云、Nextcloud、群晖等标准 WebDAV 服务，将收藏、追更、观看进度与可选加密凭据在多设备间同步，并支持定期快照备份与保留份数管理。
- **本地隔离与脱敏**：凭据统一走系统钥匙串，诊断报告自动剥离私有源地址与敏感令牌。

---

## 快速开始（从源码构建）

### 环境要求
- **Flutter**：3.47.5（Dart 3.13+）
- **Rust**：1.85+（edition 2021）
- 平台工具链：Windows 需 Visual Studio 2022（C++ 桌面开发）；macOS 需 Xcode Command Line Tools；Android 需 Android SDK 与 NDK 27（详见 [docs/BUILD.md](docs/BUILD.md)）。

### 构建步骤

```bash
# 1. 克隆仓库并安装 Dart 依赖
git clone https://github.com/sourin-app/sourin.git
cd sourin
flutter pub get

# 2. 编译 Rust 核心动态库（cdylib）
cd rust/sourin_core
cargo build --release
cd ../..
```

将产物放到对应平台目录并构建正式入口（**必须带 `-t lib/shell.dart`**）：

```bash
# Windows（PowerShell）
Copy-Item rust\sourin_core\target\release\sourin_core.dll windows\
flutter build windows --release -t lib/shell.dart

# macOS（arm64）
flutter build macos --release -t lib/shell.dart

# Android（arm64，单 APK 同时适配手机 / 平板 / Android TV）
flutter build apk --release --target-platform android-arm64 -t lib/shell.dart
```

> **开发调试隔离数据**：本地调试请附加 `--dart-define=DATA_DIR_OVERRIDE=<临时目录>`，避免覆盖本机正式数据目录中的收藏、进度与源配置。完整交叉编译、CI 构建与凭据构建期注入说明见 [docs/BUILD.md](docs/BUILD.md) 与 [docs/CONFIG.md](docs/CONFIG.md)。

---

## 文档导航

完整开发与使用文档位于 **[docs/README.md](docs/README.md)**：

| 文档 | 说明 |
|---|---|
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Flutter + Rust 分层架构、FFI 契约与公私索引隔离设计 |
| [docs/TVBOX-PAN-STATUS.md](docs/TVBOX-PAN-STATUS.md) | 内容源接入方式、TVBox 协议兼容边界与安全隔离说明 |
| [docs/PLUGINS.md](docs/PLUGINS.md) | QuickJS 插件开发、统一清单 `sourin-index.json` 与私有索引接入 |
| [docs/BUILD.md](docs/BUILD.md) | Windows / macOS / Android 源码构建与 CI 流水线说明 |
| [docs/PLATFORMS.md](docs/PLATFORMS.md) | 多端适配说明、macOS 沙箱权限与 Android TV 适配 |
| [docs/CONFIG.md](docs/CONFIG.md) | 界面偏好、环境变量与构建期配置注入 |
| [docs/DATA-DIR.md](docs/DATA-DIR.md) | 数据目录结构、备份导入导出与开发目录隔离 |
| [docs/THEMES.md](docs/THEMES.md) | 自定义主题包规范 |
| [docs/TESTING.md](docs/TESTING.md) | Rust / Flutter 测试套件与质量门禁 |
| [docs/AGENTS.md](docs/AGENTS.md) | 仓库开发红线与协作约定 |
| [CONTRIBUTING.md](CONTRIBUTING.md) | 贡献流程、提交规范与评审标准 |
| [.agents/notes/](.agents/notes/) | 架构与功能演进决策记录 |

---

## 核心开源依赖致谢

- [media_kit](https://github.com/media-kit/media-kit) — 跨平台 libmpv 播放内核
- [rquickjs](https://github.com/DelSkayn/rquickjs) — Rust QuickJS 沙箱引擎
- [liquid_glass_widgets](https://pub.dev/packages/liquid_glass_widgets) — 界面质感组件支持
- [rusqlite](https://github.com/rusqlite/rusqlite) / [reqwest](https://github.com/seanmonstar/reqwest) / [axum](https://github.com/tokio-rs/axum) — 存储、网络与本地流代理基础库

---

## 免责声明

本项目**不提供、不托管、不分发任何影视或直播内容**。所有播放内容均来自用户自主选择的本地文件、个人媒体库、链接、订阅配置或外部插件。客户端不内置固定第三方内容站点的适配器、商业网盘私有协议或默认公网解析服务。

请仅访问您合法拥有权限的内容，并遵守所在地区的法律法规与相关服务条款。

---

## 许可证

本项目基于 [AGPL-3.0](LICENSE) 许可证开源。
