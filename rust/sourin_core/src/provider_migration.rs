// ═══════════════════════════════════════════════════════════════════════
//  一次性数据迁移：把"被自动化停用、但本身能搜索"的源恢复启用
// ═══════════════════════════════════════════════════════════════════════
//
// # 为什么需要它（真读数，2026-10-29）
//
// ```text
// 逐个源直测（绕过聚合）：注册 98 个源 ⇒ **50 个能搜到「老舅」**、46 个报错、2 个空。
// 而聚合「全部」只扇出 47 个候选、14 个有结果 —— 差的 51 个 id 躺在
// `disabled-providers.json` 里（此处只列**类目**，不逐字列源 id ——
// 本仓规矩：仓库里不许出现具体视频网站/频道名，见 test/t98_no_site_names_test.dart）：
// api 系 / bfzyapi 系 / cj 系 / caiji 系 / ffzy 系 / 直播频道型 / 某弹幕站 /
// hongniuzy2 / jszyapi 系 / sdzyapi / suoniapi 系 / tyyszy / 数字编号源 …
//
// 这些**不是用户一个个点掉的**：是整个文件夹一次写进去的（导入/整顿那几轮自动化产物）。
// 后果：原版「全部」= 配置里所有站点都扇出（原版没有列表启用这个概念），
//       而我们这边"被自动化关掉"的源连搜索都不参与 ⇒ 与 Owner 要求的"75 个源"差了 28 个。
// ```
//
// # 为什么用"一次性迁移"而不是改聚合的选择规则
//
// ```text
// 试过在 `enabled_children` 里忽略停用（直接 `manifests()`）：扇出立刻变 98、结果 50，
// 但把既有纪律 R2-B「用户显式停用就不搜」一起推翻了，4 个门禁当场变红。
// 那条纪律是**用户意图**（首页关了、搜索还能搜出来 = bug），不能为了数字好看破坏。
// ⇒ 正确做法：**修数据**。把"自动化写进去、且本身可搜索"的源摘出来，
//   用户之后手动停用的照旧生效（迁移只跑一次）。
// ```
//
// # 幂等与安全
//
// ```text
// · 标记文件 `provider-migration.json` 记 `restore_searchable_v1: true`；
//   跑过一次就不再跑 ⇒ 用户下次手停的源不会被"复活"。
// · 不可搜索的源（直播/豆瓣/网盘/短视频）**不动**：它们留在停用列表里，
//   因为扇出它们只会得到 `Unsupported`（探针实测）。
// · 写盘失败只 log::warn，不阻断启动（源少几个比应用起不来好）。
// ```

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::Path;

use crate::model::{PersistedProvider, ProviderManifest};

/// 迁移标记文件名
const MARKER: &str = "provider-migration.json";

/// 标记里的键（版本化：将来再加迁移就加新键）
const KEY: &str = "restore_searchable_v1";
const DEDUPE_TVBOX_V1_KEY: &str = "dedupe_tvbox_v1";
const BUILTIN_DOUBAN_ID: &str = "csp-douban";

fn is_migration_done(data_dir: &Path, key: &str) -> bool {
    let marker = data_dir.join(MARKER);
    std::fs::read_to_string(&marker)
        .ok()
        .and_then(|s| serde_json::from_str::<serde_json::Value>(&s).ok())
        .and_then(|v| v.get(key).and_then(|b| b.as_bool()))
        .unwrap_or(false)
}

fn mark_migration_done(data_dir: &Path, key: &str) -> Result<(), String> {
    let marker = data_dir.join(MARKER);
    let mut value = std::fs::read_to_string(&marker)
        .ok()
        .and_then(|text| serde_json::from_str::<serde_json::Value>(&text).ok())
        .and_then(|value| value.as_object().cloned())
        .unwrap_or_default();
    value.insert(key.into(), serde_json::Value::Bool(true));
    let temporary = marker.with_extension("json.tmp");
    std::fs::write(&temporary, serde_json::Value::Object(value).to_string())
        .map_err(|error| format!("保存迁移标记失败：{error}"))?;
    std::fs::rename(temporary, marker)
        .map_err(|error| format!("替换迁移标记失败：{error}"))
}

