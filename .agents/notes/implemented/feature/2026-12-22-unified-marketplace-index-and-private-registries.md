# Agent Note: 统一生态索引清单与私有市场源隔离通道

Status: implemented

Related: extends [../bug-fix/2026-12-22-detail-best-line-aggregate-groups-and-switch-quality.md](../bug-fix/2026-12-22-detail-best-line-aggregate-groups-and-switch-quality.md).

## Problem

1. 既有开放市场仅识别 `plugins.json`，只能索引 JS 插件，与聚合点播订阅源、直播订阅源割裂；且解析 `plugins.json` 为整表一票否决，清单中单条路径或字段错误就会导致整仓不可用。
2. 公开社区发现未排除归档仓库与 Fork 仓库、未复用搜索结果里的 `default_branch` 或已配 GitHub Token，也缺乏 `ETag` 条件刷新与带 `sha256` 完整性校验的加速通道，导致国内无代理环境加载困难且易触达匿名限流。
3. 维护者自用的私有源与私有插件不适合公开托管，但此前市场源只支持匿名公开仓库，无法安全接入 GitHub Private Repo（只读 PAT）、自定义 Bearer HTTPS 或 WebDAV 目录，也缺少私密凭据与公开加速镜像的物理隔离护栏。

## Decision

1. **统一静态清单协议与单条容错**：在 `rust/sourin_core/src/plugins/github.rs` 实现 `sourin-index.json` v2 统一清单解析（向下兼容 `plugins.json`），支持 `plugins`、`sources`、`lives` 与多仓导航 `registries`；所有资源路径限定在清单同源相对路径内，解析改为条目级容错并输出 `warnings`。
2. **完整性校验与公开多通道加速**：下载阶段新增 `download_with_options`，强制校验可选 `sha256`（若加速镜像或 CDN 返回篡改内容则拦截并自动回退至直连 raw / GitHub Contents API）；公开市场源支持可选用户自定义 HTTPS 加速前缀、`jsDelivr` 分支回退、`ETag / If-None-Match` (`304`) 缓存以及 `archived:false fork:false is:public` 社区搜索去噪与 `default_branch` / Token 复用，社区发现禁止递归扫目录。
3. **私有索引源与 Keyring 物理隔离**：在 `credential_namespace.rs` 新增 `CredentialRole::PluginRegistry` 及 `plugins/registry_auth.rs`，按 `registry_id` 独立在系统钥匙串存取 `github_pat` / `bearer_header` / `webdav_basic` 凭据（明文 JSON 零密钥）；私有市场源禁用一切公开镜像与 CDN，其中 GitHub Private Repo 强制只走 `api.github.com/repos/.../contents`；通过私有市场源导入的直播源落盘至 `data_dir/private-lives/` 供本地读取；移除私有源时同步清除钥匙串凭据与磁盘缓存；`diagnostic_summary` 不暴露私有仓库路径。
4. **Flutter 统一生态市场界面**：扩展 `lib/core/sourin_api.dart` 与 `lib/ui/widgets/github_plugin_install_dialog.dart`，在插件市场内支持切换浏览插件、聚合源（支持按 `requiresPlugins` / `requiresCsp` 弹窗一键联动安装缺失插件）、直播源与推荐分仓，并提供「添加私有源」与「公开加速镜像」配置入口。

## Alternatives considered

1. **将私有密钥拼在清单 URL 查询参数中**：拒绝；URL 容易进入日志、剪贴板与备份，保持 `is_secret_query_key` 拦截规则不变。
2. **使用 GitHub Secret Gist 或无 Topic 公开仓伪私密托管**：拒绝；链接一旦泄露无法吊销权限，缺乏真正的鉴权与审计边界。
3. **允许私有源复用全局公开加速镜像**：拒绝；第三方镜像会接触到私有 `Authorization` 头，必须物理禁止私有源经过任何加速镜像。

## Consequences

- 既有 `plugins.json` 仓库与同 ID 跨源归属锁定行为完全保持兼容。
- 公开生态仓库一份 `sourin-index.json` 即可同时分发插件、聚合源、直播源与多仓索引，且普通用户可安全开启加速镜像并由 `sha256` 兜底防篡改。
- 私有市场源凭据不进入明文配置或诊断摘要；私有源导入的直播列表缓存在本地 `private-lives/`，需更新时在市场重新导入即可刷新。
- 「GitHub 源发现」页新增「打开统一生态市场（含私有源）」直达入口，将存量 TVBox 盲扫探索与新版统一清单市场清晰分层。
