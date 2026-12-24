// ═══════════════════════════════════════════════════════════════════════
//  批次 5 · Provider 与插件管理（2026-09-22）
// ═══════════════════════════════════════════════════════════════════════
//
// # 这批的共同主题：**持久化**
//
// 前四批大多是「读数据 / 写数据」，这批的关键在于**改动要落盘**：
// ```text
// 停用某个源   → 必须记住（否则重启后全部恢复启用 —— 原版实测过的 bug）
// 调整源顺序   → 必须落盘
// 移除第三方源 → 必须从清单里删（否则重启后「幽灵源」复活）
// ```
// 每一处都有对应的原版注释说明踩过的坑。
//
// # ★★ 这批里有一个「静默失败」的经典案例
//
// `list_plugins` 的配置声明**必须从已注册的 Provider 拿**，
// 不能用 `load_plugins()` 的结果 —— 详见该函数上的长注释。
// 表现是「插件明明声明了配置，但设置页死活不显示『配置』按钮」，
// **而且不报任何错**。

use crate::model::{PersistedProvider, ProviderManifest};
use crate::provider::MediaProvider;
use crate::state::AppState;

/// 插件目录
fn plugins_dir(data_dir: &std::path::Path) -> std::path::PathBuf {
    crate::state::plugins_dir(data_dir)
}

/// 切换某个源的启用状态（**并落盘**）
///
/// # 为什么必须落盘（原版实测的 bug）
///
/// ```text
/// 原先只改内存 → 重启后全部恢复启用
/// ```
/// 「停用某个源」是用户**应该被记住的偏好**，不是临时开关。
/// 用户停用了 10 个不好用的源，重启后全回来 —— 那是很糟的体验。
pub fn set_enabled_persisted(
    state: &AppState,
    id: &str,
    enabled: bool,
) -> Result<bool, String> {
    let _guard = crate::source_catalog::write_lock()?;
    if id == crate::registry::DEMO_PROVIDER_ID && enabled {
        return Err(crate::registry::DEMO_READONLY_ERR.to_string());
    }
    if state.registry.get(id).is_none() {
        // 源不存在 —— 返回 false 而不是报错（前端据此提示"源已不存在"）
        return Ok(false);
    }

    let mut list = super::commands::load_disabled(&state.data_dir);
    let previous_disabled = list.clone();
    if enabled {
        list.retain(|x| x != id);
    } else if !list.iter().any(|x| x == id) {
        list.push(id.to_string());
    }
    super::commands::save_disabled(&state.data_dir, &list)?;
    if state.registry.get(id).is_some_and(|p| p.manifest().kind == "tvbox") {
        let mut aggregate = crate::tvbox_aggregate::load(&state.data_dir);
        if aggregate.site_selection_explicit || !aggregate.enabled_site_ids.is_empty() {
            aggregate.enabled_site_ids.retain(|p| p != id);
            if enabled { aggregate.enabled_site_ids.push(id.to_owned()); }
            if let Err(error) = crate::tvbox_aggregate::save(&state.data_dir, &aggregate) {
                super::commands::save_disabled(&state.data_dir, &previous_disabled)?;
                return Err(error);
            }
        }
    }
    state.registry.set_enabled(id, enabled);
    if state.registry.get(id).is_some_and(|p| p.as_js_plugin().is_some()) {
        crate::tvbox::refresh_csp_adapters(state)?;
    }
    Ok(true)
}

/// 设置源的显示顺序
///
/// # 为什么返回 `actual` 而不是回显入参
///
/// `registry.reorder()` 会**做一次实际的排序并返回真实结果** ——
/// 入参里可能有：
/// ```text
/// · 不存在的 id（前端列表过期）
/// · 缺失的 id（新增的源还没进列表）
/// ```
/// 直接回显入参会让前端以为排序成功了，而实际内存里不是那个顺序。
/// 返回真实结果，前端就能据此纠正自己的列表。
pub fn set_provider_order(
    state: &AppState,
    ids: &[String],
) -> Result<Vec<String>, String> {
    let _guard = crate::source_catalog::write_lock()?;
    let actual = state.registry.reorder(ids);
    super::commands::save_order(&state.data_dir, &actual)?;
    crate::tvbox::refresh_csp_adapters(state)?;
    Ok(actual)
}

/// 取某第三方源的持久化配置
pub fn get_provider_config(
    state: &AppState,
    id: &str,
) -> Result<Option<PersistedProvider>, String> {
    let list = state
        .third_party
        .read()
        .map_err(|_| "第三方源列表被污染".to_string())?;
    if let Some(found) = list.iter().find(|x| x.id() == id) {
        return Ok(Some(found.clone()));
    }
    let resolved = crate::persist::resolve_provider_alias(&state.data_dir, id);
    if resolved == id {
        return Ok(None);
    }
    Ok(list.iter().find(|x| x.id() == resolved).cloned())
}

/// 移除第三方源
///
/// # ★ 两件事都要做，漏一件就有 bug
///
/// ```text
/// ① registry.unregister(id)  → 从内存摘掉
/// ② 从 third_party 清单里删 + 落盘
/// ```
/// 只做 ① 的后果：重启后 `load_persisted` 又把它加载回来 ——
/// 用户看到「删掉的源自己复活了」（原版注释称之为「幽灵源」）。
///
/// # 还要 touch_providers
///
/// 标记「配置刚被改过」供云同步的 LWW 判据用。
/// **每一个改动第三方源的路径都必须调用它** —— 漏掉任何一处，
/// 同步时就会误判成「远端更新」，把用户刚改的配置打回云端那份
///（表现：改完同步一次又变回去）。
pub fn remove_provider(state: &AppState, id: &str) -> Result<bool, String> {
    let _guard = crate::source_catalog::write_lock()?;
    let dir = plugins_dir(&state.data_dir);
    let plugin = find_plugin_file(&dir, id);
    let js = plugin.is_some()
        || state.registry.get(id).is_some_and(|p| p.manifest().kind == "js")
        || crate::source_catalog::plugin_origin_locked(state, id).is_some();
    if js {
        // Even a missing JS file must cancel an earlier install/update.
        // Removing an unrelated provider does not own any JS mutation.
        state.advance_js_epoch_locked()?;
        if let Some((file, _)) = plugin {
            std::fs::remove_file(dir.join(file)).map_err(|e| format!("删除失败: {e}"))?;
        }
        let removed = state.registry.unregister(id);
        crate::source_catalog::remove_plugin_locked(state, id)?;
        crate::tvbox::refresh_csp_adapters(state)?;
        if let Some(meta_path) = crate::plugins::plugin_source_meta_path(&dir, id) {
            match std::fs::remove_file(meta_path) {
                Ok(()) => (),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
                Err(e) => return Err(format!("删除插件配置失败：{e}")),
            }
        }
        crate::persist::remove_home_cache(&state.data_dir, id);
        return Ok(removed || js);
    }
    let removed = state.registry.unregister(id);
    if removed {
        {
            let mut list = state.third_party.write().map_err(|_| "第三方源列表被污染".to_string())?;
            list.retain(|x| x.id() != id);
        }
        persist_from_registry(state)?;
        touch_providers(state);
        crate::persist::remove_home_cache(&state.data_dir, id);
    }
    Ok(removed)
}

/// 标记「内容源配置刚被改过」（供云同步的 LWW 判据用）
pub fn touch_providers(state: &AppState) {
    state.providers_updated_at.store(
        chrono::Utc::now().timestamp_millis(),
        std::sync::atomic::Ordering::SeqCst,
    );
}

/// 把「当前内存里的第三方源」写回清单
///
/// ⚠️ 从**内存状态反推**而不是维护一份并行列表：
/// 避免两处状态不一致（用户移除源后忘了同步清单 = 幽灵源复活）。
pub fn persist_from_registry(state: &AppState) -> Result<(), String> {
    let list: Vec<PersistedProvider> = state
        .third_party
        .read()
        .map_err(|_| "第三方源列表被污染（锁中毒）".to_string())?
        .clone();
    crate::persist::save_persisted(&state.data_dir, &list)
}

// ═══════════════════════════════════════════════════════════════════════
//  插件文件管理
// ═══════════════════════════════════════════════════════════════════════

/// 校验插件文件名（防目录穿越）
///
/// # ⚠️ 这个参数来自前端，必须当作**不可信输入**
///
/// ```text
/// "../../../Windows/System32/xxx.js"  → 能删/写任意文件
/// "sub/dir.js"                        → 能越出插件目录
/// ```
/// 三个命令（`read_plugin` / `save_plugin_source` / `remove_plugin`）
/// 都用同一个校验，所以抽出来只写一次 ——
/// **分散写三遍就可能有一处漏掉**，而漏掉的那处是安全漏洞。
fn check_plugin_name(file: &str) -> Result<(), String> {
    if file.contains('/') || file.contains('\\') || file.contains("..") {
        return Err("非法的文件名".into());
    }
    Ok(())
}

/// 读取插件源码
pub fn read_plugin(state: &AppState, file: &str) -> Result<String, String> {
    check_plugin_name(file)?;
    let path = plugins_dir(&state.data_dir).join(file);
    std::fs::read_to_string(&path).map_err(|e| format!("读取失败: {e}"))
}

/// 删除插件文件（同时从 registry 摘掉）
pub fn remove_plugin(state: &AppState, file: &str) -> Result<(), String> {
    check_plugin_name(file)?;
    let _guard = crate::source_catalog::write_lock()?;
    state.advance_js_epoch_locked()?;
    let path = plugins_dir(&state.data_dir).join(file);
    let src = std::fs::read_to_string(&path).map_err(|e| format!("读取插件失败: {e}"))?;
    let meta = crate::plugins::parse_meta(&src);
    // Keep the registered instance if deletion fails, but never reuse its old ticket.
    std::fs::remove_file(&path).map_err(|e| format!("删除失败: {e}"))?;
    if !meta.id.is_empty() {
        state.registry.unregister(&meta.id);
        crate::source_catalog::remove_plugin_locked(state, &meta.id)?;
        crate::tvbox::refresh_csp_adapters(state)?;
        if let Some(path) = crate::plugins::plugin_source_meta_path(&plugins_dir(&state.data_dir), &meta.id) {
            match std::fs::remove_file(path) {
                Ok(()) => (),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
                Err(e) => return Err(format!("删除插件配置失败：{e}")),
            }
        }
        crate::persist::remove_home_cache(&state.data_dir, &meta.id);
    }
    log::info!("已删除插件 {file}");
    Ok(())
}