/// A later explicit source selection supersedes this historical restore.
/// Record completion without enabling anything, including on the next restart.
pub fn preserve_current_selection(data_dir: &Path) -> Result<(), String> {
    mark_migration_done(data_dir, KEY)
}

/// 纯函数：给定"当前停用列表"和"可搜索源 id 集合"，算出恢复后应该留下的列表
///
/// # 返回
/// `(留下的停用列表, 被恢复的 id 列表)`
///
/// # 为什么要拆成纯函数
/// ```text
/// 这个迁移只跑一次，如果写错就再也没机会纠正（标记已落）。
/// 纯函数可以在门禁里穷举：可搜索的摘掉、不可搜索的保留、未注册的 id 原样保留。
/// ```
pub fn plan_restore(disabled: &[String], searchable: &HashSet<String>) -> (Vec<String>, Vec<String>) {
    let mut keep = Vec::with_capacity(disabled.len());
    let mut restored = Vec::new();
    for id in disabled {
        if id != crate::registry::DEMO_PROVIDER_ID && searchable.contains(id) {
            restored.push(id.clone());
        } else {
            keep.push(id.clone());
        }
    }
    (keep, restored)
}

/// 执行一次迁移（有标记就跳过）。返回被恢复的源数（`None` = 本次未执行）
pub fn run_once(data_dir: &Path, manifests: &[ProviderManifest]) -> Option<usize> {
    if is_migration_done(data_dir, KEY) {
        return None;
    }

    let searchable: HashSet<String> = manifests
        .iter()
        .filter(|m| m.capabilities.search)
        .map(|m| m.id.clone())
        .collect();
    let disabled = crate::commands::load_disabled(data_dir);
    let (keep, restored) = plan_restore(&disabled, &searchable);

    if !restored.is_empty() {
        if let Err(e) = crate::commands::save_disabled(data_dir, &keep) {
            log::warn!(
                "[provider-migration] 恢复 {} 个可搜索源失败（不阻断启动）：{e}",
                restored.len()
            );
            return None;
        }
        log::warn!(
            "[provider-migration] 一次性迁移：恢复 {} 个被自动化停用的可搜索源（保留 {} 个停用）：{:?}",
            restored.len(),
            keep.len(),
            restored
        );
    }

    // 落标记（即使没有要恢复的也落，避免每次启动都扫一遍）
    if let Err(e) = mark_migration_done(data_dir, KEY) {
        log::warn!("[provider-migration] 写迁移标记失败：{e}");
    }
    Some(restored.len())
}

fn has_numeric_copy_suffix(id: &str) -> bool {
    let Some((_, suffix)) = id.rsplit_once('-') else {
        return false;
    };
    !suffix.is_empty() && suffix.bytes().all(|b| b.is_ascii_digit())
}

