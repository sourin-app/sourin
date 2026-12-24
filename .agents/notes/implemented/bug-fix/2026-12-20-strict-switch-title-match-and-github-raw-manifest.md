# Agent Note: 换源严格同名匹配与 GitHub 插件清单直读 raw 防限流

Status: implemented

Related: [换源统一弹窗](../feature/2026-12-19-unified-source-switch-modal-and-persistent-cover-cache.md), [更新与 GitHub 插件安装](2026-12-19-update-service-ua-proxy-fix-and-github-plugin-install.md)

## Problem

1. 播放页换源与聚合详情找源沿用了搜索页的宽松包含规则，导致《凡人修仙传》换源混入《凡人修仙传剧情揭秘》等无关解说/衍生噪声。
2. `plugins/github.rs` 优先调用 GitHub REST API 查默认分支与 `plugins.json`，挂公共代理时易撞 403 匿名限流，即使 `raw.githubusercontent.com` 可直连。
3. GitHub 插件安装弹窗缺少回车查询、吞掉了具体中文错误原因且未标出本机已安装插件。

## Decision

1. 在 `lib/core/title_match.dart` 扩展非正片噪声词表（含揭秘、解密、解析、有声、听书、漫剧等），将「年番」纳入合法版本修饰词，并新增 `isExactWorkSwitchMatch` 供换源弹窗与聚合详情找源使用（剥离合法版本修饰词后要求核心片名完全一致）。
2. 在 `rust/sourin_core/src/plugins/github.rs` 优先直读 `raw.githubusercontent.com/{repo}/{branch|main|master}/plugins.json`，仅当 raw 不可用时再回退 GitHub API。
3. 在 `lib/ui/widgets/github_plugin_install_dialog.dart` 补齐回车预览、透传中文报错与本机已安装插件识别。

## Alternatives considered

- 仅靠黑名单屏蔽「揭秘」而不对换源启用严格同名匹配：仍会放行任意带原片名的衍生/杂音标题，已否决。

## Consequences

- 换源与详情找源仅保留核心片名一致的合法版本（如年番/4K/蓝光/年份），彻底滤除剧情揭秘等杂音。
- 公开仓库带 `plugins.json` 时零 GitHub API 配额消耗，挂代理不撞 403 限流。