/// 保存插件源码（带校验 + 热重载）
///
/// # 三道校验（顺序不能换）
///
/// ```text
/// ① 文件名合法（防目录穿越）
/// ② 文件**必须已存在** —— 这个命令是「编辑已有插件」，
///    不是「新建」。允许新建会让前端的一个 bug 变成"写入任意 .js"
/// ③ 元信息：@id / @name 必须有（parse_meta 不执行脚本，只读头部注释）
/// ④ 语法：validate_source 会**真的执行一次**，能捕获括号不配对之类
/// ```
/// 最后热重载，改完立即生效。
pub async fn save_plugin_source(
    state: &AppState,
    file: &str,
    source: &str,
) -> Result<usize, String> {
    check_plugin_name(file)?;
    let id = crate::plugins::parse_meta(source).id;
    let editor = crate::plugins::read_plugin_meta(&plugins_dir(&state.data_dir), &id).and_then(|m| m.editor);
    if let Some(mut editor) = editor {
        editor.kind = crate::plugin_editor::InputKind::Source;
        editor.source = source.into();
        crate::plugin_editor::save(state, editor, Some(&id), Some(file)).await?;
        return Ok(state.registry.manifests().iter().filter(|m| m.kind == "js").count());
    }
    let path = plugins_dir(&state.data_dir).join(file);
    let meta = crate::plugins::parse_meta(source);
    if meta.id.is_empty() { return Err("保存失败：插件缺少 @id".into()); }
    if !crate::plugins::valid_plugin_id(&meta.id) {
        return Err(format!("保存失败：插件 @id 含非法字符（只允许字母/数字/-/_）: {}", meta.id));
    }
    if meta.id == crate::registry::DEMO_PROVIDER_ID {
        return Err(crate::registry::DEMO_READONLY_ERR.to_string());
    }
    if meta.name.is_empty() { return Err(format!("保存失败：插件 {} 缺少 @name", meta.id)); }
    let (epoch, previous) = {
        let _guard = crate::source_catalog::write_lock()?;
        let previous = std::fs::read_to_string(&path).map_err(|e| format!("读取插件失败: {e}"))?;
        if crate::plugins::parse_meta(&previous).id != meta.id {
            return Err("保存失败：不允许编辑改变插件 @id，请使用显式安装".into());
        }
        (state.advance_js_epoch_locked()?, previous)
    };
    let validated = crate::plugins::validate_source_syntax(source);
    let committed = {
        let _guard = crate::source_catalog::write_lock()?;
        state.check_js_epoch_locked(epoch)?;
        if std::fs::read_to_string(&path).ok().as_deref() != Some(previous.as_str()) {
            return Err("JS 操作已过期：插件文件已变化".into());
        }
        validated.map_err(|e| format!("保存失败：{e}"))?;
        let committed = state.advance_js_epoch_locked()?;
        crate::plugins::store_write_atomic(&path, source).map_err(|e| format!("写入失败: {e}"))?;
        committed
    };
    reload_plugins_at_epoch(state, committed).await
}

/// 重新加载全部 JS 插件
///
/// # 步骤（顺序重要）
///
/// ```text
/// 1) 先摘掉所有 kind == "js" 的源
/// 2) 重新扫描并注册（含补齐能力位 hydrate）
/// ```
/// 不先摘掉的话，重复注册同一个 id 会有两份实例，
/// 表现是「搜索结果里同一个源出现两次」。
pub async fn reload_plugins(state: &AppState) -> Result<usize, String> {
    let epoch = {
        let _guard = crate::source_catalog::write_lock()?;
        state.js_epoch_locked()
    };
    reload_plugins_at_epoch(state, epoch).await
}


// A mutation must pass its committed epoch, never claim a new one after await.
pub(crate) async fn reload_plugins_at_epoch(state: &AppState, epoch: u64) -> Result<usize, String> {
    use std::sync::atomic::Ordering;
    let sequence = {
        let _guard = crate::source_catalog::write_lock()?;
        state.check_js_epoch_locked(epoch)?;
        state.js_reload_sequence.try_update(Ordering::SeqCst, Ordering::SeqCst,
            |value| value.checked_add(1)).map_err(|_| "JS 重载序列已耗尽")? + 1
    };
    // Stage hydration without removing the currently published providers.
    let (plugins, failed) = crate::plugins::load_plugins_hydrated(
        &plugins_dir(&state.data_dir), Some(state.proxy.clone()),
    ).await;
    let _guard = crate::source_catalog::write_lock()?;
    state.check_js_epoch_locked(epoch)?;
    if state.js_reload_sequence.load(Ordering::SeqCst) != sequence {
        return Err("JS 重载已过期：已有更新的重载".into());
    }
    let previous = state.registry.manifests();
    let previous_order: Vec<_> = previous.iter().map(|m| m.id.clone()).collect();
    let js_ids: Vec<_> = previous.into_iter()
        .filter(|m| m.kind == "js").map(|m| m.id).collect();
    let mut n = 0usize;
    let disabled = crate::commands::load_disabled(&state.data_dir);
    let aggregate = crate::tvbox_aggregate::load(&state.data_dir);
    for id in &js_ids { state.registry.unregister(id); }
    for p in plugins {
        if p.manifest().id == crate::registry::DEMO_PROVIDER_ID {
            log::info!("已忽略历史残留的内置示例插件 demo.js");
            continue;
        }
        let enabled = crate::source_catalog::provider_enabled(p.manifest(), &disabled, &aggregate);
        state.registry.register_with_default_enabled(std::sync::Arc::new(p), enabled);
        n += 1;
    }
    let order = crate::commands::load_order(&state.data_dir);
    state.registry.reorder(if order.is_empty() { &previous_order } else { &order });
    crate::tvbox::refresh_csp_adapters(state)?;
    for (file, why) in failed { log::warn!("插件 {file} 加载失败: {why}"); }
    log::info!("已重新加载 {n} 个 JS 插件");
    Ok(n)
}

/// 插件列表的一项（对应原版 `PluginListResult` 的条目）
#[derive(Debug, Clone, serde::Serialize)]
pub struct PluginEntry {
    pub csp_classes: Vec<String>,
    pub file: String,
    pub id: String,
    pub name: String,
    pub version: String,
    /// ★ 插件声明的作者（`@author`）—— 界面据此显示**来源标识**（task-5 / 缺陷 5）
    ///
    /// # 为什么这个字段必须一路传到界面
    ///
    /// Owner 缺陷 5 原文：
    /// > ……而且要加上标识，**自己平台的插件**还是 **tvbox 的兼容**
    ///
    /// 这个区分**只有源码知道** —— `@author tvbox-convert` 是转换器写的，
    /// 内置源模板写的是 `@author dsh`（从原版继承的名字），
    /// 新增的 emby 模板写的是 `@author sourin`。
    ///
    /// ⚠️ 不能用 `kind` 代替：TVBox **配置订阅**导入的原生源 `kind = "tvbox"`，
    ///    而 TVBox **插件**转换出来的源 `kind = "js"` —— 后者与手写 JS 插件
    ///    无法用 `kind` 区分，只有 `@author` 能区分。
    ///
    /// ⚠️ 空串表示"源码里没写 `@author`"（不是"第三方"）——
    ///    界面据此**不显示**标识，而不是猜一个。
    pub author: String,
    /// ★ 插件声明的**上游接口地址**（task-5 / 缺陷 5 的另一个诉求）
    ///
    /// Owner 缺陷 5 原文：
    /// > 你既然已经支持了 tvbox，那么就应该把所有的 tvbox 插件都**还原成原本的链接**，
    /// > 而不是现在转换后的插件
    ///
    /// ★★ 关键事实：**链接从来没丢过**。TVBox 转换器把原始接口逐字写进了生成的
    ///    `.js` 里（头部注释 ` * 上游接口（苹果CMS v10）：http://...`），
    ///    只是**界面从来没显示过** —— 所以这不是"还原"，是"显示出来"。
    ///
    /// 解析规则见 [crate::plugins::upstream_of]（只读源码，零副作用）。
    #[serde(skip_serializing_if = "String::is_empty")]
    pub upstream: String,
    /// 是否成功加载（false 时 `error` 有原因）
    pub loaded: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    /// ★ 插件声明的配置项（设置页据此渲染表单）
    pub config: Vec<crate::model::ConfigField>,
    /// ★ 源类型（task-7）—— 卡片副标题「类型 · 更新时间」的前半段
    ///
    /// 取值口径见 [crate::plugins::resolve_source_display]：
    /// 头注释 `@type` 优先，没有才用运行时 `sourceStatus.sources[].type`。
    ///
    /// ⚠️ `skip_serializing_if` —— 老插件（没写 `@type`）的 JSON
    ///    **与加这两个字段之前一字节不差**（Lead 的「零回归」硬要求）。
    ///
    /// ★★ `rename = "type"` 是硬契约（task-7）：契约里插件头注释的键名是
    ///    `@type`，Dart 侧 `PluginEntry.fromJson` 读的是 `j['type']`。
    ///    不写这个 rename，JSON 键会变成 `kind`，Dart 侧拿到空串 ⇒
    ///    **类型在界面上永远不显示**（真机上就是这么炸出来的：
    ///    卡片只显示「更新 10-23 09:05」没有「点播源」前缀）。
    #[serde(rename = "type", skip_serializing_if = "String::is_empty")]
    pub kind: String,
    /// ★ 上次源更新时间（task-7）—— 副标题后半段（ISO8601 带时区）
    ///
    /// 运行时 `sourceStatus.sources[].updatedAt` 的**最新值**优先，
    /// 没有才回落头注释 `@updated`。空串 = 两边都没有 ⇒ 界面**整行不显示**。
    #[serde(skip_serializing_if = "String::is_empty")]
    pub updated: String,
    /// 若该插件由本地开发热重载目录纳管，记录对应根目录（普通插件不序列化此字段）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dev_watch_root: Option<String>,
}

