# Agent Note: 宿主原始 HTTP 超时控制与开放插件市场默认展示缓存

Status: implemented

Related: [多仓库插件市场聚合与更新](2026-12-20-multi-repo-plugin-marketplace-and-updates.md), [补齐 JS 插件宿主通用 HTTP/编解码原语与插件类型透传](2026-12-20-js-plugin-host-raw-http-util-and-source-type.md)

## Problem

1. 部分外部插件在轮询长连接接口时，服务器在无状态变化期间会长时间挂起连接。宿主 `host.http.raw` 先前不支持按请求配置超时时间，也未区分超时与其他网络异常，导致插件难以将正常的长轮询等待识别为待机状态。
2. 插件市场在用户尚未手动添加任何仓库源时，默认呈现空白提示并要求用户先切换到搜索页签检索，不符合「打开即展示可用公开插件、顶部搜索框默认仅作即时筛选」的使用预期，且缺少跨会话磁盘缓存与上游限流静默降级机制。

## Decision

1. 在 `rust/sourin_core/src/plugins/mod.rs` 的 `host.http.raw` 中新增可选 `timeoutMs`（范围 100ms..=120000ms），并在返回结构中新增 `timeout` 布尔字段，仅作为纯通用 HTTP 传输原语，不包含任何站点或协议逻辑；同步更新 `docs/PLUGINS.md`。
2. 在 `rust/sourin_core/src/plugins/registry_store.rs` 与 `github.rs` 中为插件市场索引增加本地磁盘缓存（`plugin-marketplace-cache.json`，仅存公开索引，不存凭据）与基于公开标签 `topic:sourin-plugin is:public` 的社区自动发现聚合：
   - 与用户已添加（含已停用）市场源按规范化来源与链接去重，尊重用户启停选择；
   - 社区发现遇到离线或限流（403/429）时静默回退至磁盘缓存，不向界面暴露技术性错误。
3. 在 `lib/core/sourin_api.dart` 与 `lib/ui/widgets/github_plugin_install_dialog.dart` 中将默认页签升级为「全部插件」，打开市场即自动加载并展示已添加市场源与社区公开插件，顶部输入框默认实时筛选当前插件列表，同时保留直接粘贴仓库/链接预览与次级 GitHub 仓库搜索入口。

## Alternatives considered

- 在主仓硬编码预设插件仓库列表：违反主仓纯通用与零硬编码外部仓库原则，且无法随社区生态自然扩展，故采用公开标签发现与本地缓存替代。
- 仅延长或缩短全局 HTTP 客户端默认超时：会影响常规高延迟接口且仍无法让插件区分正常长轮询超时与连接故障，故采用按请求可选 `timeoutMs` + 结构化 `timeout` 字段。

## Consequences

- 外部长轮询插件可通过 `timeoutMs` 精确控制单次等待窗口并可靠区分等待超时与真实网络失败。
- 用户无需手工配置仓库即可在插件市场首屏看到公开社区插件与已添加源插件，并通过搜索框即时筛选；再次打开优先复用本地缓存，上游限流时平稳降级。
