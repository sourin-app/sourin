//! User-managed public & private plugin/source registries.
//! Only successful indexes are cached; credentials stay in platform keyring.
use super::github::{
    self, BundleFetchOutcome, FetchOptions, IndexBundle, LinkedRegistryEntry, LiveIndexEntry,
    Plugin, SourceIndexEntry,
};
use super::registry_auth::{self, AuthKind, RegistryAuth};
use crate::state::AppState;
use reqwest::{header, Client, StatusCode, Url};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::future::Future;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::Duration;
use tokio::sync::OnceCell;
use tokio::time::{timeout, Instant};

const FILE: &str = "plugin-registries.json";
const SETTINGS_FILE: &str = "plugin-marketplace-settings.json";
const CACHE_FILE: &str = "plugin-marketplace-cache.json";
const TTL: Duration = Duration::from_secs(300);
const COMMUNITY_TTL: Duration = Duration::from_secs(1800);
const COMMUNITY_DISK_TTL_MS: i64 = 1_800_000;
const COMMUNITY_MAX_REPOS: usize = 16;
const TIMEOUT: Duration = Duration::from_secs(40);
const SEARCH: &str = "https://api.github.com/search/repositories";

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
struct MarketplaceSettings {
    #[serde(default)]
    mirror_prefix: Option<String>,
}

fn load_settings(dir: &Path) -> MarketplaceSettings {
    std::fs::read(dir.join(SETTINGS_FILE))
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or_default()
}

fn save_settings(dir: &Path, settings: &MarketplaceSettings) -> Result<(), String> {
    let body = serde_json::to_string_pretty(settings).map_err(|_| "无法生成市场设置")?;
    super::store_write_atomic(&dir.join(SETTINGS_FILE), &body).map_err(|_| "无法保存市场设置".into())
}

pub(crate) fn current_mirror_prefix(dir: &Path) -> Option<String> {
    load_settings(dir)
        .mirror_prefix
        .filter(|s| !s.trim().is_empty())
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(crate) struct Registry {
    pub(crate) id: String,
    pub(crate) name: String,
    pub(crate) input: String,
    pub(crate) enabled: bool,
    pub(crate) added_at: i64,
    #[serde(default)]
    pub(crate) private: bool,
    #[serde(default)]
    pub(crate) auth_kind: AuthKind,
}

fn load(dir: &Path) -> Result<Vec<Registry>, String> {
    match std::fs::read(dir.join(FILE)) {
        Ok(bytes) => {
            serde_json::from_slice(&bytes).map_err(|_| "插件市场源列表格式不正确".into())
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(_) => Err("无法读取插件市场源列表".into()),
    }
}

fn save(dir: &Path, rows: &[Registry]) -> Result<(), String> {
    let body = serde_json::to_string_pretty(rows).map_err(|_| "无法生成插件市场源列表")?;
    super::store_write_atomic(&dir.join(FILE), &body).map_err(|_| "无法保存插件市场源列表".into())
}

pub(crate) fn find_registry(dir: &Path, id: &str) -> Result<Option<Registry>, String> {
    Ok(load(dir)?.into_iter().find(|r| r.id == id))
}

pub(crate) fn fetch_options_for_registry(
    dir: &Path,
    registry_id: Option<&str>,
) -> Result<FetchOptions, String> {
    let Some(rid) = registry_id.map(str::trim).filter(|s| !s.is_empty()) else {
        return Ok(FetchOptions {
            mirror_prefix: current_mirror_prefix(dir),
            github_api_token: crate::source_discovery::github_search_authorization(),
            ..Default::default()
        });
    };
    if rid.starts_with("community:") {
        return Ok(FetchOptions {
            mirror_prefix: current_mirror_prefix(dir),
            github_api_token: crate::source_discovery::github_search_authorization(),
            ..Default::default()
        });
    }
    let reg = find_registry(dir, rid)?.ok_or("未找到该市场源")?;
    let auth = if reg.private || reg.auth_kind.is_private() {
        let loaded = registry_auth::load(&reg.id)?;
        if !loaded.is_private() {
            return Err("私有市场源缺少访问凭据，请重新配置".into());
        }
        Some(loaded)
    } else {
        None
    };
    Ok(FetchOptions {
        mirror_prefix: if auth.is_some() {
            None
        } else {
            current_mirror_prefix(dir)
        },
        auth,
        github_api_token: crate::source_discovery::github_search_authorization(),
        ..Default::default()
    })
}

/// Sanitized registry summary for diagnostics (strips private inputs and never touches credentials).
pub(crate) fn diagnostic_summary(dir: &Path) -> Value {
    let rows = load(dir).unwrap_or_default();
    let public_count = rows.iter().filter(|r| !r.private).count();
    let private_count = rows.iter().filter(|r| r.private).count();
    json!({
        "total": rows.len(),
        "public": public_count,
        "private": private_count,
        "mirrorConfigured": current_mirror_prefix(dir).is_some(),
    })
}

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
struct DiskCache {
    #[serde(default)]
    community_updated_at: i64,
    #[serde(default)]
    community: Vec<Plugin>,
    #[serde(default)]
    community_bundle: IndexBundle,
    #[serde(default)]
    registries: HashMap<String, Vec<Plugin>>,
    #[serde(default)]
    registry_bundles: HashMap<String, IndexBundle>,
}

static DISK_CACHE_LOCK: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));

fn load_disk_cache_unlocked(dir: &Path) -> DiskCache {
    std::fs::read(dir.join(CACHE_FILE))
        .ok()
        .and_then(|bytes| serde_json::from_slice::<DiskCache>(&bytes).ok())
        .unwrap_or_default()
}

fn save_disk_cache_unlocked(dir: &Path, cache: &DiskCache) {
    if let Ok(body) = serde_json::to_string_pretty(cache) {
        let _ = std::fs::create_dir_all(dir);
        let _ = super::store_write_atomic(&dir.join(CACHE_FILE), &body);
    }
}

fn load_disk_cache(dir: &Path) -> DiskCache {
    let _guard = DISK_CACHE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    load_disk_cache_unlocked(dir)
}

fn update_disk_cache<F>(dir: &Path, mutate: F)
where
    F: FnOnce(&mut DiskCache) -> bool,
{
    let _guard = DISK_CACHE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let mut disk = load_disk_cache_unlocked(dir);
    if mutate(&mut disk) {
        save_disk_cache_unlocked(dir, &disk);
    }
}