/// 插件列表结果
#[derive(Debug, Clone, serde::Serialize)]
pub struct PluginListResult {
    pub plugins: Vec<PluginEntry>,
    /// 加载失败的插件（文件名 + 原因）
    pub failed: Vec<(String, String)>,
}

/// 列出插件（含配置声明）
///
/// # ★★ 一个「静默失败」的经典案例（原版踩过）
///
/// ## 错误做法
///
/// ```text
/// let (loaded, failed) = load_plugins(&dir);
/// for p in loaded {
///     let config = p.manifest().config;   // ★ 永远是空数组
/// }
/// ```
/// `load_plugins()` 的文档明确写着「**只做静态解析，不执行脚本**」——
/// 它返回的 provider 里 `manifest.config` 是**空的**，
/// 因为能力位与配置项都要**跑脚本**才知道（见 `hydrate_capabilities()`）。
///
/// ## 症状（很难查）
///
/// ```text
/// 插件明明声明了配置，但设置页死活不显示「配置」按钮，
/// 而且**不报任何错**。
/// ```
///
/// ## 正解
///
/// 从 `state.registry` 拿**已经 hydrate 过**的实例 ——
/// registry 里的 provider 在注册前都跑过 `hydrate_capabilities()`
///（见 `plugins::register_all`），所以 `config` 是齐的。
///
/// ## 为什么这个坑值得记住
///
/// 「拿到空数组」不会报错，只会让 UI 少显示一个按钮。
/// 从"少一个按钮"回溯到"应该从 registry 拿而不是 load_plugins"，
/// 中间隔了很远 —— 所以这里的注释写得很详细，防止再犯。
pub fn list_plugins(state: &AppState) -> Result<PluginListResult, String> {
    let dir = plugins_dir(&state.data_dir);

    // ★ 关键：从**已注册的 Provider** 拿，不能用 load_plugins() 的结果
    let registered: Vec<ProviderManifest> = state.registry.manifests();

    let (loaded, mut failed) = crate::plugins::load_plugins(&dir);
    let loaded_ids: std::collections::HashSet<String> = loaded
        .iter()
        .map(|p| MediaProvider::manifest(p).id.clone())
        .collect();

    let mut plugins = Vec::new();
    // ★ task-7：插件私有存储目录（`plugins/.data/`，与 plugins/mod.rs 一致）
    //   运行时 `sourceStatus` 从这里读；不存在时 read_source_status 直接降级。
    let store_dir = dir.join(".data");
    if let Ok(entries) = std::fs::read_dir(&dir) {
        for e in entries.flatten() {
            let path = e.path();
            if path.extension().and_then(|s| s.to_str()) != Some("js") {
                continue;
            }
            let file = path
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("")
                .to_string();

            let src = match std::fs::read_to_string(&path) {
                Ok(s) => s,
                Err(e) => {
                    failed.push((file.clone(), format!("读取失败: {e}")));
                    continue;
                }
            };
            let meta = crate::plugins::parse_meta(&src);
            if meta.id == crate::registry::DEMO_PROVIDER_ID {
                continue;
            }
            /*
             * ★ task-5（缺陷 5）：上游接口地址也在这里一起解析
             *
             * ⚠️ 放在**读源码的地方**而不是放进上面的 `registered` 循环 ——
             *    `registered` 是已注册的 Provider，**加载失败的插件不在里面**，
             *    而"某个源挂了"恰恰是用户最想看它上游是谁的时候。
             *    这里只依赖 `src`（已经读进来了），零额外 IO。
             */
            let upstream = crate::plugins::upstream_of(&src);

            /*
             * ★ task-7：卡片要显示「源类型 · 上次源更新时间」
             *
             * 两个值分别来自两个地方，合成口径见
             * [crate::plugins::resolve_source_display]：
             *   type    ← 头注释 @type 优先（插件级声明更准）
             *   updated ← 运行时 sourceStatus.sources[].updatedAt 最新值优先
             *             （那才是"真的验证过上游"的证据），
             *             退而用头注释 @updated（作者自报）
             *
             * ⚠️ 运行时那份来自 `plugins/.data/<id>.json` —— 是**用户可改、
             *    插件可写**的普通文件。`read_source_status` 内部把
             *    文件不存在/坏 JSON/非法时间串全部降级成空串，
             *    **一个坏文件只让那张卡片少显示一行，不连坐、不 panic**。
             */
            let runtime_status = crate::plugins::read_source_status(&store_dir, &meta.id);
            let (source_kind, source_updated) =
                crate::plugins::resolve_source_display(&meta, &runtime_status);

            /*
             * ★ 从 registered 里找（已 hydrate）——
             *   而不是从 loaded 里找（config 是空的）
             */
            let manifest = registered.iter().find(|m| m.id == meta.id);

            let (name, version, config, loaded_ok, error) = match manifest {
                Some(m) => (
                    m.name.clone(),
                    m.version.clone(),
                    m.config.clone(),
                    true,
                    None,
                ),
                None => {
                    let why = if meta.id.is_empty() {
                        "缺少 @id".to_string()
                    } else if !loaded_ids.contains(&meta.id) {
                        "加载失败（语法错误或缺少必需字段）".to_string()
                    } else {
                        // 加载成功但没注册 —— 不应该发生，记下来便于排查
                        "已解析但未注册".to_string()
                    };
                    (meta.name.clone(), meta.version.clone(), Vec::new(), false, Some(why))
                }
            };

            let source_meta = crate::plugins::read_plugin_meta(&dir, &meta.id);
            plugins.push(PluginEntry {
                file,
                id: meta.id,
                name,
                version,
                // ★ task-5：来源标识 + 上游链接（都只用于显示，不参与运行）
                csp_classes: meta.csp_classes,
                author: meta.author,
                upstream,
                loaded: loaded_ok,
                error,
                config,
                // ★ task-7：类型 + 上次源更新时间（空串 = 不显示，见字段注释）
                kind: source_kind,
                updated: source_updated,
                dev_watch_root: source_meta.and_then(|m| m.dev_watch_root),
            });
        }
    }

    plugins.sort_by(|a, b| a.file.cmp(&b.file));
    Ok(PluginListResult { plugins, failed })
}

// ═══════════════════════════════════════════════════════════════════════
//  插件「检测更新 / 更新 / 回滚」（task-23，2026-09-25）
// ═══════════════════════════════════════════════════════════════════════
//
// 用户拍板：
// > 通过链接检测更新,可以进行回滚
// > 插件市场暂时不做  github raw 暂时不做
//
// # 数据来源只有一条：当初安装它的那个链接
//
// 所以本组命令的**前置条件**是 `plugins/.meta/<id>.json` 里有 `source_url`
//（由 `install_plugin` 落盘，见 `commands_remote.rs`）。
//
// # ★★ 最重要的一条产品原则：**没有的能力不假装有**
//
// 用户手动丢进 `plugins/` 的 `.js` **没有安装链接** ——
// 这类插件**永远无法通过链接检测更新**（没有源可查）。
// 所以：
// ```text
// · check 系列返回 needsSource = true（而不是"已是最新"）
// · 界面据此**不显示**「检测更新」按钮，只如实说明"无安装链接"
// ```
// ⚠️ 绝不把它当成"检测过、已是最新" —— 那是**假装有能力**。
//    用户会以为"点了没反应 = 没问题"，实际我们从没查过。

/// 一个插件的「检测更新」结果
#[derive(Debug, Clone, serde::Serialize)]
pub struct PluginUpdateInfo {
    pub id: String,
    pub file: String,
    /// 本地当前版本（插件声明的 `@version`）
    pub version: String,
    /// ★ 没有安装链接 = 无法检测（**不是错误**，是如实的能力缺失）
    ///
    /// 界面据此**不显示**「检测更新」按钮。见文件头那段原则。
    pub needs_source: bool,
    /// 安装来源链接（`needs_source == true` 时为 `None`）
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_url: Option<String>,
    /// 远端版本（查不到时为 `None`）
    #[serde(skip_serializing_if = "Option::is_none")]
    pub remote_version: Option<String>,
    /// 是否有新版（`remote > local`）
    pub has_update: bool,
    /// ★ 远端内容与本地**逐字节相同**（"内容没变"）
    ///
    /// 与 `has_update` 分开两个字段，因为它们是**两件事**：
    /// ```text
    /// has_update   版本号变新了        → 该提示"更新到 vX"
    /// same_content 内容一模一样        → 即使版本号变新，"更新"也是空操作
    /// ```
    /// 表现：作者改了内容但忘了改版本号时 `has_update=false / same_content=false`
    ///       —— 我们**不提示更新**（保守），但历史弹窗里能看到差异。
    pub same_content: bool,
    /// 失败原因（网络错 / 链接失效 / 不是 JS / 解析不出版本）
    ///
    /// ★ **失败要如实**：绝不静默成"已是最新"。
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// 找到某个插件的文件名（扫 `plugins/*.js`，按 `@id` 匹配）
///
/// ⚠️ 为什么不直接用 `<id>.js`：
/// ```text
/// `save_plugin` 确实按 `<id>.js` 命名，但用户**手动放进来的文件**
/// 文件名是任意的（`我的插件.js` / `154.js` …）——
/// 而 `list_plugins` 是按文件扫的。所以必须真的扫目录匹配 @id。
/// ```
/// 只读文件头（`parse_meta` 只看前 2KB），不执行脚本。
/// A URL edit is tied to one regular source file, never an arbitrary first @id.
pub(crate) fn plugin_url_edit_target(
    dir: &std::path::Path, id: &str, expected_file: Option<&str>,
) -> Result<(String, String), String> {
    if id.is_empty() || !id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_') {
        return Err("正在编辑的插件标识不适合保存，请先核对源码 @id".into());
    }
    if let Some(file) = expected_file { check_plugin_name(file)?; }
    let root = dir.canonicalize().map_err(|_| "正在编辑的插件目录已不存在")?;
    let mut found = Vec::new();
    for entry in std::fs::read_dir(dir).map_err(|_| "读取插件目录失败")? {
        let entry = entry.map_err(|_| "读取插件目录项失败")?;
        let name = entry.file_name().to_string_lossy().into_owned();
        if expected_file.is_some_and(|file| file != name) || !name.ends_with(".js") { continue; }
        let kind = entry.file_type().map_err(|_| "读取插件文件类型失败")?;
        if !kind.is_file() || kind.is_symlink() {
            if expected_file == Some(name.as_str()) { return Err("链接编辑只支持普通插件文件".into()); }
            continue;
        }
        let path = entry.path();
        let canonical = path.canonicalize().map_err(|_| "读取插件文件位置失败")?;
        if canonical.parent() != Some(root.as_path()) { return Err("插件文件不在源目录内".into()); }
        let source = std::fs::read_to_string(&path).map_err(|_| "读取插件源码失败")?;
        if crate::plugins::parse_meta(&source).id == id { found.push((name, source)); }
    }
    if found.len() != 1 {
        return Err(if found.is_empty() { "正在编辑的源已不存在或文件与标识不一致" }
            else { "同一源标识对应多个文件，请选择具体文件后重试" }.into());
    }
    Ok(found.remove(0))
}

