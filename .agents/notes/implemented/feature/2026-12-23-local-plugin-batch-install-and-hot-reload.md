# Agent Note: 本地单个/批量安装 JS 插件与本地开发目录热重载

Status: implemented

Related: extends [2026-12-23-extension-marketplace-redesign.md](2026-12-23-extension-marketplace-redesign.md), [2026-12-22-unified-marketplace-index-and-private-registries.md](2026-12-22-unified-marketplace-index-and-private-registries.md).

## Problem

1. 既有 JS 插件安装表单仅支持手工粘贴单段源码或输入远程链接，缺少从本机直接选择单个/多个 `.js` 文件或递归导入整个本地目录的入口。
2. 插件作者在本地开发调试多个 JS 插件时，每次修改源码都必须重新粘贴或手动重载，无法监听外部开发目录自动增量同步，也无法在开发阶段删除本地文件时同步清理已加载插件，同时必须避免误覆盖或误删其它作者或扩展市场安装的同名 `@id` 插件。

## Decision

1. **Rust 核心统一实现批量本地安装与开发目录递归同步**：
   - 新增 `rust/sourin_core/src/local_plugin_dev.rs`，提供 `install_local_plugin_files`、`install_local_plugin_entries`（兼容移动端无可读本地路径时由 Dart 直传文件名与源码）与 `sync_local_plugin_directory(state, directory, dev_watch, sync_deletes)`，并通过 `rust/sourin_core/src/ffi.rs` 暴露为 `install_local_plugin_files` 与 `sync_local_plugin_directory` 两个异步命令。
   - 目录扫描支持递归遍历外部目录中的 `.js` 文件，自动跳过隐藏文件/目录、符号链接及 `node_modules`/`target`/`build`/`dist`/`__pycache__`/`.git`/`.meta`/`.versions`/`.data`/`.workspace`，并禁止将应用内置 `plugins/` 目录直接作为外部同步源。
   - 保持 `demo` 只读拦截与脚本 `validate_source` 校验；单批操作内合并落盘后仅触发一次 `advance_js_epoch_locked()` + `reload_plugins_at_epoch()`，并对内容未变更文件跳过重复校验与重载。
2. **按「`@author` + `@name`」区分归属与安全同步删除**：
   - 扩展 `PluginSourceMeta`（`rust/sourin_core/src/plugins/mod.rs`）记录可选字段 `dev_watch_root`、`dev_relative_path`、`dev_author`、`dev_name`（均使用 `serde(default, skip_serializing_if = "Option::is_none")` 保持旧 JSON 向后兼容），并在 `PluginEntry` 暴露可选 `dev_watch_root`。
   - 当目标 `@id` 已安装时，按规范化 `(@author, @name)`（去首尾空白、忽略大小写）比对归属；作者或插件名不一致时记为归属冲突并跳过，防止误覆盖其它作者或扩展市场插件。
   - 在开发目录热重载开启且 `sync_deletes == true` 时，仅卸载归属当前 `dev_watch_root`、当前安装文件 `(@author, @name)` 与纳管快照一致、且源相对路径已从磁盘真实删除的插件；若文件仍在磁盘但因编辑中临时语法报错校验失败，则保留既有可用插件不误删。
3. **Flutter 侧热重载控制器、管理弹窗与壳层联动**：
   - 新增 `lib/core/local_plugin_hot_reload.dart`（`LocalPluginHotReloadService` 单例），复用既有 `UiPrefs` 持久化监听目录、启用态与同步删除开关，通过 `Directory.watch(recursive: true)` 做 350ms 防抖合并与串行尾随同步，规范化解析软链接根目录避免祖先隐藏目录误过滤；平台不支持递归监听时自动降级定时巡检。
   - 新增 `lib/ui/widgets/local_plugin_dev_dialog.dart`，集中提供单/多选 `.js` 文件安装、目录递归导入、开发目录热重载启停/恢复/立即同步/同步删除开关及冲突与失败明细展示。
   - 在 `lib/ui/widgets/plugin_edit_dialog.dart` 增加非编辑态快捷入口「从本地文件载入」与可选回调「批量本地 / 热重载」（不改变既有字段布局与测试契约）；在 `lib/ui/settings/source_manager_page.dart` 的「更多操作」新增入口并在筛选区下展示热重载活跃横幅；在 `lib/shell.dart` 启动后恢复监听并响应 `reloadRevision` 自动刷新首页、搜索、设置页及缓存。

## Alternatives considered

1. **直接监听应用内置 `plugins/` 目录**：拒绝；内置目录混合存放了扩展市场、链接安装、历史版本与 sidecar 元数据，直接开放给编辑器写入容易破坏元数据并引发误覆盖与误删除，监听外部开发目录再增量校验同步更安全。
2. **仅按 `@id` 覆盖和删除**：拒绝；不同作者或渠道可能复用相同 `@id`，按「`@author` + `@name`」校验归属并绑定 `dev_watch_root` 可防止误覆写或误删非开发目录插件。
3. **引入第三方目录监听包**：拒绝；复用 `dart:io` `Directory.watch(recursive: true)` 与既有 `file_selector` 即可零新依赖覆盖全部桌面与跨平台需求。

## Consequences

- 不新增任何 Rust crate 或 Flutter/Dart 第三方依赖；旧版 `PluginSourceMeta` 与 `PluginEntry` 序列化格式完全向后兼容。
- `rust/sourin_core/src/local_plugin_dev.rs` 单元测试覆盖单/多文件批量安装、直传条目安装、跨作者/改名冲突拦截、递归扫描忽略噪声目录、临时语法报错不误删、删除文件同步卸载以及内置目录防护；`test/local_plugin_dev_test.dart` 覆盖防抖合并、忽略目录、持久化恢复与弹窗/横幅交互。