/// 存量重复 TVBox 子源及持久化豆瓣源的一次性幂等收敛迁移（dedupe_tvbox_v1）。
///
/// 仅读写持久化配置文件与内存注册表，不改写 SQLite 历史库。
/// 返回被合并移除的重复源数量（`None` = 标记已存在，本次跳过）。
pub fn run_dedupe_tvbox_v1(
    data_dir: &Path,
    registry: &crate::registry::Registry,
    persisted: &mut Vec<PersistedProvider>,
    referenced_providers: &HashSet<String>,
) -> Option<usize> {
    if is_migration_done(data_dir, DEDUPE_TVBOX_V1_KEY) {
        return None;
    }

    let mut metas = crate::tvbox::load_tvbox_metas(data_dir);
    let mut disabled = crate::commands::load_disabled(data_dir);
    let mut aggregate = crate::tvbox_aggregate::load(data_dir);
    let mut catalog = crate::source_catalog::load(data_dir);
    let mut order = crate::commands::load_order(data_dir);
    let mut aliases = crate::persist::load_provider_aliases(data_dir);

    let disabled_set: HashSet<String> = disabled.iter().cloned().collect();
    let explicit_agg = aggregate.site_selection_explicit || !aggregate.enabled_site_ids.is_empty();
    let agg_enabled_set: HashSet<String> = aggregate.enabled_site_ids.iter().cloned().collect();
    let is_enabled_before = |id: &str| -> bool {
        !disabled_set.contains(id) && (!explicit_agg || agg_enabled_set.contains(id))
    };

    // 按精确站点指纹把全部持久化 TVBox 子源分组（BTreeMap 保证顺序稳定）。
    let mut groups: BTreeMap<String, Vec<String>> = BTreeMap::new();
    for row in persisted.iter() {
        if let PersistedProvider::Tvbox { id, api, ext, .. } = row {
            let rule_url = metas.get(id).and_then(|m| m.rule_url.as_deref());
            let fp = crate::tvbox::canonical_site_fingerprint(api, ext.as_deref(), rule_url);
            groups.entry(fp).or_default().push(id.clone());
        }
    }

    let mut alias_updates: HashMap<String, String> = HashMap::new();
    let mut removed_ids: HashSet<String> = HashSet::new();
    let mut force_enable: HashSet<String> = HashSet::new();
    let mut force_disable: HashSet<String> = HashSet::new();
    let mut meta_changed = false;

    for (fp, mut members) in groups {
        members.sort();
        members.dedup();
        if fp == "csp|Douban" {
            // 所有持久化 csp_Douban 条目统一收敛到内置 csp-douban；
            // 只要残留条目里有任一启用就启用 csp-douban，全部停用则保留停用。
            let any_enabled = members.iter().any(|id| is_enabled_before(id));
            if any_enabled {
                force_enable.insert(BUILTIN_DOUBAN_ID.to_string());
            } else if !members.is_empty() {
                force_disable.insert(BUILTIN_DOUBAN_ID.to_string());
            }
            for old_id in members {
                if old_id != BUILTIN_DOUBAN_ID {
                    alias_updates.insert(old_id.clone(), BUILTIN_DOUBAN_ID.to_string());
                }
                removed_ids.insert(old_id.clone());
                if metas.remove(&old_id).is_some() {
                    meta_changed = true;
                }
            }
            continue;
        }

        if members.len() < 2 {
            continue;
        }

        // 主 ID 优先级：被收藏/历史/追更引用 > 无 -N 后缀 > 当前已启用 > 最早安装 > 字典序最小。
        members.sort_by(|a, b| {
            let a_ref = referenced_providers.contains(a);
            let b_ref = referenced_providers.contains(b);
            let a_plain = !has_numeric_copy_suffix(a);
            let b_plain = !has_numeric_copy_suffix(b);
            let a_en = is_enabled_before(a);
            let b_en = is_enabled_before(b);
            let a_ts = metas
                .get(a)
                .map(|m| if m.installed_at > 0 { m.installed_at } else { i64::MAX })
                .unwrap_or(i64::MAX);
            let b_ts = metas
                .get(b)
                .map(|m| if m.installed_at > 0 { m.installed_at } else { i64::MAX })
                .unwrap_or(i64::MAX);
            b_ref
                .cmp(&a_ref)
                .then_with(|| b_plain.cmp(&a_plain))
                .then_with(|| b_en.cmp(&a_en))
                .then_with(|| a_ts.cmp(&b_ts))
                .then_with(|| a.cmp(b))
        });
        let primary_id = members[0].clone();
        let any_enabled = members.iter().any(|id| is_enabled_before(id));
        if any_enabled {
            force_enable.insert(primary_id.clone());
        } else {
            force_disable.insert(primary_id.clone());
        }

        let mut primary_meta = metas.get(&primary_id).cloned().unwrap_or_default();
        crate::tvbox::ensure_primary_membership(&mut primary_meta, &catalog, &primary_id);

        for dup_id in members.iter().skip(1) {
            alias_updates.insert(dup_id.clone(), primary_id.clone());
            removed_ids.insert(dup_id.clone());
            if let Some(mut dup_meta) = metas.remove(dup_id) {
                crate::tvbox::ensure_primary_membership(&mut dup_meta, &catalog, dup_id);
                for membership in dup_meta.origin_memberships {
                    crate::tvbox::upsert_origin_membership(&mut primary_meta, membership);
                }
            }
        }
        metas.insert(primary_id.clone(), primary_meta);
        meta_changed = true;
    }

    if removed_ids.is_empty() && force_enable.is_empty() && force_disable.is_empty() {
        let _ = mark_migration_done(data_dir, DEDUPE_TVBOX_V1_KEY);
        return Some(0);
    }

    // 1. 清理注册表与持久化第三方源列表。
    for dup_id in &removed_ids {
        if dup_id != BUILTIN_DOUBAN_ID {
            registry.unregister(dup_id);
        }
    }
    persisted.retain(|row| !removed_ids.contains(row.id()));
    if let Err(e) = crate::persist::save_persisted(data_dir, persisted) {
        log::warn!("[provider-migration] 保存去重后的第三方源清单失败：{e}");
        return None;
    }

    // 2. 更新 tvbox-sources.json（保留主实例合并后的 origin_memberships）。
    if meta_changed {
        for dup_id in &removed_ids {
            let _ = crate::tvbox::forget_tvbox_meta(data_dir, dup_id);
        }
        for (pid, meta) in &metas {
            if let Err(e) = crate::tvbox::write_tvbox_meta(data_dir, pid, meta) {
                log::warn!("[provider-migration] 写回合并后的 TVBox 元数据失败（{pid}）：{e}");
            }
        }
    }

    // 3. 更新 disabled-providers.json 与 tvbox-aggregate.json（按组并集）。
    disabled.retain(|id| !removed_ids.contains(id) && !force_enable.contains(id));
    for id in &force_disable {
        if !disabled.contains(id) {
            disabled.push(id.clone());
        }
    }
    if let Err(e) = crate::commands::save_disabled(data_dir, &disabled) {
        log::warn!("[provider-migration] 保存去重后的停用列表失败：{e}");
    }

    if explicit_agg {
        let mut next_enabled = Vec::with_capacity(aggregate.enabled_site_ids.len());
        let mut seen = HashSet::new();
        for id in &aggregate.enabled_site_ids {
            let mapped = alias_updates.get(id).cloned().unwrap_or_else(|| id.clone());
            if force_disable.contains(&mapped) {
                continue;
            }
            if !removed_ids.contains(&mapped) && seen.insert(mapped.clone()) {
                next_enabled.push(mapped);
            }
        }
        for id in &force_enable {
            if seen.insert(id.clone()) {
                next_enabled.push(id.clone());
            }
        }
        aggregate.enabled_site_ids = next_enabled;
        aggregate.hidden_site_ids = crate::tvbox_aggregate::derive_hidden(&aggregate.enabled_site_ids);
        if let Err(e) = crate::tvbox_aggregate::save(data_dir, &aggregate) {
            log::warn!("[provider-migration] 保存去重后的聚合选择失败：{e}");
        }
    }

    // 4. 更新 source-catalog.json：主归属由主实例原父订阅持有，其他父订阅记为 related_provider_ids。
    let mut primary_owner_seen: HashSet<String> = HashSet::new();
    for origin in &mut catalog.origins {
        if origin.kind != "tvbox" {
            continue;
        }
        for pid in &origin.provider_ids {
            if !removed_ids.contains(pid) {
                primary_owner_seen.insert(pid.clone());
            }
        }
    }
    for origin in &mut catalog.origins {
        if origin.kind != "tvbox" {
            continue;
        }
        let mut next_primary = Vec::new();
        let mut next_related = Vec::new();
        let mut p_seen = HashSet::new();
        let mut r_seen = HashSet::new();
        for pid in std::mem::take(&mut origin.provider_ids) {
            if let Some(target) = alias_updates.get(&pid) {
                if target == BUILTIN_DOUBAN_ID {
                    continue;
                }
                if primary_owner_seen.insert(target.clone()) {
                    if p_seen.insert(target.clone()) {
                        next_primary.push(target.clone());
                    }
                } else if r_seen.insert(target.clone()) {
                    next_related.push(target.clone());
                }
            } else if !removed_ids.contains(&pid) && p_seen.insert(pid.clone()) {
                next_primary.push(pid);
            }
        }
        for rid in std::mem::take(&mut origin.related_provider_ids) {
            let mapped = alias_updates.get(&rid).cloned().unwrap_or(rid);
            if mapped == BUILTIN_DOUBAN_ID || removed_ids.contains(&mapped) {
                continue;
            }
            if !p_seen.contains(&mapped) && r_seen.insert(mapped.clone()) {
                next_related.push(mapped);
            }
        }
        origin.provider_ids = next_primary;
        origin.related_provider_ids = next_related;
    }
    if !catalog.origins.is_empty() {
        if let Err(e) = crate::source_catalog::save(data_dir, &catalog) {
            log::warn!("[provider-migration] 保存去重后的源目录失败：{e}");
        }
    }

    // 5. 更新 provider-order.json（把旧 ID 替换为去重后的主 ID）。
    if !order.is_empty() {
        let mut next_order = Vec::with_capacity(order.len());
        let mut seen = HashSet::new();
        for id in order.drain(..) {
            let mapped = alias_updates.get(&id).cloned().unwrap_or(id);
            if seen.insert(mapped.clone()) {
                next_order.push(mapped);
            }
        }
        if let Err(e) = crate::commands::save_order(data_dir, &next_order) {
            log::warn!("[provider-migration] 保存去重后的源顺序失败：{e}");
        }
    }

    // 6. 写入只读别名映射表。
    if !alias_updates.is_empty() {
        for (old_id, primary_id) in &alias_updates {
            aliases.insert(old_id.clone(), primary_id.clone());
        }
        // 折叠链式别名，避免多层跳转。
        let snapshot = aliases.clone();
        for value in aliases.values_mut() {
            *value = crate::persist::resolve_provider_alias_in(&snapshot, value);
        }
        if let Err(e) = crate::persist::save_provider_aliases(data_dir, &aliases) {
            log::warn!("[provider-migration] 写源别名表失败：{e}");
        }
    }

    if let Err(e) = mark_migration_done(data_dir, DEDUPE_TVBOX_V1_KEY) {
        log::warn!("[provider-migration] 写 dedupe_tvbox_v1 标记失败：{e}");
    }
    log::info!(
        "[provider-migration] dedupe_tvbox_v1 完成：合并移除 {} 个重复源",
        removed_ids.len()
    );
    Some(removed_ids.len())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::Capabilities;

    fn manifest(id: &str, search: bool) -> ProviderManifest {
        ProviderManifest {
            id: id.to_string(),
            name: id.to_string(),
            version: "1".into(),
            kind: "tvbox".into(),
            description: None,
            icon: None,
            id_prefixes: Vec::new(),
            capabilities: Capabilities {
                vod: true,
                search,
                ..Default::default()
            },
            hidden: false,
            cover_headers: Vec::new(),
            config: Vec::new(),
            api_version: 1,
            theme_color: None,
            working: true,
            broken_reason: None,
            enabled: None,
        }
    }

    /// ★★★ 只恢复"可搜索"的；不可搜索的（直播/豆瓣/网盘）必须留在停用列表里
    ///
    /// ```text
    /// 注入验证：把 `if searchable.contains(id)` 改成 `if true` ⇒ 本条 FAILED
    ///   （那会把直播/豆瓣也复活，扇出里多 17 条 Unsupported 噪声）。
    /// ```
    ///
    /// ⚠️ 夹具里的源 id 一律用**中性假名**（`live-tv` / `fake-site-b` 等）：
    /// 本仓规矩是"仓库里不许出现具体视频网站/频道名"（见 test/t98_no_site_names_test.dart），
    /// 而这里只是 `plan_restore` 的纯集合夹具，id 换成什么**不影响被测语义**
    /// （被测的是"在 searchable 里的被恢复、不在的被留下"）。
    #[test]
    fn plan_restores_only_searchable() {
        let disabled = vec![
            "api".to_string(),
            "live-tv".to_string(),
            "iptv".to_string(),
            "csp-douban".to_string(),
        ];
        let searchable: HashSet<String> = ["api", "live-tv", "csp-douban"]
            .iter()
            .map(|s| s.to_string())
            .collect();
        // csp-douban 声明 search=true（真机它在 search() 里才拒绝）⇒ 会被恢复 —— 这是已知代价，
        // 由聚合的 fails 暴露出来，不影响"用户手停仍生效"这条纪律。
        let (keep, restored) = plan_restore(&disabled, &searchable);
        assert_eq!(keep, vec!["iptv".to_string()], "★ 不可搜索的必须留下");
        assert_eq!(
            restored,
            vec!["api".to_string(), "live-tv".to_string(), "csp-douban".to_string()]
        );
    }

    /// ★★ 未注册的 id 原样保留（不许把用户的其它停用记录清掉）
    #[test]
    fn plan_keeps_unknown_ids() {
        let disabled = vec!["ghost".to_string(), "api".to_string()];
        let searchable: HashSet<String> = ["api".to_string()].into_iter().collect();
        let (keep, restored) = plan_restore(&disabled, &searchable);
        assert_eq!(keep, vec!["ghost".to_string()]);
        assert_eq!(restored, vec!["api".to_string()]);
    }

    /// ★★★ 迁移只跑一次（标记生效后，用户新停用的源不许被复活）
    #[test]
    fn run_once_respects_marker() {
        let dir = std::env::temp_dir().join(format!(
            "sourin-mig-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        crate::commands::save_disabled(&dir, &["api".to_string(), "iptv".to_string()]).unwrap();
        let manifests = vec![manifest("api", true), manifest("iptv", false)];

        let first = run_once(&dir, &manifests).expect("第一次必须执行");
        assert_eq!(first, 1, "只应恢复 api");
        assert_eq!(crate::commands::load_disabled(&dir), vec!["iptv".to_string()]);

        // 用户之后手动停用 api ⇒ 第二次启动**不许**把它复活
        crate::commands::save_disabled(&dir, &["api".to_string(), "iptv".to_string()]).unwrap();
        assert_eq!(run_once(&dir, &manifests), None, "★ 有标记就跳过");
        assert_eq!(
            crate::commands::load_disabled(&dir),
            vec!["api".to_string(), "iptv".to_string()],
            "★★ 用户手停的必须留在停用列表"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn plan_never_restores_demo_even_when_searchable() {
        let disabled = vec!["demo".to_string(), "alpha".to_string()];
        let searchable: HashSet<String> = ["demo".to_string(), "alpha".to_string()]
            .into_iter()
            .collect();
        let (keep, restored) = plan_restore(&disabled, &searchable);
        assert_eq!(keep, vec!["demo".to_string()]);
        assert_eq!(restored, vec!["alpha".to_string()]);
    }

    fn tmp_migration_dir(tag: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "sourin-dedupe-mig-{tag}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[tokio::test]
    async fn dedupe_tvbox_v1_picks_primary_merges_origins_aliases_and_is_idempotent() {
        std::env::set_var("SOURIN_NO_REMOTE_AUTOSTART", "1");
        let dir = tmp_migration_dir("primary");

        // 写入两条指向同一苹果 CMS 的重复源：alpha-2 被收藏引用，alpha 无后缀未引用 -> alpha-2 应胜出
        let api = "https://dup.example.invalid/api.php/provide/vod";
        let rows = vec![
            PersistedProvider::Tvbox {
                searchable: None,
                id: "alpha".into(),
                name: "甲站".into(),
                api: api.into(),
                categories: vec![],
                parsers: vec![],
                ext: None,
            },
            PersistedProvider::Tvbox {
                searchable: None,
                id: "alpha-2".into(),
                name: "甲站副本".into(),
                api: format!("{api}/?ac=list"),
                categories: vec![],
                parsers: vec![],
                ext: None,
            },
            // 残留持久化豆瓣源（启用）
            PersistedProvider::Tvbox {
                searchable: None,
                id: "csp-douban-legacy".into(),
                name: "豆瓣聚合".into(),
                api: "csp_Douban".into(),
                categories: vec![],
                parsers: vec![],
                ext: None,
            },
        ];
        crate::persist::save_persisted(&dir, &rows).unwrap();

        crate::tvbox::write_tvbox_meta(
            &dir,
            "alpha",
            &crate::tvbox::TvboxSourceMeta {
                source_url: Some("https://sub1.invalid/a.json".into()),
                site_key: "k1".into(),
                site_name: "甲站".into(),
                api: api.into(),
                installed_at: 100,
                ..Default::default()
            },
        )
        .unwrap();
        crate::tvbox::write_tvbox_meta(
            &dir,
            "alpha-2",
            &crate::tvbox::TvboxSourceMeta {
                source_url: Some("https://sub2.invalid/b.json".into()),
                site_key: "k2".into(),
                site_name: "甲站副本".into(),
                api: format!("{api}/?ac=list"),
                installed_at: 200,
                ..Default::default()
            },
        )
        .unwrap();
        crate::tvbox::write_tvbox_meta(
            &dir,
            "csp-douban-legacy",
            &crate::tvbox::TvboxSourceMeta {
                source_url: Some("https://sub1.invalid/a.json".into()),
                site_key: "db".into(),
                site_name: "豆瓣聚合".into(),
                api: "csp_Douban".into(),
                installed_at: 150,
                ..Default::default()
            },
        )
        .unwrap();

        // 给 alpha-2 写入真实 SQLite 观看进度记录；且把 alpha-2 停用、alpha 启用 -> 合并后启用态取并集应启用 alpha-2
        let db = crate::store::Db::open(&dir.join("dsh-media.db")).unwrap();
        db.upsert_progress(&crate::store::Progress {
            key: "alpha-2:vid-1:".into(),
            provider: "alpha-2".into(),
            native_id: "vid-1".into(),
            title: "进度片".into(),
            cover: None,
            episode_id: None,
            episode_title: None,
            position: 60,
            duration: 3600,
            finished: false,
            updated_at: 100,
        })
        .unwrap();
        drop(db);

        // 给主 ID alpha-2 写一份自定义 override 层，验证用旧 ID alpha 查询时走别名回退
        let layer = crate::overrides::OverrideLayer {
            target_id: "alpha-2".into(),
            enabled: true,
            methods: vec![],
            mappings: vec![],
            transforms: vec![crate::overrides::TransformRule::TakeFirst { limit: 10 }],
            js_hook: String::new(),
            note: "alias-test".into(),
        };
        crate::overrides::save_layer(&dir, &layer).unwrap();

        crate::commands::save_disabled(&dir, &["alpha-2".into(), "csp-douban".into()]).unwrap();
        crate::commands::save_order(&dir, &["alpha".into(), "csp-douban-legacy".into()]).unwrap();
        crate::source_catalog::save(
            &dir,
            &crate::source_catalog::SourceCatalog {
                version: 1,
                origins: vec![
                    crate::source_catalog::SourceOrigin {
                        id: "origin-a".into(),
                        name: "订阅A".into(),
                        kind: "tvbox".into(),
                        primary_url: "https://sub1.invalid/a.json".into(),
                        provider_ids: vec!["alpha".into(), "csp-douban-legacy".into()],
                        ..Default::default()
                    },
                    crate::source_catalog::SourceOrigin {
                        id: "origin-b".into(),
                        name: "订阅B".into(),
                        kind: "tvbox".into(),
                        primary_url: "https://sub2.invalid/b.json".into(),
                        provider_ids: vec!["alpha-2".into()],
                        ..Default::default()
                    },
                ],
                groups: vec![],
            },
        )
        .unwrap();

        let state = crate::state::AppState::bootstrap(dir.clone()).await.unwrap();
        // 1. 仅保留主实例 alpha-2 和内置 csp-douban，旧 ID 已卸载且移出 persisted
        assert!(state.registry.get("alpha-2").is_some());
        assert!(state.registry.get("alpha").is_none());
        assert!(state.registry.get("csp-douban").is_some());
        assert!(state.registry.get("csp-douban-legacy").is_none());
        // 2. 启用态取组内并集：alpha-2 与 csp-douban 均应启用
        assert!(crate::commands::get_provider_enabled(&state, "alpha-2").unwrap());
        assert!(crate::commands::get_provider_enabled(&state, "csp-douban").unwrap());
        // 3. 别名映射与回退查询生效
        assert_eq!(crate::persist::resolve_provider_alias(&dir, "alpha"), "alpha-2");
        assert_eq!(
            crate::persist::resolve_provider_alias(&dir, "csp-douban-legacy"),
            "csp-douban"
        );
        assert!(crate::commands::get_provider_enabled(&state, "alpha").unwrap());
        assert!(crate::commands_provider::get_provider_config(&state, "alpha").unwrap().is_some());
        assert!(crate::overrides::load_layer(&dir, "alpha").unwrap().is_some());
        // 4. 多父归属与顺序已收敛
        let meta = crate::tvbox::read_tvbox_meta(&dir, "alpha-2").unwrap();
        assert_eq!(meta.origin_memberships.len(), 2);
        let cat = crate::source_catalog::catalog(&state).unwrap();
        let oa = cat.origins.iter().find(|o| o.id == "origin-a").unwrap();
        let ob = cat.origins.iter().find(|o| o.id == "origin-b").unwrap();
        assert!(ob.provider_ids.contains(&"alpha-2".to_string()));
        assert!(oa.related_provider_ids.contains(&"alpha-2".to_string()));
        assert!(!oa.provider_ids.contains(&"csp-douban-legacy".to_string()));
        assert_eq!(
            crate::commands::load_order(&dir),
            vec!["alpha-2".to_string(), "csp-douban".to_string()]
        );
        drop(state);

        // 5. 二次启动幂等（已落 dedupe_tvbox_v1 标记，不重复跑且状态稳定）
        let mut persisted_again = crate::persist::load_persisted(&dir);
        let reg_again = crate::registry::Registry::new();
        assert_eq!(
            run_dedupe_tvbox_v1(&dir, &reg_again, &mut persisted_again, &HashSet::new()),
            None
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[tokio::test]
    async fn dedupe_tvbox_v1_preserves_disabled_state_when_all_legacy_douban_disabled() {
        std::env::set_var("SOURIN_NO_REMOTE_AUTOSTART", "1");
        let dir = tmp_migration_dir("douban-disabled");
        crate::persist::save_persisted(
            &dir,
            &[PersistedProvider::Tvbox {
                searchable: None,
                id: "csp-douban-old".into(),
                name: "豆瓣旧".into(),
                api: "csp_Douban".into(),
                categories: vec![],
                parsers: vec![],
                ext: None,
            }],
        )
        .unwrap();
        crate::commands::save_disabled(&dir, &["csp-douban-old".into()]).unwrap();

        let state = crate::state::AppState::bootstrap(dir.clone()).await.unwrap();
        assert!(state.registry.get("csp-douban").is_some());
        assert!(state.registry.get("csp-douban-old").is_none());
        assert!(
            !crate::commands::get_provider_enabled(&state, "csp-douban").unwrap(),
            "所有残留 csp_Douban 全停用时应保留停用状态"
        );
        drop(state);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