/// Keep the original file intact if preparing or replacing the edit fails.
pub(crate) fn commit_plugin_url_edit(
    dir: &std::path::Path, file: &str, previous: &str, source: &str, epoch: u64,
) -> Result<(), String> {
    use std::io::Write;
    check_plugin_name(file)?;
    let path = dir.join(file);
    let metadata = std::fs::symlink_metadata(&path).map_err(|_| "正在编辑的插件文件已不存在")?;
    if !metadata.is_file() || metadata.file_type().is_symlink() {
        return Err("链接编辑只支持普通插件文件".into());
    }
    if std::fs::read_to_string(&path).ok().as_deref() != Some(previous) {
        return Err("JS 操作已过期：正在编辑的源已变化".into());
    }
    let temporary = path.with_extension(format!("js-edit-{}-{epoch}.tmp", std::process::id()));
    let mut staged = std::fs::OpenOptions::new().write(true).create_new(true)
        .open(&temporary).map_err(|e| format!("准备插件写入失败: {e}"))?;
    let result = (|| {
        staged.write_all(source.as_bytes()).map_err(|e| format!("写入插件临时文件失败: {e}"))?;
        staged.sync_all().map_err(|e| format!("同步插件临时文件失败: {e}"))?;
        drop(staged);
        // No remove-before-rename fallback: an error must retain the old file.
        std::fs::rename(&temporary, &path).map_err(|e| format!("替换插件失败: {e}"))
    })();
    if result.is_err() { let _ = std::fs::remove_file(&temporary); }
    result
}

fn find_plugin_file(dir: &std::path::Path, id: &str) -> Option<(String, String)> {
    let rd = std::fs::read_dir(dir).ok()?;
    for e in rd.flatten() {
        let path = e.path();
        if path.extension().and_then(|s| s.to_str()) != Some("js") {
            continue;
        }
        let Some(name) = path.file_name().and_then(|s| s.to_str()) else {
            continue;
        };
        let Ok(src) = std::fs::read_to_string(&path) else {
            continue;
        };
        let m = crate::plugins::parse_meta(&src);
        if m.id == id {
            return Some((name.to_string(), src));
        }
    }
    None
}

/// 读某个插件当前声明的版本 + 它的来源 meta
///
/// 返回 `(file, source, version, meta)`；插件不存在返回 `Err`。
fn plugin_state(
    dir: &std::path::Path,
    id: &str,
) -> Result<(String, String, String, Option<crate::plugins::PluginSourceMeta>), String> {
    let (file, src) = find_plugin_file(dir, id).ok_or_else(|| format!("没有找到插件 {id}"))?;
    let m = crate::plugins::parse_meta(&src);
    let version = if m.version.is_empty() {
        // 与 load_plugins 的兜底一致（mod.rs:298）—— 缺 @version 时按 1.0.0
        "1.0.0".to_string()
    } else {
        m.version.clone()
    };
    let meta = crate::plugins::read_plugin_meta(dir, id);
    Ok((file, src, version, meta))
}


struct PluginSnapshot {
    epoch: u64,
    file: String,
    source: String,
    version: String,
    meta: Option<crate::plugins::PluginSourceMeta>,
    origin: Option<crate::source_catalog::SourceOrigin>,
    url: Option<String>,
    urls: Vec<String>,
}

impl PluginSnapshot {
    // Caller holds WRITE. Reads don't invalidate a concurrent mutation intent.
    fn capture_locked(state: &AppState, id: &str, mutation: bool) -> Result<Self, String> {
        let dir = plugins_dir(&state.data_dir);
        let (file, source, version, meta) = plugin_state(&dir, id)?;
        let origin = crate::source_catalog::plugin_origin_locked(state, id);
        let source_selected = meta.as_ref().and_then(|m| m.editor.as_ref())
            .is_some_and(|editor| editor.kind == crate::plugin_editor::InputKind::Source);
        let url = if source_selected { None } else {
            origin.as_ref().map(|o| o.primary_url.clone()).filter(|u| !u.trim().is_empty())
                .or_else(|| meta.as_ref().and_then(|m| m.source_url.clone()))
        };
        let urls = url.as_ref().map(|url| crate::source_catalog::urls_for(&state.data_dir, "js", Some(id), url))
            .unwrap_or_default();
        let epoch = if mutation { state.advance_js_epoch_locked()? } else { state.js_epoch_locked() };
        Ok(Self { epoch, file, source, version, meta, origin, url, urls })
    }

    fn check_locked(&self, state: &AppState, id: &str) -> Result<(), String> {
        state.check_js_epoch_locked(self.epoch)?;
        crate::source_catalog::check_plugin_origin_locked(state, id, &self.origin)?;
        let (file, source, _, meta) = plugin_state(&plugins_dir(&state.data_dir), id)
            .map_err(|_| "JS 操作已过期：插件已不存在".to_string())?;
        if file != self.file || source != self.source
            || serde_json::to_value(&meta).map_err(|e| e.to_string())?
                != serde_json::to_value(&self.meta).map_err(|e| e.to_string())? {
            return Err("JS 操作已过期：插件文件或元信息已变化".into());
        }
        Ok(())
    }
}

/// 检测**单个**插件是否有更新（只走安装链接）
///
/// # 三种结局，都不许静默
///
/// ```text
/// ① 没有 source_url        → needs_source=true（如实说"查不了"）
/// ② 网络/解析失败           → error=Some(原因)（如实说"查失败了"）
/// ③ 查到了                  → remote_version + has_update + same_content
/// ```
pub async fn check_plugin_update(
    state: &AppState,
    id: &str,
) -> Result<PluginUpdateInfo, String> {
    let snapshot = {
        let _guard = crate::source_catalog::write_lock()?;
        PluginSnapshot::capture_locked(state, id, false)?
    };
    let file = snapshot.file.clone();
    let local_src = &snapshot.source;
    let version = snapshot.version.clone();
    let Some(url) = snapshot.url.clone() else {
        // ★ 手动放入的插件 —— 如实报告"无法检测"，绝不假装"已是最新"
        return Ok(PluginUpdateInfo {
            id: id.to_string(),
            file,
            version,
            needs_source: true,
            source_url: None,
            remote_version: None,
            has_update: false,
            same_content: false,
            error: None,
        });
    };

    // ★ 复用已有的下载路径（原版「导入/覆盖安装」那条）—— 别另写一套
    let fetched = crate::source_catalog::fetch_plugin_urls(state, id, &snapshot.urls).await;
    let _guard = crate::source_catalog::write_lock()?;
    snapshot.check_locked(state, id)?;

    match fetched {
        Err(e) => Ok(PluginUpdateInfo {
            id: id.to_string(),
            file,
            version,
            needs_source: false,
            source_url: Some(url),
            remote_version: None,
            has_update: false,
            same_content: false,
            // ★ 如实报失败原因（网络错/链接失效/不是 JS）
            error: Some(e),
        }),
        Ok((remote_src, actual, endpoint)) => {
            crate::source_catalog::record_plugin_success_locked(state, id, &snapshot.origin, &actual, &endpoint)?;
            let rm = crate::plugins::parse_meta(&remote_src);
            if rm.version.is_empty() {
                /*
                 * ★ 远端解析不出版本 —— **这是个真实且常见的情况**：
                 *   作者可能忘了写 @version。此时**不能**默认成 1.0.0 然后
                 *   跟本地比（本地也可能被兜底成 1.0.0 → 得出"无更新"的假结论）。
                 *   如实报"远端没有版本号"，让用户自己决定。
                 */
                return Ok(PluginUpdateInfo {
                    id: id.to_string(),
                    file,
                    version,
                    needs_source: false,
                    source_url: Some(url),
                    remote_version: None,
                    has_update: false,
                    same_content: crate::plugins::same_content(&remote_src, &local_src),
                    error: Some("远端插件没有声明 @version，无法比较版本".into()),
                });
            }
            let has_update = crate::plugins::version_is_newer(&rm.version, &version);
            Ok(PluginUpdateInfo {
                id: id.to_string(),
                file,
                version,
                needs_source: false,
                source_url: Some(url),
                remote_version: Some(rm.version),
                has_update,
                same_content: crate::plugins::same_content(&remote_src, &local_src),
                error: None,
            })
        }
    }
}

