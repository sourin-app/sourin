# Agent Note: v1.4.0-rc.6 播放体验、网盘登录/品牌图标升级与 Windows CI 门禁修复

Status: implemented

Independent: 本篇汇总 v1.4.0-rc.6 周期内新增的网盘能力、品牌图标更新、Windows MSVC 14.52+ 构建兼容以及历史决策笔记门禁合规化，不取代既有单点修复笔记。

## Problem

1. v1.4.0-rc.6 周期内落地了多项独立改动（天翼云盘 189 四步扫码登录、123 云盘弹窗登录与自适应轮询、OAuth2 `refresh_token` 保活与 115 扫码长轮询超时收敛、多网盘分享拆行与剧集公共目录前缀剥离、网盘品牌图标与默认聚合流 logo 更新、详情页并行探测与诊断日志增强），需要一篇合规的周期决策笔记沉淀改动边界。
2. Windows CI 升级至 MSVC 14.52+ 后，`flutter_inappwebview_windows_plugin` 头文件引入的 `<experimental/coroutine>` 触发编译错误 `STL1011`，阻断 Windows Release 构建。
3. `.agents/notes/` 下存在 2026-11-21~25 的 13 篇历史笔记包含指向本机绝对路径（`D:/WishProject/daidai_scripts/...`）的 Markdown 链接，以及 2026-11-25~12-10 的 94 篇历史笔记缺少标准首行 `# Agent Note: <title>`、第 3 行状态声明或 `## Problem` / `## Decision` / `## Consequences` / `## Alternatives considered` 必需节，导致 CI 决策笔记门禁（`node .agents/notes-scripts/notes-gate.mjs`）失败。

## Decision

1. **Windows MSVC 兼容**：在 `windows/CMakeLists.txt` 中针对 `flutter_inappwebview_windows_plugin` 目标添加私有编译宏 `_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS`，在不修改第三方插件源码的前提下解除 MSVC 14.52+ 的 `STL1011` 编译阻断。
2. **历史笔记合规修复**：
   - 将 13 篇历史笔记中不存在于仓库内的本地绝对路径 Markdown 链接（形如指向 `D:/...` 的链接语法）转为反引号代码文本，保留原始路径与上下文信息，通过 `verify-agent-note-tree.ts` 链接校验。
   - 批量规范化 94 篇历史笔记的头部（`# Agent Note: <title>` 与 `Status: implemented` / `Status: proposed`）及缺失的必需小节，完整保留原有正文、状态补充说明和外部路径信息，不修改 `archived/` 封印记录与 `.agents/notes-scripts/` 门禁脚本。
3. **周期功能与界面沉淀**：记录本轮网盘接入（天翼 189 扫码、123 弹窗与轮询、OAuth2 保活、115 超时、多网盘拆行与剧集标题清理、网盘品牌图标）、默认品牌 logo 更新与详情页并发探测/诊断增强的合并交付状态。

## Consequences

- `AGENT_NOTE_ARCHIVE_BASE_REF=$(git rev-parse main) node .agents/notes-scripts/notes-gate.mjs`、`node .agents/notes-scripts/notes-selftest.mjs` 与 `npx --yes tsx .agents/notes-scripts/check-note-anchors.ts` 全部通过。
- Windows CI 在 MSVC 14.52+ 工具链下可正常编译 `flutter_inappwebview_windows_plugin`，待上游插件迁移至标准 `<coroutine>` 后可移除该私有宏。
- 所有历史笔记原始内容完整保留，未触碰 `archived/` 封印文件与门禁校验规则。

## Alternatives considered

- 在 `.agents/notes-scripts/` 中放宽历史笔记校验规则或为旧日期追加豁免：会降低门禁约束力并违背“不修改门禁脚本”的原则，因此改为直接规范化历史笔记本身。
- 直接 fork 或修改 `flutter_inappwebview_windows` 插件源码替换 `<experimental/coroutine>`：维护成本高且升级插件易冲突；通过 `windows/CMakeLists.txt` 按 target 注入私有宏更聚焦且可逆。