/// 清除扩展市场磁盘缓存与进程内缓存（持 `DISK_CACHE_LOCK` 防止与后台刷新并发撕裂）。
pub fn clear_marketplace_cache(data_dir: &std::path::Path) {
    let _guard = DISK_CACHE_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let path = data_dir.join(CACHE_FILE);
    if let Err(e) = std::fs::remove_file(&path) {
        if e.kind() != std::io::ErrorKind::NotFound {
            log::warn!("清理市场缓存文件失败 {:?}: {e}", path);
        }
    }
    clear_all_cache(data_dir);
}

fn norm_source_key(input: &str) -> String {
    let trimmed = input.trim();
    if trimmed.starts_with("https://") || trimmed.starts_with("http://") {
        trimmed.to_owned()
    } else {
        trimmed.to_ascii_lowercase()
    }
}

// Replacing the cell on refresh detaches an older in-flight request from the new cache.
type Slot = Arc<OnceCell<IndexBundle>>;
type Cache = HashMap<(PathBuf, String), (Instant, Slot)>;
static CACHE: LazyLock<Mutex<Cache>> = LazyLock::new(Mutex::default);
static COMMUNITY_CACHE: LazyLock<Mutex<HashMap<PathBuf, (Instant, IndexBundle)>>> =
    LazyLock::new(Mutex::default);

fn slot(dir: &Path, cache_key: &str, refresh: bool) -> Slot {
    let mut cache = CACHE.lock().unwrap_or_else(|e| e.into_inner());
    cache.retain(|_, (created, _)| created.elapsed() < TTL);
    let key = (dir.to_owned(), cache_key.to_owned());
    if refresh {
        cache.remove(&key);
    }
    cache
        .entry(key)
        .or_insert_with(|| (Instant::now(), Slot::default()))
        .1
        .clone()
}

fn clear_all_cache(dir: &Path) {
    CACHE
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .retain(|(d, _), _| d != dir);
    COMMUNITY_CACHE
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .remove(dir);
}

fn bundle_from_plugins(plugins: Vec<Plugin>) -> IndexBundle {
    IndexBundle {
        plugins,
        ..Default::default()
    }
}

fn stamp_bundle(
    mut bundle: IndexBundle,
    registry_id: &str,
    registry_name: &str,
    community: Option<bool>,
    private: Option<bool>,
) -> IndexBundle {
    for p in &mut bundle.plugins {
        p.registry_id = Some(registry_id.to_owned());
        p.registry_name = Some(registry_name.to_owned());
        p.community = community;
        p.private = private;
    }
    for s in &mut bundle.sources {
        s.registry_id = Some(registry_id.to_owned());
        s.registry_name = Some(registry_name.to_owned());
        s.community = community;
        s.private = private;
    }
    for l in &mut bundle.lives {
        l.registry_id = Some(registry_id.to_owned());
        l.registry_name = Some(registry_name.to_owned());
        l.community = community;
        l.private = private;
    }
    for r in &mut bundle.registries {
        r.from_registry_id = Some(registry_id.to_owned());
        r.from_registry_name = Some(registry_name.to_owned());
    }
    bundle
}

#[cfg(test)]
async fn add<F: Future<Output = Result<Vec<Plugin>, String>>>(
    dir: &Path,
    args: &Value,
    fetch: impl FnOnce(String) -> F,
) -> Result<Value, String> {
    add_bundle(dir, args, |input, _auth| async move {
        fetch(input).await.map(bundle_from_plugins)
    })
    .await
}

