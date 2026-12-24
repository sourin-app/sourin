# 文档地图

> 适用于 `dev/next`（2026-12-22 核对）。根 [README.md](../README.md) 提供项目介绍、核心能力与快速开始；详细技术说明与操作规范集中在本目录。

---

## 按角色速查

| 你想做什么 | 先读 | 再读 |
|---|---|---|
| 首次接触代码库（人 / Agent） | [AGENTS.md](AGENTS.md) | [BUILD.md](BUILD.md) → [ARCHITECTURE.md](ARCHITECTURE.md) |
| 修改代码或提交变更 | [AGENTS.md](AGENTS.md) | [CONTRIBUTING.md](../CONTRIBUTING.md) |
| 配置源、直播或接入开放/私有市场 | [TVBOX-PAN-STATUS.md](TVBOX-PAN-STATUS.md) | [PLUGINS.md](PLUGINS.md) → [CONFIG.md](CONFIG.md) |
| 编写 JS 插件或搭建社区/私有索引仓 | [PLUGINS.md](PLUGINS.md) | [CONFIG.md](CONFIG.md) |
| 自定义配色主题 | [THEMES.md](THEMES.md) | [CONFIG.md](CONFIG.md) |
| 发版、跨平台构建与排障 | [BUILD.md](BUILD.md) | [RUNBOOK.md](RUNBOOK.md) → [DATA-DIR.md](DATA-DIR.md) |

---

## 文档目录

### 开发与规范

| 文档 | 内容 |
|---|---|
| [AGENTS.md](AGENTS.md) | 开发环境、全仓硬约束、安全边界与测试纪律 |
| [CONTRIBUTING.md](../CONTRIBUTING.md) | 提交规范、评审纪律与合并要求 |
| [.agents/notes/](../.agents/notes/) | 架构与功能决策记录（Why / 备选方案 / 影响范围） |

### 架构、构建与测试

| 文档 | 内容 |
|---|---|
| [ARCHITECTURE.md](ARCHITECTURE.md) | Flutter + Rust 双层架构、FFI 契约与公私索引隔离设计 |
| [BUILD.md](BUILD.md) | Windows / macOS / Android 源码构建、交叉编译与 CI 说明 |
| [PLATFORMS.md](PLATFORMS.md) | 各平台适配差异、macOS 权限与 Android TV 适配 |
| [TESTING.md](TESTING.md) | Rust / Flutter 测试命令、门禁与验收要求 |
| [RUNBOOK.md](RUNBOOK.md) | 发版、本地隔离调试与排障步骤 |
| [PROJECT-STRUCTURE.md](PROJECT-STRUCTURE.md) | 仓库目录结构与模块分布 |

### 功能、扩展与配置

| 文档 | 内容 |
|---|---|
| [TVBOX-PAN-STATUS.md](TVBOX-PAN-STATUS.md) | 内容源接入方式、TVBox 协议兼容边界与安全隔离说明 |
| [PLUGINS.md](PLUGINS.md) | QuickJS 插件开发、统一索引清单（`sourin-index.json`）与私有源接入 |
| [CONFIG.md](CONFIG.md) | 界面偏好（`ui-prefs.json`）、构建期注入与环境变量 |
| [DATA-DIR.md](DATA-DIR.md) | 数据目录文件清单、开发隔离目录与备份恢复 |
| [THEMES.md](THEMES.md) | 自定义主题包规范 |
| [FAQ.md](FAQ.md) | 常见问题解答 |

### 交互契约与历史留档

| 文档 | 内容 |
|---|---|
| [PLAYER-CONTRACT.md](../PLAYER-CONTRACT.md) | 播放页交互与状态契约 |
| [INTERACTION-CONTRACT.md](../INTERACTION-CONTRACT.md) | 全应用交互契约 |
| [notes/](notes/) | 阶段性开发记录与历史验收留档（只读） |

---

## 文档维护纪律

1. **以当前代码为准**：只记录代码无法直接表达的设计原因、边界约束、非显然步骤与验收口径；功能变更须同步更新文档。
2. **标注核对日期与适用分支**：避免过时说明长期残留误导开发者。
3. **不写入个人本机信息**：仅在单台机器成立的绝对路径或个人凭据不入库。
4. **零站名与零凭据红线**：公开文档严禁出现具体第三方视频网站名称、商业网盘品牌私有协议或真实凭据，提交前须通过 `test/t98_no_site_names_test.dart`。