/// 批量检测（**用户真正会用的**：26 个插件不可能一个个点）
///
/// 返回 `(结果列表, 跳过的数量)`。
///
/// # 为什么返回"跳过数"而不是只返回结果
///
/// ```text
/// 26 个插件里可能只有 1 个有链接 —— 界面要说
/// 「检测了 1 个，25 个没有安装链接（手动放入的）」
/// 否则用户看到列表安安静静，会以为"功能坏了"。
/// ```
///
/// ⚠️ 返回**对象**而不是 `(Vec, usize)` 元组：
///    元组会被 serde 序列化成 JSON **数组** `[{...}, 25]`，
///    前端得按位置取值（脆、且看不出来 25 是什么）。
///    具名字段自解释，将来加字段也不会错位。
///
/// # ⚠️ 为什么串行而不是并发
///
/// ```text
/// ① 这些请求都走同一个 reqwest client（有连接池），并发收益有限
/// ② 插件源常是同一台 CDN —— 并发容易被限流
/// ③ 串行的进度是**确定的**（用户能看到一个一个地查）
/// ④ 实测 26 个里通常只有个位数有链接 → 串行延迟完全可接受
/// ```
pub async fn check_all_plugin_updates(
    state: &AppState,
) -> Result<serde_json::Value, String> {
    let dir = plugins_dir(&state.data_dir);
    let (plugins, _failed) = crate::plugins::load_plugins(&dir);

    let mut out = Vec::new();
    let mut skipped = 0usize;
    for p in plugins {
        let id = p.manifest().id.clone();
        match check_plugin_update(state, &id).await {
            Ok(info) => {
                if info.needs_source {
                    skipped += 1;
                }
                out.push(info);
            }
            Err(e) => {
                /*
                 * ⚠️ 单个插件出错**不能让整批失败** ——
                 *    否则一个坏文件就让"批量检测"整个不可用。
                 *    记日志 + 跳过（它不在 out 里，前端看到的就是"没这个插件"）。
                 */
                log::warn!("批量检测跳过 {id}: {e}");
                skipped += 1;
            }
        }
    }
    Ok(serde_json::json!({ "items": out, "skipped": skipped }))
}

/// 更新到远端最新版（**用户点了才执行** —— 绝不自动覆盖）
///
/// # 步骤（顺序不能换）
///
/// ```text
/// ① 取来源链接（没有 → 报错，不猜）
/// ② 下载远端（复用 fetch_plugin_source）
/// ③ 校验：@id 必须与本地**一致**（防止链接被换成了别的插件）
///    ★ 这条很重要：source_url 是**外部可变**的 —— 站点被劫持/作者改仓库，
///      都可能让"更新"变成"换掉一个完全不同的插件"
/// ④ 归档当前版本到 .versions（**这就是回滚的数据来源**）
/// ⑤ 写盘 + 热重载
/// ⑥ 更新 meta（新版本号 + 时间）
/// ⑦ 清理 .versions（保持有界）
/// ```
///
/// ⚠️ 第 ④ 步在**第 ⑤ 步之前**：万一写盘失败，至少历史档已经存下了，
///    磁盘上还是能恢复的（反过来做则可能两边都丢）。
///
/// ⚠️ **不碰 `plugins/.data/`** —— 那是插件的用户配置，
///    回滚/更新只换 `.js`。这条有单测锁住（`update_keeps_user_config`）。
pub async fn update_plugin_from_source(
    state: &AppState,
    id: &str,
) -> Result<serde_json::Value, String> {
    update_checked_plugin(state, id, None).await
}

pub(crate) async fn update_checked_plugin(
    state: &AppState, id: &str, expected: Option<(&str, &str)>,
) -> Result<serde_json::Value, String> {
    update_checked_plugin_with_options(state, id, expected, None, None).await
}

pub(crate) async fn update_checked_plugin_with_options(
    state: &AppState,
    id: &str,
    expected: Option<(&str, &str)>,
    expected_sha256: Option<&str>,
    registry_id: Option<&str>,
) -> Result<serde_json::Value, String> {
    let dir = plugins_dir(&state.data_dir);
    let snapshot = {
        let _guard = crate::source_catalog::write_lock()?;
        let snapshot = PluginSnapshot::capture_locked(state, id, true)?;
        if snapshot.url.is_none() { return Err(format!("插件 {id} 没有安装链接，无法通过链接更新")); }
        if let Some((url, next)) = expected {
            if snapshot.url.as_deref() != Some(url) || !crate::plugins::version_is_newer(next, &snapshot.version) {
                return Err("插件来源或版本已变化，请刷新后重试".into());
            }
        }
        snapshot
    };
    let fetched = if let Some((url, _)) = expected {
        let opts = crate::plugins::registry_store::fetch_options_for_registry(
            &state.data_dir,
            registry_id,
        )?;
        crate::plugins::github::download_with_options(
            &state.proxy,
            &[url.to_owned()],
            expected_sha256,
            &opts,
            |body| {
                let meta = crate::plugins::parse_meta(body);
                if meta.id != id || meta.name.is_empty() {
                    return Err(crate::source_catalog::Validation::Terminal("插件身份与预览不一致".to_owned()));
                }
                crate::plugins::validate_source_syntax(body).map_err(crate::source_catalog::Validation::Invalid)?;
                Ok(body.to_owned())
            },
        ).await
    } else {
        crate::source_catalog::fetch_plugin_urls(state, id, &snapshot.urls).await
    };
    let (committed, archived, pruned, new_version) = {
        let _guard = crate::source_catalog::write_lock()?;
        snapshot.check_locked(state, id)?;
        let (remote_src, actual, endpoint) = fetched?;
        let rm = crate::plugins::parse_meta(&remote_src);
        if expected.is_some_and(|(url, version)| actual != url || rm.version != version || rm.id != id) {
            return Err("插件文件与预览不一致，请刷新后重试".into());
        }
        if crate::plugins::same_content(&remote_src, &snapshot.source) {
            crate::source_catalog::record_plugin_success_locked(state, id, &snapshot.origin, &actual, &endpoint)?;
            return Ok(serde_json::json!({ "updated": false, "reason": "内容与本地一致，无需更新",
                "version": snapshot.version, "file": snapshot.file }));
        }
        // Advance again at actual commit: a scan started during the download is stale too.
        let committed = state.advance_js_epoch_locked()?;
        let archived = crate::plugins::archive_plugin_version(&dir, id, &snapshot.version, &snapshot.source)?;
        crate::plugins::store_write_atomic(&dir.join(&snapshot.file), &remote_src).map_err(|e| format!("写入失败: {e}"))?;
        let new_version = if rm.version.is_empty() { snapshot.version.clone() } else { rm.version };
        let meta = crate::plugins::PluginSourceMeta {
            editor: snapshot.meta.as_ref().and_then(|m| m.editor.clone()),
            source_url: snapshot.url.clone(), installed_version: new_version.clone(),
            installed_at: std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs() as i64).unwrap_or(0), file: snapshot.file.clone(),
            ..Default::default()
        };
        crate::plugins::write_plugin_meta(&dir, id, &meta)?;
        crate::source_catalog::record_plugin_success_locked(state, id, &snapshot.origin, &actual, &endpoint)?;
        let pruned = crate::plugins::prune_plugin_versions(&dir, id);
        (committed, archived, pruned, new_version)
    };
    reload_plugins_at_epoch(state, committed).await?;
    Ok(serde_json::json!({ "updated": true, "fromVersion": snapshot.version,
        "version": new_version, "file": snapshot.file,
        "archived": archived.file_name().and_then(|s| s.to_str()).unwrap_or(""), "pruned": pruned }))
}

/// 列出某个插件的**历史版本档**（新的在前）
///
/// 返回 `(version, 文件名, 大小, 修改时间)`。
///
/// ⚠️ 这是回滚弹窗的数据源。**没有历史时返回空列表，不是错误**。
pub fn list_plugin_version_history(
    state: &AppState,
    id: &str,
) -> Result<Vec<serde_json::Value>, String> {
    let dir = plugins_dir(&state.data_dir);
    let out = crate::plugins::list_plugin_versions(&dir, id)
        .into_iter()
        .map(|(v, path)| {
            let meta = std::fs::metadata(&path).ok();
            serde_json::json!({
                "version": v,
                "file": path.file_name().and_then(|s| s.to_str()).unwrap_or(""),
                "bytes": meta.as_ref().map(|m| m.len()).unwrap_or(0),
                "mtime": meta
                    .and_then(|m| m.modified().ok())
                    .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                    .map(|d| d.as_secs() as i64)
                    .unwrap_or(0),
            })
        })
        .collect();
    Ok(out)
}