async fn add_bundle<F: Future<Output = Result<IndexBundle, String>>>(
    dir: &Path,
    args: &Value,
    fetch: impl FnOnce(String, RegistryAuth) -> F,
) -> Result<Value, String> {
    let auth_kind_raw = args["authKind"]
        .as_str()
        .or_else(|| args["auth_kind"].as_str())
        .unwrap_or("");
    let auth_kind = AuthKind::from_str(auth_kind_raw).ok_or("不支持的鉴权方式")?;
    let private_flag = args["private"].as_bool().unwrap_or(auth_kind.is_private());
    if private_flag && !auth_kind.is_private() {
        return Err("私有市场源必须配置访问凭据".into());
    }
    let secret = args["token"]
        .as_str()
        .or_else(|| args["secret"].as_str())
        .or_else(|| args["password"].as_str());
    let username = args["username"].as_str();
    let (auth, encoded_secret) = registry_auth::build_auth(auth_kind.clone(), secret, username)?;

    let (input, fallback) =
        github::registry_input_for(args["input"].as_str().unwrap_or_default(), auth_kind.clone())?;
    let name = args["name"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(&fallback);
    let id_seed = if input.starts_with("https://") || input.starts_with("http://") {
        input.clone()
    } else {
        input.to_ascii_lowercase()
    };
    let id = super::util_sha256(&id_seed);
    let exists = |rows: &[Registry]| rows.iter().any(|r| r.id == id);
    const DUPLICATE: &str = "该市场源已添加";
    if exists(&load(dir)?) {
        return Err(DUPLICATE.into());
    }
    let bundle = timeout(TIMEOUT, fetch(input.clone(), auth))
        .await
        .map_err(|_| "读取市场源超时，请稍后重试")??;
    if bundle.is_empty() {
        return Err("该市场源未找到可用插件或订阅源".into());
    }

    // Re-read under the write lock: other sources may have changed during the probe.
    let _guard = super::store_guard();
    let mut rows = load(dir)?;
    if exists(&rows) {
        return Err(DUPLICATE.into());
    }
    if let Some(encoded) = encoded_secret {
        registry_auth::save(&id, &encoded)?;
    }
    let row = Registry {
        id: id.clone(),
        name: name.to_owned(),
        input: input.clone(),
        enabled: true,
        added_at: chrono::Utc::now().timestamp_millis(),
        private: auth_kind.is_private(),
        auth_kind,
    };
    let result = json!(row);
    rows.push(row);
    if let Err(err) = save(dir, &rows) {
        let _ = registry_auth::delete(&id);
        return Err(err);
    }
    let _ = slot(dir, &id, true).set(bundle);
    Ok(result)
}

fn change(dir: &Path, id: &str, enabled: Option<bool>) -> Result<Value, String> {
    let _guard = super::store_guard();
    let mut rows = load(dir)?;
    let i = rows
        .iter()
        .position(|r| r.id == id)
        .ok_or("未找到该市场源")?;
    let input = rows[i].input.clone();
    let removed_id = rows[i].id.clone();
    if let Some(enabled) = enabled {
        rows[i].enabled = enabled;
    } else {
        rows.remove(i);
    }
    save(dir, &rows)?;
    if enabled.is_none() {
        let _ = registry_auth::delete(&removed_id);
        let key = norm_source_key(&input);
        update_disk_cache(dir, |disk| {
            let removed_reg = disk.registries.remove(&key).is_some();
            let removed_bundle = disk.registry_bundles.remove(&key).is_some();
            removed_reg || removed_bundle
        });
    }
    let mut cache = CACHE.lock().unwrap_or_else(|e| e.into_inner());
    cache.remove(&(dir.to_owned(), removed_id));
    cache.remove(&(dir.to_owned(), input));
    Ok(Value::Null)
}

#[cfg(test)]
async fn index<F>(
    dir: &Path,
    refresh: bool,
    fetch: impl Fn(String) -> F,
) -> Result<Value, String>
where
    F: Future<Output = Result<Vec<Plugin>, String>> + Send + 'static,
{
    index_bundles(dir, refresh, move |row: Registry, _etag: Option<String>| {
        let fut = fetch(row.input);
        async move { fut.await.map(|plugins| BundleFetchOutcome::Updated(bundle_from_plugins(plugins))) }
    })
    .await
}

async fn index_bundles<F>(
    dir: &Path,
    refresh: bool,
    fetch: impl Fn(Registry, Option<String>) -> F,
) -> Result<Value, String>
where
    F: Future<Output = Result<BundleFetchOutcome, String>> + Send + 'static,
{
    let rows: Vec<_> = load(dir)?.into_iter().filter(|r| r.enabled).collect();
    let disk = load_disk_cache(dir);
    let mut pending = rows.iter().cloned().enumerate();
    let mut tasks = tokio::task::JoinSet::new();
    let mut results: Vec<Option<IndexBundle>> = vec![None; rows.len()];

    loop {
        while tasks.len() < 4 {
            let Some((i, row)) = pending.next() else {
                break;
            };
            let key = norm_source_key(&row.input);
            let cached_bundle = disk.registry_bundles.get(&key).cloned().or_else(|| {
                disk.registries
                    .get(&key)
                    .cloned()
                    .map(bundle_from_plugins)
            });
            let etag = cached_bundle.as_ref().and_then(|b| b.etag.clone());
            let cell = slot(dir, &row.id, refresh);
            let request = fetch(row, etag);
            tasks.spawn(async move {
                let result = timeout(
                    TIMEOUT,
                    cell.get_or_try_init(|| async move {
                        match request.await? {
                            BundleFetchOutcome::Updated(bundle) => Ok(bundle),
                            BundleFetchOutcome::NotModified => {
                                cached_bundle.ok_or_else(|| "缓存不可用".to_owned())
                            }
                        }
                    }),
                )
                .await;
                (i, result.ok().and_then(Result::ok).cloned())
            });
        }
        match tasks.join_next().await {
            Some(Ok((i, result))) => results[i] = result,
            Some(Err(_)) => continue,
            None => break,
        }
    }

    let mut disk_updates: Vec<(String, IndexBundle)> = Vec::new();
    let mut plugins: Vec<Plugin> = Vec::new();
    let mut sources: Vec<SourceIndexEntry> = Vec::new();
    let mut lives: Vec<LiveIndexEntry> = Vec::new();
    let mut registries: Vec<LinkedRegistryEntry> = Vec::new();
    let mut warnings: Vec<String> = Vec::new();
    let mut failures = Vec::new();

    for (row, result) in rows.into_iter().zip(results) {
        let key = norm_source_key(&row.input);
        let private_flag = row.private.then_some(true);
        if let Some(bundle) = result {
            disk_updates.push((key, bundle.clone()));
            let stamped = stamp_bundle(bundle, &row.id, &row.name, None, private_flag);
            plugins.extend(stamped.plugins);
            sources.extend(stamped.sources);
            lives.extend(stamped.lives);
            registries.extend(stamped.registries);
            warnings.extend(stamped.warnings);
        } else if !refresh {
            let fallback = disk.registry_bundles.get(&key).cloned().or_else(|| {
                disk.registries
                    .get(&key)
                    .cloned()
                    .map(bundle_from_plugins)
            });
            if let Some(cached) = fallback {
                let stamped = stamp_bundle(cached, &row.id, &row.name, None, private_flag);
                plugins.extend(stamped.plugins);
                sources.extend(stamped.sources);
                lives.extend(stamped.lives);
                registries.extend(stamped.registries);
            } else {
                failures.push(json!({
                    "id": row.id,
                    "name": row.name,
                    "message": "暂时无法读取该市场源，请稍后重试"
                }));
            }
        } else {
            failures.push(json!({
                "id": row.id,
                "name": row.name,
                "message": "暂时无法读取该市场源，请稍后重试"
            }));
        }
    }
    if !disk_updates.is_empty() {
        update_disk_cache(dir, |latest| {
            for (key, bundle) in disk_updates {
                latest.registries.insert(key.clone(), bundle.plugins.clone());
                latest.registry_bundles.insert(key, bundle);
            }
            true
        });
    }
    Ok(json!({
        "plugins": plugins,
        "sources": sources,
        "lives": lives,
        "registries": registries,
        "warnings": warnings,
        "failures": failures,
    }))
}

#[derive(Clone, Debug)]
struct DiscoveredRepo {
    full_name: String,
    default_branch: Option<String>,
}

async fn community_bundle<D, F>(
    dir: &Path,
    refresh: bool,
    discover: D,
    fetch: impl Fn(DiscoveredRepo) -> F,
) -> IndexBundle
where
    D: Future<Output = Result<Vec<DiscoveredRepo>, String>>,
    F: Future<Output = Result<IndexBundle, String>> + Send + 'static,
{
    if !refresh {
        if let Some(cached) = COMMUNITY_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(dir)
            .filter(|(created, _)| created.elapsed() < COMMUNITY_TTL)
            .map(|(_, bundle)| bundle.clone())
        {
            return cached;
        }
        let disk = load_disk_cache(dir);
        let now = chrono::Utc::now().timestamp_millis();
        let cached_bundle = if !disk.community_bundle.is_empty() {
            disk.community_bundle.clone()
        } else {
            bundle_from_plugins(disk.community.clone())
        };
        if !cached_bundle.is_empty()
            && now.saturating_sub(disk.community_updated_at) < COMMUNITY_DISK_TTL_MS
        {
            COMMUNITY_CACHE
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .insert(dir.to_owned(), (Instant::now(), cached_bundle.clone()));
            return cached_bundle;
        }
    }

    let repos = match timeout(TIMEOUT, discover).await {
        Ok(Ok(list)) => list,
        _ => {
            let disk = load_disk_cache(dir);
            return if !disk.community_bundle.is_empty() {
                disk.community_bundle
            } else {
                bundle_from_plugins(disk.community)
            };
        }
    };

    let mut unique_repos = Vec::new();
    let mut seen_repos = HashSet::new();
    for repo in repos {
        let trimmed = repo.full_name.trim().to_string();
        if trimmed.is_empty() {
            continue;
        }
        if seen_repos.insert(trimmed.to_ascii_lowercase()) {
            unique_repos.push(DiscoveredRepo {
                full_name: trimmed,
                default_branch: repo.default_branch.filter(|b| !b.trim().is_empty()),
            });
            if unique_repos.len() >= COMMUNITY_MAX_REPOS {
                break;
            }
        }
    }

    let mut pending = unique_repos.iter().cloned().enumerate();
    let mut tasks = tokio::task::JoinSet::new();
    let mut results: Vec<Option<IndexBundle>> = vec![None; unique_repos.len()];
    loop {
        while tasks.len() < 4 {
            let Some((i, repo)) = pending.next() else {
                break;
            };
            let cell_key = format!("community:{}", repo.full_name.to_ascii_lowercase());
            let cell = slot(dir, &cell_key, refresh);
            let request = fetch(repo);
            tasks.spawn(async move {
                let result = timeout(TIMEOUT, cell.get_or_try_init(|| request)).await;
                (i, result.ok().and_then(Result::ok).cloned())
            });
        }
        match tasks.join_next().await {
            Some(Ok((i, result))) => results[i] = result,
            Some(Err(_)) => continue,
            None => break,
        }
    }

    let mut found = IndexBundle::default();
    for (repo, result) in unique_repos.into_iter().zip(results) {
        if let Some(bundle) = result {
            let reg_id = format!("community:{}", repo.full_name.to_ascii_lowercase());
            let stamped = stamp_bundle(bundle, &reg_id, &repo.full_name, Some(true), None);
            found.plugins.extend(stamped.plugins);
            found.sources.extend(stamped.sources);
            found.lives.extend(stamped.lives);
            found.registries.extend(stamped.registries);
        }
    }

    let mut returned: Option<IndexBundle> = None;
    update_disk_cache(dir, |disk| {
        let has_prev = !disk.community_bundle.is_empty() || !disk.community.is_empty();
        if !found.is_empty() || !has_prev {
            disk.community = found.plugins.clone();
            disk.community_bundle = found.clone();
            disk.community_updated_at = chrono::Utc::now().timestamp_millis();
            returned = Some(found.clone());
            true
        } else {
            returned = Some(if !disk.community_bundle.is_empty() {
                disk.community_bundle.clone()
            } else {
                bundle_from_plugins(disk.community.clone())
            });
            false
        }
    });
    let result_bundle = returned.unwrap_or(found);
    if !result_bundle.is_empty() {
        COMMUNITY_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(dir.to_owned(), (Instant::now(), result_bundle.clone()));
    }
    result_bundle
}

#[cfg(test)]
async fn index_with_community<D, F>(
    dir: &Path,
    refresh: bool,
    discover: D,
    fetch: impl Fn(String) -> F + Clone,
) -> Result<Value, String>
where
    D: Future<Output = Result<Vec<String>, String>>,
    F: Future<Output = Result<Vec<Plugin>, String>> + Send + 'static,
{
    let discover_mapped = async move {
        Ok(discover
            .await?
            .into_iter()
            .map(|full_name| DiscoveredRepo {
                full_name,
                default_branch: None,
            })
            .collect())
    };
    let fetch_reg = fetch.clone();
    index_bundles_with_community(
        dir,
        refresh,
        discover_mapped,
        move |row: Registry, _etag: Option<String>| {
            let fut = fetch_reg(row.input);
            async move {
                fut.await
                    .map(|plugins| BundleFetchOutcome::Updated(bundle_from_plugins(plugins)))
            }
        },
        move |repo: DiscoveredRepo| {
            let fut = fetch(repo.full_name);
            async move { fut.await.map(bundle_from_plugins) }
        },
    )
    .await
}

async fn index_bundles_with_community<D, FR, FC>(
    dir: &Path,
    refresh: bool,
    discover: D,
    fetch_registry: impl Fn(Registry, Option<String>) -> FR,
    fetch_community: impl Fn(DiscoveredRepo) -> FC,
) -> Result<Value, String>
where
    D: Future<Output = Result<Vec<DiscoveredRepo>, String>>,
    FR: Future<Output = Result<BundleFetchOutcome, String>> + Send + 'static,
    FC: Future<Output = Result<IndexBundle, String>> + Send + 'static,
{
    let all_rows = load(dir)?;
    let configured_keys: HashSet<String> =
        all_rows.iter().map(|r| norm_source_key(&r.input)).collect();
    let mut body = index_bundles(dir, refresh, fetch_registry).await?;
    let community = community_bundle(dir, refresh, discover, fetch_community).await;

    let should_skip_repo = |name: Option<&str>| -> bool {
        let key = name.map(norm_source_key).unwrap_or_default();
        !key.is_empty() && configured_keys.contains(&key)
    };

    if let Some(arr) = body.get_mut("plugins").and_then(Value::as_array_mut) {
        let mut seen_urls: HashSet<String> = arr
            .iter()
            .filter_map(|v| v.get("url").and_then(Value::as_str).map(|s| s.to_owned()))
            .collect();
        for item in community.plugins {
            if should_skip_repo(item.registry_name.as_deref()) {
                continue;
            }
            if !seen_urls.insert(item.url().to_owned()) {
                continue;
            }
            if let Ok(val) = serde_json::to_value(item) {
                arr.push(val);
            }
        }
    }

    if let Some(arr) = body.get_mut("sources").and_then(Value::as_array_mut) {
        let mut seen_urls: HashSet<String> = arr
            .iter()
            .filter_map(|v| v.get("url").and_then(Value::as_str).map(|s| s.to_owned()))
            .collect();
        for item in community.sources {
            if should_skip_repo(item.registry_name.as_deref()) {
                continue;
            }
            if !seen_urls.insert(item.url.clone()) {
                continue;
            }
            if let Ok(val) = serde_json::to_value(item) {
                arr.push(val);
            }
        }
    }

    if let Some(arr) = body.get_mut("lives").and_then(Value::as_array_mut) {
        let mut seen_urls: HashSet<String> = arr
            .iter()
            .filter_map(|v| v.get("url").and_then(Value::as_str).map(|s| s.to_owned()))
            .collect();
        for item in community.lives {
            if should_skip_repo(item.registry_name.as_deref()) {
                continue;
            }
            if !seen_urls.insert(item.url.clone()) {
                continue;
            }
            if let Ok(val) = serde_json::to_value(item) {
                arr.push(val);
            }
        }
    }

    if let Some(arr) = body.get_mut("registries").and_then(Value::as_array_mut) {
        let mut seen_inputs: HashSet<String> = arr
            .iter()
            .filter_map(|v| {
                v.get("input")
                    .and_then(Value::as_str)
                    .map(norm_source_key)
            })
            .collect();
        for item in community.registries {
            if should_skip_repo(item.from_registry_name.as_deref()) {
                continue;
            }
            if !seen_inputs.insert(norm_source_key(&item.input)) {
                continue;
            }
            if let Ok(val) = serde_json::to_value(item) {
                arr.push(val);
            }
        }
    }

    Ok(body)
}

#[derive(Deserialize, Serialize)]
struct Repository {
    full_name: String,
    description: Option<String>,
    stargazers_count: u64,
    default_branch: String,
    updated_at: String,
    #[serde(skip_serializing)]
    private: bool,
    #[serde(skip_serializing)]
    visibility: Option<String>,
}

#[derive(Deserialize)]
struct SearchResult {
    items: Vec<Repository>,
    total_count: u64,
}

fn search_request(
    client: &Client,
    auth: Option<header::HeaderValue>,
    args: &Value,
) -> Result<reqwest::Request, String> {
    let raw_query = args["query"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("topic:sourin-plugin");
    let page = args
        .get("page")
        .map_or(Some(1), Value::as_u64)
        .filter(|p| (1..=50).contains(p))
        .ok_or("搜索页码无效")?;
    let sort = args
        .get("sort")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| matches!(*s, "updated" | "stars"));
    let mut url = Url::parse(SEARCH).map_err(|_| "搜索地址无效")?;
    let mut q = raw_query.to_owned();
    if !q.contains("is:public") {
        q.push_str(" is:public");
    }
    if !q.contains("archived:") && args["exclude_archived"].as_bool().unwrap_or(false) {
        q.push_str(" archived:false");
    }
    if !q.contains("fork:") && args["exclude_forks"].as_bool().unwrap_or(false) {
        q.push_str(" fork:false");
    }
    {
        let mut pairs = url.query_pairs_mut();
        pairs.append_pair("q", &q);
        if let Some(sort) = sort {
            pairs.append_pair("sort", sort);
        }
        pairs
            .append_pair("per_page", "20")
            .append_pair("page", &page.to_string());
    }
    let mut request = client
        .get(url)
        .header(header::ACCEPT, "application/vnd.github+json");
    if let Some(auth) = auth {
        request = request.header(header::AUTHORIZATION, auth);
    }
    request
        .build()
        .map_err(|_| "无法创建 GitHub 搜索请求".into())
}

async fn search(client: &Client, request: reqwest::Request) -> Result<Value, String> {
    let response = client
        .execute(request)
        .await
        .map_err(|_| "无法连接 GitHub，请检查网络或代理")?;
    match response.status() {
        StatusCode::FORBIDDEN | StatusCode::TOO_MANY_REQUESTS => {
            return Err("GitHub 搜索次数已达上限，请稍后重试".into())
        }
        StatusCode::UNAUTHORIZED => return Err("GitHub 授权已失效，请更新或移除授权".into()),
        StatusCode::UNPROCESSABLE_ENTITY => return Err("请调整 GitHub 搜索关键词或页码".into()),
        status if !status.is_success() => return Err("暂时无法搜索 GitHub 仓库".into()),
        _ => {}
    }
    let body = crate::csp::http_context::bounded_response_text(response, 2 * 1024 * 1024, "GitHub")
        .await
        .map_err(|_| "无法读取 GitHub 搜索结果")?;
    let mut result: SearchResult =
        serde_json::from_str(&body).map_err(|_| "无法识别 GitHub 搜索结果")?;
    result
        .items
        .retain(|r| !r.private && r.visibility.as_deref().is_none_or(|v| v == "public"));
    Ok(json!({"items": result.items, "total_count": result.total_count}))
}

async fn discover_community_repos(proxy: &crate::proxy::ProxyStore) -> Result<Vec<DiscoveredRepo>, String> {
    let client = github::client(proxy)?;
    let auth = crate::source_discovery::github_search_authorization();
    let mut repos = Vec::new();
    let mut seen = HashSet::new();
    let mut last_err = None;
    for topic in ["topic:sourin-repo", "topic:sourin-plugin"] {
        let req = search_request(
            &client,
            auth.clone(),
            &json!({
                "query": topic,
                "page": 1,
                "sort": "updated",
                "exclude_archived": true,
                "exclude_forks": true,
            }),
        )?;
        match search(&client, req).await {
            Ok(res) => {
                for item in res["items"].as_array().into_iter().flatten() {
                    let Some(full_name) = item["full_name"].as_str() else {
                        continue;
                    };
                    if seen.insert(full_name.to_ascii_lowercase()) {
                        repos.push(DiscoveredRepo {
                            full_name: full_name.to_owned(),
                            default_branch: item["default_branch"]
                                .as_str()
                                .map(str::to_owned),
                        });
                    }
                }
            }
            Err(err) => {
                last_err = Some(err);
            }
        }
    }
    if repos.is_empty() {
        if let Some(err) = last_err {
            return Err(err);
        }
    }
    Ok(repos)
}

async fn install_market_source(st: &AppState, args: &Value) -> Result<Value, String> {
    let url = args["url"].as_str().map(str::trim).unwrap_or("");
    if url.is_empty() {
        return Err("缺少订阅源地址".into());
    }
    let name = args["name"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let expected_sha256 = args["sha256"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let registry_id = args["registryId"]
        .as_str()
        .or_else(|| args["registry_id"].as_str());
    let opts = fetch_options_for_registry(&st.data_dir, registry_id)?;
    let validated_url = if opts.auth.as_ref().is_some_and(RegistryAuth::is_private) {
        github::file_url_for_auth(url, opts.auth.as_ref().unwrap())?
    } else {
        let parsed = Url::parse(url).map_err(|_| "订阅源地址格式无效")?;
        if parsed.scheme() != "https" || !crate::source_discovery::public_url(&parsed) {
            return Err("公开订阅源必须使用公开 HTTPS 地址".into());
        }
        parsed.to_string()
    };
    let (body, _, _) = github::download_with_options(
        &st.proxy,
        std::slice::from_ref(&validated_url),
        expected_sha256,
        &opts,
        crate::source_catalog::validate_tvbox,
    )
    .await?;
    // For private registries, import the already-verified JSON text so private tokens are
    // never stored or re-sent through unauthenticated public TVBox refresh paths.
    if opts.auth.as_ref().is_some_and(RegistryAuth::is_private) {
        crate::tvbox::import_tvbox_config_with_options(st, &body, &[], name).await
    } else {
        crate::tvbox::import_tvbox_config_with_options(st, &validated_url, &[], name).await
    }
}

async fn install_market_live(st: &AppState, args: &Value) -> Result<Value, String> {
    let url = args["url"].as_str().map(str::trim).unwrap_or("");
    if url.is_empty() {
        return Err("缺少直播源地址".into());
    }
    let name = args["name"].as_str().map(str::trim).unwrap_or("");
    let expected_sha256 = args["sha256"]
        .as_str()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let registry_id = args["registryId"]
        .as_str()
        .or_else(|| args["registry_id"].as_str());
    let opts = fetch_options_for_registry(&st.data_dir, registry_id)?;
    let validated_url = if opts.auth.as_ref().is_some_and(RegistryAuth::is_private) {
        github::file_url_for_auth(url, opts.auth.as_ref().unwrap())?
    } else {
        let parsed = Url::parse(url).map_err(|_| "直播源地址格式无效")?;
        if parsed.scheme() != "https" || !crate::source_discovery::public_url(&parsed) {
            return Err("公开直播源必须使用公开 HTTPS 地址".into());
        }
        parsed.to_string()
    };
    // Verify sha256 & playlist validity through the market channel first.
    let (body, _, _) = github::download_with_options(
        &st.proxy,
        std::slice::from_ref(&validated_url),
        expected_sha256,
        &opts,
        |text| {
            let probe_id = format!("m3ulive-{}", crate::m3u::stable_key(&validated_url));
            if !crate::providers::m3u_live::valid_playlist(text, &probe_id) {
                return Err(crate::source_catalog::Validation::Invalid(
                    "直播配置没有可用频道".into(),
                ));
            }
            Ok(text.to_owned())
        },
    )
    .await?;
    if opts.auth.as_ref().is_some_and(RegistryAuth::is_private) {
        crate::source_catalog::import_live_content(st, &validated_url, name, &body)
    } else {
        crate::source_catalog::import_live(st, &validated_url, name, &[]).await
    }
}

pub(crate) async fn dispatch(st: &AppState, cmd: &str, args: &Value) -> Result<Value, String> {
    let dir = &st.data_dir;
    let mirror = current_mirror_prefix(dir);
    let api_token = crate::source_discovery::github_search_authorization();
    match cmd {
        "plugin_registries_list" => Ok(json!(load(dir)?)),
        "plugin_registries_add" => {
            let proxy = st.proxy.clone();
            let mirror = mirror.clone();
            let api_token = api_token.clone();
            add_bundle(dir, args, move |input, auth| async move {
                let opts = FetchOptions {
                    mirror_prefix: if auth.is_private() { None } else { mirror },
                    auth: auth.is_private().then_some(auth),
                    allow_directory_walk: !args["private"].as_bool().unwrap_or(false),
                    github_api_token: api_token,
                    ..Default::default()
                };
                match github::fetch_bundle(&proxy, &input, None, &opts).await? {
                    BundleFetchOutcome::Updated(bundle) => Ok(bundle),
                    BundleFetchOutcome::NotModified => Ok(IndexBundle::default()),
                }
            })
            .await
        }
        "plugin_registries_remove" | "plugin_registries_set_enabled" => {
            let id = args["id"].as_str().ok_or("请选择市场源")?;
            let enabled = if cmd == "plugin_registries_set_enabled" {
                Some(args["enabled"].as_bool().ok_or("请选择启用状态")?)
            } else {
                None
            };
            change(dir, id, enabled)
        }
        "plugin_marketplace_mirror_get" => Ok(json!({
            "mirrorPrefix": current_mirror_prefix(dir).unwrap_or_default(),
        })),
        "plugin_marketplace_mirror_set" => {
            let raw = args["mirrorPrefix"]
                .as_str()
                .or_else(|| args["mirror_prefix"].as_str());
            let normalized = github::normalize_mirror_prefix(raw)?;
            let _guard = super::store_guard();
            save_settings(
                dir,
                &MarketplaceSettings {
                    mirror_prefix: normalized.clone(),
                },
            )?;
            clear_all_cache(dir);
            Ok(json!({
                "mirrorPrefix": normalized.unwrap_or_default(),
            }))
        }
        "plugin_marketplace_preview" => {
            let input = args["input"]
                .as_str()
                .or_else(|| args["repo"].as_str())
                .ok_or("请提供仓库或清单地址")?;
            let branch = args["branch"].as_str();
            let opts = FetchOptions {
                mirror_prefix: mirror,
                allow_directory_walk: true,
                github_api_token: api_token,
                ..Default::default()
            };
            match github::fetch_bundle(&st.proxy, input, branch, &opts).await? {
                BundleFetchOutcome::Updated(bundle) => serde_json::to_value(bundle)
                    .map_err(|e| format!("市场预览序列化失败: {e}")),
                BundleFetchOutcome::NotModified => Ok(json!(IndexBundle::default())),
            }
        }
        "plugin_marketplace_install_source" => install_market_source(st, args).await,
        "plugin_marketplace_install_live" => install_market_live(st, args).await,
        "plugin_marketplace_index" => {
            let refresh = args["refresh"].as_bool().unwrap_or(false);
            let include_community = args["include_community"].as_bool().unwrap_or(true);
            let dir_owned = dir.to_owned();
            let proxy_reg = st.proxy.clone();
            let mirror_reg = mirror.clone();
            let token_reg = api_token.clone();
            let fetch_registry = move |row: Registry, etag: Option<String>| {
                let proxy = proxy_reg.clone();
                let mirror = mirror_reg.clone();
                let api_token = token_reg.clone();
                let dir_inner = dir_owned.clone();
                async move {
                    let auth = if row.private || row.auth_kind.is_private() {
                        let loaded = registry_auth::load(&row.id)?;
                        if !loaded.is_private() {
                            return Err("私有市场源缺少访问凭据".into());
                        }
                        Some(loaded)
                    } else {
                        None
                    };
                    let opts = FetchOptions {
                        mirror_prefix: if auth.is_some() {
                            None
                        } else {
                            mirror.or_else(|| current_mirror_prefix(&dir_inner))
                        },
                        auth,
                        if_none_match: if refresh { None } else { etag },
                        allow_directory_walk: !row.private,
                        github_api_token: api_token,
                        ..Default::default()
                    };
                    github::fetch_bundle(&proxy, &row.input, None, &opts).await
                }
            };
            if !include_community {
                return index_bundles(dir, refresh, fetch_registry).await;
            }
            let proxy_disc = st.proxy.clone();
            let discover = async move { discover_community_repos(&proxy_disc).await };
            let proxy_comm = st.proxy.clone();
            let mirror_comm = mirror;
            let token_comm = api_token;
            let fetch_community = move |repo: DiscoveredRepo| {
                let proxy = proxy_comm.clone();
                let mirror = mirror_comm.clone();
                let api_token = token_comm.clone();
                async move {
                    // Community discovery strictly requires a valid manifest and never directory-walks.
                    let opts = FetchOptions {
                        mirror_prefix: mirror,
                        default_branch: repo.default_branch,
                        allow_directory_walk: false,
                        github_api_token: api_token,
                        ..Default::default()
                    };
                    match github::fetch_bundle(&proxy, &repo.full_name, None, &opts).await? {
                        BundleFetchOutcome::Updated(bundle) => Ok(bundle),
                        BundleFetchOutcome::NotModified => Ok(IndexBundle::default()),
                    }
                }
            };
            index_bundles_with_community(dir, refresh, discover, fetch_registry, fetch_community)
                .await
        }
        "plugin_marketplace_search_github" => {
            let client = github::client(&st.proxy)?;
            let auth = crate::source_discovery::github_search_authorization();
            let mut enriched = args.clone();
            if let Some(obj) = enriched.as_object_mut() {
                obj.entry("exclude_archived").or_insert(json!(true));
                obj.entry("exclude_forks").or_insert(json!(true));
                obj.entry("sort").or_insert(json!("updated"));
            }
            search(&client, search_request(&client, auth, &enriched)?).await
        }
        _ => Err("不支持的插件市场操作".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn persist_aggregate_cache_and_isolate_unavailable_registry() {
        let dir = std::env::temp_dir().join(format!(
            "market-{}-{}",
            std::process::id(),
            chrono::Utc::now().timestamp_micros()
        ));
        std::fs::create_dir(&dir).unwrap();
        assert!(load(&dir).unwrap().is_empty());
        let load_files = |_: String| async { Ok(vec![Plugin::default()]) };
        let a = add(&dir, &json!({"input":"one/kit"}), load_files)
            .await
            .unwrap();
        let b = add(&dir, &json!({"input":"two/kit"}), load_files)
            .await
            .unwrap();
        assert!(add(&dir, &json!({"input":"ONE/kit"}), load_files)
            .await
            .is_err());
        let cached = index(&dir, false, |_| async { Err("unexpected".into()) })
            .await
            .unwrap();
        assert_eq!(cached["plugins"].as_array().unwrap().len(), 2);
        let meeting = Arc::new(tokio::sync::Barrier::new(2));
        let body = timeout(
            Duration::from_secs(3),
            index(&dir, true, |name| {
                let meeting = meeting.clone();
                async move {
                    meeting.wait().await;
                    if name == "one/kit" {
                        load_files(name).await
                    } else {
                        Err("upstream-private-message".into())
                    }
                }
            }),
        )
        .await
        .unwrap()
        .unwrap();
        assert_eq!(body["plugins"][0]["registry_id"], a["id"]);
        assert_eq!(body["failures"][0]["id"], b["id"]);
        assert!(!body.to_string().contains("upstream-private-message"));
        change(&dir, b["id"].as_str().unwrap(), Some(false)).unwrap();
        assert!(!load(&dir).unwrap()[1].enabled);
        change(&dir, a["id"].as_str().unwrap(), None).unwrap();
        let empty = index(&dir, true, load_files).await.unwrap();
        assert_eq!(empty["plugins"], json!([]));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[tokio::test]
    async fn search_only_public_repositories_and_redacts_errors() {
        use axum::{http::HeaderMap, routing::get, Router};
        let socket = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = socket.local_addr().unwrap();
        let server = tokio::spawn(async move {
            let app = Router::new().route(
                "/search",
                get(|headers: HeaderMap| async move {
                    if headers.contains_key(header::AUTHORIZATION) {
                        return (
                            StatusCode::TOO_MANY_REQUESTS,
                            "internal upstream message".to_string(),
                        );
                    }
                    let row = json!({"full_name":"team/kit", "description":null,"stargazers_count":4,"updated_at":"now","default_branch":"dev","private":false});
                    let mut other = row.clone();
                    other["private"] = json!(true);
                    (
                        StatusCode::OK,
                        json!({"items":[row,other],"total_count":2}).to_string(),
                    )
                }),
            );
            axum::serve(socket, app).await.unwrap();
        });
        let client = Client::builder().no_proxy().build().unwrap();
        for auth in [false, true] {
            let mut req = search_request(
                &client,
                auth.then(|| header::HeaderValue::from_static("Bearer fixture_token")),
                &json!({}),
            )
            .unwrap();
            assert_eq!(req.url().host_str(), Some("api.github.com"));
            assert!(req
                .url()
                .query_pairs()
                .any(|(k, v)| k == "q" && v == "topic:sourin-plugin is:public"));
            *req.url_mut() = Url::parse(&format!("http://{addr}/search")).unwrap();
            let result = search(&client, req).await;
            if auth {
                assert!(result.unwrap_err().contains("上限"));
            } else {
                assert_eq!(result.unwrap()["items"].as_array().unwrap().len(), 1);
            }
        }
        server.abort();
    }

    #[tokio::test]
    async fn community_discovery_caches_to_disk_dedups_and_degrades_silently() {
        let dir = std::env::temp_dir().join(format!(
            "market-community-{}-{}",
            std::process::id(),
            chrono::Utc::now().timestamp_micros()
        ));
        std::fs::create_dir(&dir).unwrap();

        let make_plugin = |repo: &str| {
            let mut p = Plugin::default();
            p.registry_name = Some(repo.to_owned());
            serde_json::from_value::<Plugin>(json!({
                "name": format!("Plugin {repo}"),
                "url": format!("https://raw.githubusercontent.com/{repo}/HEAD/a.js"),
                "id": format!("id-{}", repo.replace('/', "-")),
                "path": "a.js"
            }))
            .unwrap()
        };

        // 1. 无任何已添加市场源时，默认通过公开社区发现展示插件并落盘缓存。
        let first = index_with_community(
            &dir,
            false,
            async {
                Ok(vec![
                    "alpha/plugins".to_string(),
                    "beta/plugins".to_string(),
                ])
            },
            move |repo| async move { Ok(vec![make_plugin(&repo)]) },
        )
        .await
        .unwrap();
        assert_eq!(first["plugins"].as_array().unwrap().len(), 2);
        assert_eq!(first["plugins"][0]["community"], json!(true));
        assert_eq!(first["failures"], json!([]));
        assert!(dir.join(CACHE_FILE).exists());

        // 2. 清空内存缓存并模拟社区发现返回 403/限流：静默回退磁盘缓存且不暴露技术报错。
        COMMUNITY_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&dir);
        let degraded = index_with_community(
            &dir,
            true,
            async { Err("HTTP 403 rate limit".to_string()) },
            |_| async { Err("unexpected".to_string()) },
        )
        .await
        .unwrap();
        assert_eq!(degraded["plugins"].as_array().unwrap().len(), 2);
        assert_eq!(degraded["failures"], json!([]));
        assert!(!degraded.to_string().contains("403"));

        // 3. 添加并停用 alpha/plugins 后，社区发现不得重复或绕过停用状态再次展示 alpha/plugins。
        let added = add(&dir, &json!({"input": "alpha/plugins"}), |repo| async move {
            Ok(vec![make_plugin(&repo)])
        })
        .await
        .unwrap();
        change(&dir, added["id"].as_str().unwrap(), Some(false)).unwrap();
        let filtered = index_with_community(
            &dir,
            false,
            async {
                Ok(vec![
                    "alpha/plugins".to_string(),
                    "beta/plugins".to_string(),
                ])
            },
            move |repo| async move { Ok(vec![make_plugin(&repo)]) },
        )
        .await
        .unwrap();
        let items = filtered["plugins"].as_array().unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0]["registry_name"], json!("beta/plugins"));

        let _ = std::fs::remove_dir_all(dir);
    }

    #[tokio::test]
    async fn private_registry_persists_no_secret_in_json_and_clears_keyring_on_remove() {
        let dir = std::env::temp_dir().join(format!(
            "market-private-{}-{}",
            std::process::id(),
            chrono::Utc::now().timestamp_micros()
        ));
        std::fs::create_dir(&dir).unwrap();

        let added = add_bundle(
            &dir,
            &json!({
                "input": "myorg/private-pack",
                "name": "我的私密仓库",
                "private": true,
                "authKind": "github_pat",
                "token": "fixture_private_pat_value_123456"
            }),
            |input, auth| async move {
                assert_eq!(input, "myorg/private-pack");
                assert!(matches!(auth, RegistryAuth::GithubPat(_)));
                let mut b = IndexBundle::default();
                b.plugins.push(
                    serde_json::from_value(json!({
                        "id": "priv-one",
                        "name": "私有插件",
                        "path": "plugins/priv-one.js",
                        "url": "https://raw.githubusercontent.com/myorg/private-pack/main/plugins/priv-one.js"
                    }))
                    .unwrap(),
                );
                Ok(b)
            },
        )
        .await
        .unwrap();

        let id = added["id"].as_str().unwrap().to_owned();
        assert_eq!(added["private"], json!(true));
        assert_eq!(added["auth_kind"], json!("github_pat"));

        // Plaintext JSON file must NEVER contain the token.
        let raw_json = std::fs::read_to_string(dir.join(FILE)).unwrap();
        assert!(!raw_json.contains("fixture_private_pat_value_123456"));

        // Keyring holds the credential and diagnostic summary hides private inputs.
        assert!(registry_auth::load(&id).unwrap().is_private());
        let summary = diagnostic_summary(&dir);
        assert_eq!(summary["private"], json!(1));
        assert!(!summary.to_string().contains("myorg/private-pack"));

        // Removing registry wipes credential from keyring.
        change(&dir, &id, None).unwrap();
        assert!(!registry_auth::load(&id).unwrap().is_private());

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn p1_14_disk_cache_concurrent_updates_preserve_all_entries_and_no_tmp() {
        let dir = std::env::temp_dir().join(format!(
            "market-disk-cache-concurrent-{}-{}",
            std::process::id(),
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        let mut handles = Vec::new();
        for i in 0..8 {
            let d = dir.clone();
            handles.push(std::thread::spawn(move || {
                let key = format!("owner/repo-{i}");
                let plugin: Plugin = serde_json::from_value(json!({
                    "id": format!("p-{i}"),
                    "name": format!("插件 {i}"),
                    "path": format!("plugins/p-{i}.js"),
                    "url": format!("https://example.com/p-{i}.js")
                }))
                .unwrap();
                update_disk_cache(&d, |disk| {
                    disk.registries.insert(key.clone(), vec![plugin.clone()]);
                    disk.registry_bundles
                        .insert(key, bundle_from_plugins(vec![plugin]));
                    true
                });
            }));
        }
        for h in handles {
            h.join().unwrap();
        }

        let loaded = load_disk_cache(&dir);
        assert_eq!(loaded.registries.len(), 8);
        assert_eq!(loaded.registry_bundles.len(), 8);
        for i in 0..8 {
            assert!(loaded.registries.contains_key(&format!("owner/repo-{i}")));
        }
        let leftover_tmp = std::fs::read_dir(&dir)
            .unwrap()
            .flatten()
            .any(|e| e.path().extension().and_then(|s| s.to_str()) == Some("tmp"));
        assert!(!leftover_tmp, "并发写市场缓存后不得残留 .tmp 文件");

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn p1_14_clear_marketplace_cache_removes_disk_and_memory_caches() {
        let dir = std::env::temp_dir().join(format!(
            "market-clear-cache-{}-{}",
            std::process::id(),
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        update_disk_cache(&dir, |disk| {
            disk.community_updated_at = 123456;
            true
        });
        assert!(dir.join(CACHE_FILE).exists());

        let _ = slot(&dir, "reg-1", false);
        COMMUNITY_CACHE
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(dir.clone(), (Instant::now(), IndexBundle::default()));

        clear_marketplace_cache(&dir);

        assert!(!dir.join(CACHE_FILE).exists(), "磁盘缓存文件应被删除");
        assert!(
            !CACHE
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .keys()
                .any(|(d, _)| d == &dir),
            "进程内 CACHE 对应目录条目应被清空"
        );
        assert!(
            !COMMUNITY_CACHE
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .contains_key(&dir),
            "进程内 COMMUNITY_CACHE 对应目录条目应被清空"
        );

        let _ = std::fs::remove_dir_all(dir);
    }
}