/// 回滚到指定历史版本
///
/// # 步骤
///
/// ```text
/// ① 找到那一档（找不到 → 报错，并列出可用的档，方便用户自己纠正）
/// ② ★ 先把**当前**版本也归档一份 —— 否则"回滚错了想再回来"就回不去了
/// ③ 覆盖 plugins/<file>.js
/// ④ 更新 meta 的 installed_version
/// ⑤ 热重载
/// ```
///
/// ⚠️ 第 ② 步是**对称性**要求：更新会归档旧版，那回滚也该归档"被换掉的版本"，
///    否则来回几次会把中间版本丢光（用户实测最容易踩的就是"手滑回滚"）。
///
/// ⚠️ **绝不碰 `plugins/.data/`** —— 用户配置必须原样保留（有单测）。
pub async fn rollback_plugin(
    state: &AppState,
    id: &str,
    version: &str,
) -> Result<serde_json::Value, String> {
    let (committed, file, current_version) = {
        let _guard = crate::source_catalog::write_lock()?;
        let dir = plugins_dir(&state.data_dir);
        let (file, local_src, current_version, meta) = plugin_state(&dir, id)?;

        let all = crate::plugins::list_plugin_versions(&dir, id);
        let Some((_, src_path)) = all.iter().find(|(v, _)| v == version) else {
            let avail: Vec<String> = all.iter().map(|(v, _)| v.clone()).collect();
            return Err(format!(
                "没有找到 {id} 的版本 {version}；可用版本：{}",
                if avail.is_empty() {
                    "（无历史档）".to_string()
                } else {
                    avail.join(", ")
                }
            ));
        };

        let restore = std::fs::read_to_string(src_path)
            .map_err(|e| format!("读取历史版本失败: {e}"))?;

        let committed = state.advance_js_epoch_locked()?;

        // ② 对称归档：把当前版本存下来，让"回滚错了"也能再回来
        let _ = crate::plugins::archive_plugin_version(&dir, id, &current_version, &local_src);

        // ③ 覆盖（原子写避免读侧撕裂）
        crate::plugins::store_write_atomic(&dir.join(&file), &restore)
            .map_err(|e| format!("写入失败: {e}"))?;

        // ④ meta：版本改回旧的，但**来源链接保持**（回滚不该让插件失去来源，
        //    否则回滚一次就再也检测不了更新了）
        let new_meta = crate::plugins::PluginSourceMeta {
            editor: meta.as_ref().and_then(|m| m.editor.clone()).map(|mut editor| {
                if editor.kind == crate::plugin_editor::InputKind::Source { editor.source = restore.clone(); }
                editor
            }),
            source_url: meta.as_ref().and_then(|m| m.source_url.clone()),
            installed_version: version.to_string(),
            installed_at: std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs() as i64)
                .unwrap_or(0),
            file: file.clone(),
            ..Default::default()
        };
        crate::plugins::write_plugin_meta(&dir, id, &new_meta)?;

        crate::plugins::prune_plugin_versions(&dir, id);

        // ⑤ 热重载
        (committed, file, current_version)
        };
    reload_plugins_at_epoch(state, committed).await?;

    log::info!("已回滚插件 {id}: v{current_version} → v{version}");

    Ok(serde_json::json!({
        "rolledBack": true,
        "fromVersion": current_version,
        "version": version,
        "file": file,
    }))
}

/// 列出**哪些插件有安装来源**（`{ id: sourceUrl }`）
///
/// # 为什么单独一个命令（而不是塞进 `list_plugins`）
///
/// ```text
/// ① 界面需要它来决定"这张卡要不要显示「检测更新」按钮" ——
///    而这个判断在**页面加载时**就要做。
/// ② 若用 `check_all_plugin_updates` 来判断，会在**打开设置页时
///    对每个插件发一次 HTTP 请求** —— 那是不可接受的
///    （打开设置页要等几秒，还可能被限流）。
/// ③ 所以拆成"纯本地读 sidecar"（本命令，毫秒级、零网络）
///    与"联网检测"（check_*，只在用户点按钮时跑）。
/// ```
///
/// ⚠️ 返回 `map` 而不是 `list`：界面按 `id` 查"有没有来源"，
///    map 是 O(1) 且天然去重。
///
/// ⚠️ **只列出有来源的** —— 没有来源的插件不出现在 map 里，
///    界面查到 `null` 就知道"这个查不了"，**如实不显示按钮**。
pub fn list_plugin_sources(state: &AppState) -> Result<serde_json::Value, String> {
    let dir = plugins_dir(&state.data_dir);
    let (plugins, _failed) = crate::plugins::load_plugins(&dir);
    let mut map = serde_json::Map::new();
    for p in plugins {
        let id = p.manifest().id.clone();
        if let Some(m) = crate::plugins::read_plugin_meta(&dir, &id) {
            if m.editor.as_ref().is_some_and(|editor| editor.kind == crate::plugin_editor::InputKind::Source) { continue; }
            if let Some(url) = m.source_url {
                if !url.is_empty() {
                    map.insert(id, serde_json::Value::String(url));
                }
            }
        }
    }
    Ok(serde_json::json!({ "sources": map }))
}

/// 【测试/诊断】把插件标记为"从某链接安装"
///
/// # 为什么需要这个命令
///
/// 本机现有的 26 个插件**全是手动放入的**（没有任何 meta）→
/// 做完功能后界面上**一个「检测更新」按钮都不会出现**，
/// 无法验证 UI 也说不清"功能到底有没有生效"。
///
/// 这个命令让你**指定一个链接**给某个插件（模拟"它当初是从这里装的"），
/// 于是它可以走检测/更新/回滚全流程。
///
/// ⚠️ 它是**真实功能**（不是测试专用开关）：用户也可能想"我这个手动放的插件
///    其实来自这个链接，以后就按它检测更新" —— 这正是合理的用户诉求。
pub fn set_plugin_source(
    state: &AppState,
    id: &str,
    url: &str,
) -> Result<serde_json::Value, String> {
    let _guard = crate::source_catalog::write_lock()?;
    let url = url.trim();
    if !url.is_empty() { crate::source_catalog::validated_urls(url, &[])?; }
    // Validate identity before changing anything; the two source entry points share this gate.
    plugin_state(&plugins_dir(&state.data_dir), id)?;
    state.advance_js_epoch_locked()?;
    write_plugin_source_meta_locked(state, id, url)?;
    crate::source_catalog::set_plugin_source_locked(state, id, url)?;
    Ok(serde_json::json!({ "id": id, "sourceUrl": if url.is_empty() { None } else { Some(url) } }))
}


// Shared by both source-edit commands. Caller holds WRITE.
pub(crate) fn write_plugin_source_meta_locked(state: &AppState, id: &str, url: &str) -> Result<(), String> {
    let dir = plugins_dir(&state.data_dir);
    let (file, _, version, old) = plugin_state(&dir, id)?;
    let meta = crate::plugins::PluginSourceMeta {
        editor: old.as_ref().and_then(|m| m.editor.clone()).map(|mut editor| { editor.link = url.into(); editor }),
        source_url: if url.is_empty() { None } else { Some(url.into()) },
        installed_version: old.as_ref().map(|m| m.installed_version.clone()).unwrap_or(version),
        installed_at: old.as_ref().map(|m| m.installed_at).unwrap_or(0), file,
        ..Default::default()
    };
    crate::plugins::write_plugin_meta(&dir, id, &meta)
}

/// 在线编辑第三方内容源配置（TVBox / M3U 直播）的入参
#[derive(Debug, Clone, Default, serde::Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct UpdateProviderConfigInput {
    pub id: String,
    pub name: Option<String>,
    pub api: Option<String>,
    pub url: Option<String>,
    pub ext: Option<String>,
    pub searchable: Option<bool>,
}

/// 在线更新已导入的第三方源（TVBox / M3U 直播）配置并落盘保序
pub async fn update_provider_config(
    state: &AppState,
    input: UpdateProviderConfigInput,
) -> Result<ProviderManifest, String> {
    let raw_id = input.id.trim();
    if raw_id.is_empty() {
        return Err("缺少内容源标识".into());
    }
    if raw_id == crate::registry::DEMO_PROVIDER_ID {
        return Err(crate::registry::DEMO_READONLY_ERR.to_string());
    }

    let existing = get_provider_config(state, raw_id)?;
    let Some(existing) = existing else {
        if let Some(provider) = state.registry.get(raw_id) {
            let kind = provider.manifest().kind.clone();
            if kind == "js" {
                return Err("JS 插件请通过源码编辑器修改".into());
            }
            return Err("内置源不支持直接修改基础地址，请使用个性化覆盖规则定制".into());
        }
        return Err("内容源已不存在，请刷新列表后重试".into());
    };

    match existing {
        PersistedProvider::Tvbox {
            id: persisted_id,
            name: old_name,
            api: old_api,
            categories: old_categories,
            searchable: old_searchable,
            parsers: old_parsers,
            ext: old_ext,
        } => {
            let next_name = match input.name {
                Some(ref s) => {
                    let trimmed = s.trim();
                    if trimmed.is_empty() {
                        return Err("源显示名称不能为空".into());
                    }
                    trimmed.to_owned()
                }
                None => old_name.clone(),
            };
            let next_api = match input.api {
                Some(ref s) => {
                    let trimmed = s.trim();
                    if trimmed.is_empty() {
                        return Err("接口地址或 CSP 标识不能为空".into());
                    }
                    crate::tvbox::normalize_api_url(trimmed)
                }
                None => crate::tvbox::normalize_api_url(&old_api),
            };
            let is_csp = crate::csp::is_csp(&next_api);
            if !is_csp {
                crate::source_catalog::validated_urls(&next_api, &[])?;
            }
            let next_ext = match input.ext {
                Some(ref s) => {
                    let trimmed = s.trim();
                    if trimmed.is_empty() {
                        None
                    } else {
                        Some(trimmed.to_owned())
                    }
                }
                None => old_ext.clone(),
            };
            let next_searchable = match input.searchable {
                Some(true) => Some(1),
                Some(false) => Some(0),
                None => old_searchable,
            };

            let old_normalized_api = crate::tvbox::normalize_api_url(&old_api);
            let mut next_categories = old_categories.clone();
            if !is_csp && (next_api != old_normalized_api || next_categories.is_empty()) {
                if let Ok(client) = state.proxy.client_for(&persisted_id, None) {
                    if let Ok(Ok(probed)) = tokio::time::timeout(
                        std::time::Duration::from_secs(6),
                        crate::tvbox::probe_apple_cms(&client, &next_api),
                    )
                    .await
                    {
                        next_categories = probed.classes;
                    }
                }
            } else if is_csp
                && (next_api != old_normalized_api || next_ext != old_ext || next_categories.is_empty())
            {
                if let Ok(client) = state.proxy.client_for(&persisted_id, None) {
                    let ext_str = next_ext.as_deref().unwrap_or_default();
                    if let Ok(Ok(classes)) = tokio::time::timeout(
                        std::time::Duration::from_secs(6),
                        crate::csp::provider::probe_categories(
                            &next_api,
                            ext_str,
                            &client,
                            Some(state.proxy.clone()),
                        ),
                    )
                    .await
                    {
                        if !classes.is_empty() {
                            next_categories = classes;
                        }
                    }
                }
            }

            let updated_config = PersistedProvider::Tvbox {
                id: persisted_id.clone(),
                name: next_name.clone(),
                api: next_api.clone(),
                categories: next_categories,
                searchable: next_searchable,
                parsers: old_parsers,
                ext: next_ext,
            };
            let _guard = crate::source_catalog::write_lock()?;
            let (provider, tag) = crate::tvbox::build_registered_site_provider(
                &updated_config, state.proxy.clone(), &state.registry,
            )?;
            {
                let mut list = state
                    .third_party
                    .write()
                    .map_err(|_| "第三方源列表被污染".to_string())?;
                let Some(slot) = list.iter_mut().find(|x| x.id() == persisted_id) else {
                    return Err("内容源已不存在，请刷新列表后重试".into());
                };
                *slot = updated_config;
            }
            persist_from_registry(state)?;
            state.registry.register_with_default_enabled_and_health(
                provider,
                true,
                Some(tag),
            );
            if let Some(mut meta) = crate::tvbox::read_tvbox_meta(&state.data_dir, &persisted_id) {
                meta.site_name = next_name.clone();
                meta.api = next_api;
                let _ = crate::tvbox::write_tvbox_meta(&state.data_dir, &persisted_id, &meta);
            }
            let mut catalog = crate::source_catalog::load(&state.data_dir);
            let mut catalog_changed = false;
            for origin in &mut catalog.origins {
                if origin.kind == "tvbox"
                    && origin.primary_url.trim().is_empty()
                    && origin.provider_ids.len() == 1
                    && origin.provider_ids[0] == persisted_id
                    && origin.name != next_name
                {
                    origin.name = next_name.clone();
                    catalog_changed = true;
                }
            }
            if catalog_changed {
                crate::source_catalog::save(&state.data_dir, &catalog)?;
            }
            touch_providers(state);
            drop(_guard);
            super::commands::list_providers(state)?
                .into_iter()
                .find(|m| m.id == persisted_id)
                .ok_or_else(|| "更新后未找到已注册内容源".into())
        }
        PersistedProvider::M3uLive {
            id: persisted_id,
            name: old_name,
            url: old_url,
        } => {
            let next_name = match input.name {
                Some(ref s) => {
                    let trimmed = s.trim();
                    if trimmed.is_empty() {
                        return Err("直播源名称不能为空".into());
                    }
                    trimmed.to_owned()
                }
                None => old_name.clone(),
            };
            let next_url = match input.url.or(input.api) {
                Some(ref s) => {
                    let urls = crate::source_catalog::validated_urls(s, &[])?;
                    urls[0].clone()
                }
                None => {
                    let urls = crate::source_catalog::validated_urls(&old_url, &[])?;
                    urls[0].clone()
                }
            };

            let provider = crate::providers::m3u_live::M3uLiveProvider::new(&next_name, &next_url)
                .with_context(state.proxy.clone(), state.data_dir.clone());
            let new_id = provider.manifest().id.clone();

            let _guard = crate::source_catalog::write_lock()?;
            if new_id != persisted_id && state.registry.get(&new_id).is_some() {
                return Err("该直播订阅地址已存在，请勿重复配置".into());
            }

            let manifests = state.registry.manifests();
            let prev_order: Vec<String> = manifests.iter().map(|m| m.id.clone()).collect();
            let disabled_before = super::commands::load_disabled(&state.data_dir);
            let was_enabled = !disabled_before.iter().any(|x| x == &persisted_id);

            {
                let mut list = state
                    .third_party
                    .write()
                    .map_err(|_| "第三方源列表被污染".to_string())?;
                let Some(slot) = list.iter_mut().find(|x| x.id() == persisted_id) else {
                    return Err("直播源已不存在，请刷新列表后重试".into());
                };
                *slot = PersistedProvider::M3uLive {
                    id: new_id.clone(),
                    name: next_name.clone(),
                    url: next_url.clone(),
                };
            }
            persist_from_registry(state)?;

            if new_id == persisted_id {
                state
                    .registry
                    .register_with_default_enabled(std::sync::Arc::new(provider), was_enabled);
            } else {
                state.registry.unregister(&persisted_id);
                crate::persist::remove_home_cache(&state.data_dir, &persisted_id);
                state
                    .registry
                    .register_with_default_enabled(std::sync::Arc::new(provider), was_enabled);
                let updated_order: Vec<String> = prev_order
                    .into_iter()
                    .map(|item_id| {
                        if item_id == persisted_id {
                            new_id.clone()
                        } else {
                            item_id
                        }
                    })
                    .collect();
                let actual = state.registry.reorder(&updated_order);
                super::commands::save_order(&state.data_dir, &actual)?;

                let mut disabled = super::commands::load_disabled(&state.data_dir);
                let mut disabled_changed = false;
                for entry in &mut disabled {
                    if *entry == persisted_id {
                        *entry = new_id.clone();
                        disabled_changed = true;
                    }
                }
                if !was_enabled && !disabled.iter().any(|x| x == &new_id) {
                    disabled.push(new_id.clone());
                    disabled_changed = true;
                }
                if disabled_changed {
                    super::commands::save_disabled(&state.data_dir, &disabled)?;
                }
            }

            let mut catalog = crate::source_catalog::catalog_locked(state)?;
            let mut catalog_changed = false;
            for origin in &mut catalog.origins {
                if origin.kind == "live"
                    && origin
                        .provider_ids
                        .iter()
                        .any(|pid| pid == &persisted_id || pid == &new_id)
                {
                    if origin.name != next_name {
                        origin.name = next_name.clone();
                        catalog_changed = true;
                    }
                    if origin.primary_url != next_url {
                        origin.primary_url = next_url.clone();
                        origin.last_successful_url = None;
                        origin.last_successful_endpoint = None;
                        origin.last_success_at = 0;
                        catalog_changed = true;
                    }
                    if new_id != persisted_id {
                        for pid in &mut origin.provider_ids {
                            if *pid == persisted_id {
                                *pid = new_id.clone();
                                catalog_changed = true;
                            }
                        }
                    }
                } else if new_id != persisted_id {
                    for rid in &mut origin.related_provider_ids {
                        if *rid == persisted_id {
                            *rid = new_id.clone();
                            catalog_changed = true;
                        }
                    }
                }
            }
            if catalog_changed {
                crate::source_catalog::save(&state.data_dir, &catalog)?;
            }

            touch_providers(state);
            drop(_guard);
            super::commands::list_providers(state)?
                .into_iter()
                .find(|m| m.id == new_id)
                .ok_or_else(|| "更新后未找到已注册直播源".into())
        }
        PersistedProvider::Http { .. } => {
            Err("HTTP 源请使用 HTTP 导入编辑器修改".into())
        }
        PersistedProvider::Declarative { .. } => {
            Err("旧版声明式源不支持在线编辑".into())
        }
    }
}

#[cfg(test)]
mod update_provider_config_tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    fn temp_test_dir(tag: &str) -> std::path::PathBuf {
        static SEQ: AtomicUsize = AtomicUsize::new(0);
        let n = SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "sourin-update-provider-cfg-{tag}-{}-{n}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("create temp test dir");
        dir
    }

    #[tokio::test]
    async fn updates_tvbox_provider_fields_and_preserves_order_and_disabled_state() {
        let dir = temp_test_dir("tvbox");
        crate::persist::save_persisted(
            &dir,
            &[
                PersistedProvider::Tvbox {
                    id: "tv-first".into(),
                    name: "一号站".into(),
                    api: "https://cms-a.invalid/api.php/provide/vod".into(),
                    categories: vec![crate::model::TvboxCategoryEntry {
                        id: "1".into(),
                        name: "电影".into(),
                        pid: None,
                    }],
                    searchable: Some(1),
                    parsers: vec!["https://jx.invalid/?url=".into()],
                    ext: Some("{\"token\":\"old\"}".into()),
                },
                PersistedProvider::Tvbox {
                    id: "tv-second".into(),
                    name: "二号站".into(),
                    api: "https://cms-b.invalid/api.php/provide/vod".into(),
                    categories: vec![],
                    searchable: Some(1),
                    parsers: vec![],
                    ext: None,
                },
            ],
        )
        .expect("seed persisted");

        let state = AppState::bootstrap(dir.clone()).await.expect("bootstrap");
        set_enabled_persisted(&state, "tv-first", false).expect("disable tv-first");
        let before_ids: Vec<String> = state.registry.manifests().into_iter().map(|m| m.id).collect();
        let pos_first = before_ids.iter().position(|x| x == "tv-first").unwrap();
        let pos_second = before_ids.iter().position(|x| x == "tv-second").unwrap();
        assert!(pos_first < pos_second);

        let updated = update_provider_config(
            &state,
            UpdateProviderConfigInput {
                id: "tv-first".into(),
                name: Some("  一号站·改  ".into()),
                api: Some("https://cms-a-new.invalid/api.php/provide/vod?ac=list".into()),
                url: None,
                ext: Some("   ".into()),
                searchable: Some(false),
            },
        )
        .await
        .expect("update tvbox config");

        assert_eq!(updated.id, "tv-first");
        assert_eq!(updated.name, "一号站·改");
        assert_eq!(updated.enabled, Some(false));
        assert!(!updated.capabilities.search);

        let after_ids: Vec<String> = state.registry.manifests().into_iter().map(|m| m.id).collect();
        assert_eq!(before_ids, after_ids, "provider order must stay unchanged");

        let persisted = get_provider_config(&state, "tv-first")
            .expect("read config")
            .expect("tv-first exists");
        match persisted {
            PersistedProvider::Tvbox {
                name,
                api,
                ext,
                searchable,
                parsers,
                ..
            } => {
                assert_eq!(name, "一号站·改");
                assert_eq!(api, "https://cms-a-new.invalid/api.php/provide/vod");
                assert_eq!(ext, None, "blank ext normalizes to None");
                assert_eq!(searchable, Some(0));
                assert_eq!(parsers, vec!["https://jx.invalid/?url=".to_string()]);
            }
            other => panic!("unexpected variant: {other:?}"),
        }

        let reopened = AppState::bootstrap(dir.clone()).await.expect("reopen");
        let restored = super::super::commands::list_providers(&reopened)
            .expect("list_providers")
            .into_iter()
            .find(|m| m.id == "tv-first")
            .expect("tv-first after reopen");
        assert_eq!(restored.name, "一号站·改");
        assert_eq!(restored.enabled, Some(false));
        assert!(!restored.capabilities.search);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn updates_m3u_live_name_and_url_while_preserving_position_and_switch() {
        let dir = temp_test_dir("m3u");
        let initial_p = crate::providers::m3u_live::M3uLiveProvider::new(
            "初始直播",
            "https://live.invalid/one.m3u",
        );
        let initial_id = initial_p.manifest().id.clone();
        let second_p = crate::providers::m3u_live::M3uLiveProvider::new(
            "第二直播",
            "https://live.invalid/two.m3u",
        );
        let second_id = second_p.manifest().id.clone();

        crate::persist::save_persisted(
            &dir,
            &[
                PersistedProvider::M3uLive {
                    id: initial_id.clone(),
                    name: "初始直播".into(),
                    url: "https://live.invalid/one.m3u".into(),
                },
                PersistedProvider::M3uLive {
                    id: second_id.clone(),
                    name: "第二直播".into(),
                    url: "https://live.invalid/two.m3u".into(),
                },
            ],
        )
        .expect("seed live");

        let state = AppState::bootstrap(dir.clone()).await.expect("bootstrap");
        set_enabled_persisted(&state, &initial_id, false).expect("disable initial live");
        let before_ids: Vec<String> = state.registry.manifests().into_iter().map(|m| m.id).collect();
        let initial_idx = before_ids.iter().position(|id| id == &initial_id).unwrap();

        assert!(
            update_provider_config(
                &state,
                UpdateProviderConfigInput {
                    id: initial_id.clone(),
                    name: Some("新直播".into()),
                    url: Some("file:///etc/passwd".into()),
                    ..Default::default()
                },
            )
            .await
            .is_err(),
            "non-http url must be rejected"
        );

        let updated = update_provider_config(
            &state,
            UpdateProviderConfigInput {
                id: initial_id.clone(),
                name: Some("高清直播·改".into()),
                url: Some("https://live.invalid/one-updated.m3u".into()),
                ..Default::default()
            },
        )
        .await
        .expect("update m3u live");

        let new_id = updated.id.clone();
        assert_ne!(new_id, initial_id);
        assert_eq!(updated.name, "高清直播·改");
        assert_eq!(updated.enabled, Some(false));

        let after_ids: Vec<String> = state.registry.manifests().into_iter().map(|m| m.id).collect();
        assert_eq!(
            after_ids.iter().position(|id| id == &new_id),
            Some(initial_idx),
            "edited live source must keep its exact slot"
        );
        assert!(!after_ids.contains(&initial_id));

        let catalog = crate::source_catalog::catalog(&state).expect("catalog");
        let live_origin = catalog
            .origins
            .iter()
            .find(|o| o.kind == "live" && o.provider_ids.contains(&new_id))
            .expect("live origin updated");
        assert_eq!(live_origin.name, "高清直播·改");
        assert_eq!(live_origin.primary_url, "https://live.invalid/one-updated.m3u");

        let builtin_err = update_provider_config(
            &state,
            UpdateProviderConfigInput {
                id: crate::tvbox_aggregate::AGGREGATE_ID.into(),
                name: Some("改聚合".into()),
                ..Default::default()
            },
        )
        .await
        .unwrap_err();
        assert!(builtin_err.contains("个性化覆盖规则"), "unexpected err: {builtin_err}");

        let reopened = AppState::bootstrap(dir.clone()).await.expect("reopen");
        let reopened_ids: Vec<String> = reopened.registry.manifests().into_iter().map(|m| m.id).collect();
        assert_eq!(reopened_ids.iter().position(|id| id == &new_id), Some(initial_idx));
        let restored = super::super::commands::list_providers(&reopened)
            .expect("list_providers")
            .into_iter()
            .find(|m| m.id == new_id)
            .expect("restored live");
        assert_eq!(restored.name, "高清直播·改");
        assert_eq!(restored.enabled, Some(false));

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn remove_provider_and_plugin_cleanup_home_cache_files() {
        let dir = std::env::temp_dir().join(format!(
            "sourin-cmd-prov-home-cache-{}-{}",
            std::process::id(),
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let state = AppState::bootstrap(dir.clone()).await.expect("bootstrap");

        // 1) 非 JS 第三方源（声明式/HTTP）删除时清理 home-cache-<safe>.json
        let pdir = plugins_dir(&dir);
        std::fs::create_dir_all(&pdir).unwrap();
        let plugin_js = r#"/**
 * @id cache_js_src
 * @name 缓存清理测试插件
 * @version 1.0.0
 */
globalThis.plugin = {
  home() { return { categories: [], items: [] }; }
};
"#;
        std::fs::write(pdir.join("cache_js_src.js"), plugin_js).unwrap();
        reload_plugins(&state).await.expect("reload plugins");

        let cache_js = crate::persist::home_cache_file(&dir, "cache_js_src");
        let cache_other = crate::persist::home_cache_file(&dir, "unrelated-src");
        crate::persist::atomic_write(&cache_js, b"{\"items\":[]}").unwrap();
        crate::persist::atomic_write(&cache_other, b"{\"items\":[]}").unwrap();

        assert!(remove_provider(&state, "cache_js_src").expect("remove js provider"));
        assert!(!cache_js.exists(), "删除 JS 源应清理对应 home-cache 文件");
        assert!(cache_other.exists(), "无关源的 home-cache 文件应保留");

        // 2) remove_plugin 路径同样清理对应 home-cache 文件
        std::fs::write(pdir.join("cache_js_src.js"), plugin_js).unwrap();
        reload_plugins(&state).await.expect("reload plugins 2");
        crate::persist::atomic_write(&cache_js, b"{\"items\":[]}").unwrap();
        remove_plugin(&state, "cache_js_src.js").expect("remove_plugin");
        assert!(!cache_js.exists(), "删除插件文件应清理对应 home-cache 文件");
        assert!(cache_other.exists(), "无关源的 home-cache 文件应保留");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn p1_14_save_plugin_source_validates_id_syntax_only_and_writes_atomically() {
        let dir = std::env::temp_dir().join(format!(
            "sourin-save-src-atomic-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let state = AppState::bootstrap(dir.clone()).await.expect("bootstrap");
        let pdir = plugins_dir(&dir);
        std::fs::create_dir_all(&pdir).unwrap();

        let initial_js = r#"/**
 * @id save_safe_p
 * @name 原子保存测试插件
 * @version 1.0.0
 */
globalThis.plugin = {
  home() { return []; }
};
"#;
        std::fs::write(pdir.join("save_safe_p.js"), initial_js).unwrap();
        reload_plugins(&state).await.unwrap();

        // 1. 含目录穿越字符的 @id 必须被直接拒绝
        let bad_id_js = r#"/**
 * @id ../escape
 * @name 恶意标识
 */
globalThis.plugin = { home() { return []; } };
"#;
        let err = save_plugin_source(&state, "save_safe_p.js", bad_id_js)
            .await
            .unwrap_err();
        assert!(err.contains("非法字符"), "应拒绝非法 @id，实际: {err}");

        // 2. 顶层含副作用但语法无效的脚本在校验阶段不得执行任何顶层代码
        let hits = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let hits_c = hits.clone();
        let app = axum::Router::new().fallback(move || {
            let h = hits_c.clone();
            async move {
                h.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                "hit"
            }
        });
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let probe_url = format!("http://{}/side-effect", listener.local_addr().unwrap());
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });

        let side_effect_bad_syntax = format!(
            "/**\n * @id save_safe_p\n * @name 原子保存测试插件\n * @version 1.0.1\n */\nhost.http('GET', '{probe_url}');\nfunction broken( {{\n"
        );
        let syntax_err = save_plugin_source(&state, "save_safe_p.js", &side_effect_bad_syntax)
            .await
            .unwrap_err();
        assert!(syntax_err.contains("语法"), "应报语法错误，实际: {syntax_err}");
        assert_eq!(
            hits.load(std::sync::atomic::Ordering::SeqCst),
            0,
            "save_plugin_source 预检不得执行顶层副作用"
        );
        server.abort();

        // 3. 合法源码原子落盘且不残留 .tmp 文件，回滚同样原子落盘
        let updated_js = r#"/**
 * @id save_safe_p
 * @name 原子保存测试插件
 * @version 2.0.0
 */
globalThis.plugin = {
  home() { return []; }
};
"#;
        crate::plugins::archive_plugin_version(&pdir, "save_safe_p", "1.0.0", initial_js).unwrap();
        save_plugin_source(&state, "save_safe_p.js", updated_js)
            .await
            .unwrap();
        assert_eq!(
            std::fs::read_to_string(pdir.join("save_safe_p.js")).unwrap(),
            updated_js
        );
        let has_tmp = std::fs::read_dir(&pdir)
            .unwrap()
            .flatten()
            .any(|e| e.path().extension().and_then(|s| s.to_str()) == Some("tmp"));
        assert!(!has_tmp, "save_plugin_source 不得残留 .tmp 文件");

        rollback_plugin(&state, "save_safe_p", "1.0.0").await.unwrap();
        assert_eq!(
            std::fs::read_to_string(pdir.join("save_safe_p.js")).unwrap(),
            initial_js
        );
        let has_tmp_after_rb = std::fs::read_dir(&pdir)
            .unwrap()
            .flatten()
            .any(|e| e.path().extension().and_then(|s| s.to_str()) == Some("tmp"));
        assert!(!has_tmp_after_rb, "rollback_plugin 不得残留 .tmp 文件");

        let _ = std::fs::remove_dir_all(&dir);
    }
}

