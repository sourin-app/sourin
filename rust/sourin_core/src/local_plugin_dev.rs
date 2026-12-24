//! 本地单个/批量安装 JS 插件与本地开发目录热重载同步。
//!
//! # 约束边界
//! 1. **递归扫描**：目录导入与开发热重载递归扫描 `.js` 文件，自动跳过隐藏目录、
//!    常见构建/依赖目录（`node_modules`、`target`、`build`、`dist`）与符号链接。
//! 2. **「作者 + 插件名」归属校验**：当新文件与已安装插件共享相同 `@id` 时，
//!    必须满足规范化后的 `(@author, @name)` 一致才允许覆盖更新，否则记为冲突并跳过，
//!    防止误覆盖扩展市场或其它作者的既有插件。
//! 3. **开发阶段同步删除**：仅当 `dev_watch == true && sync_deletes == true` 时，
//!    对由当前开发目录纳管且「作者 + 插件名」归属仍匹配的插件，若其本地文件已从磁盘删除，
//!    才同步卸载应用内对应插件；若文件仍在磁盘上但因临时语法报错导致本次校验失败，
//!    保留既有已安装实例不误删。
//! 4. **单次重载**：同批次新增/更新/删除全部落盘后再统一触发一次 `reload_plugins_at_epoch`。

use crate::plugins::{
    parse_meta, plugin_source_meta_path, read_plugin_meta, same_content, store_write_atomic,
    valid_plugin_id, validate_source_syntax, write_plugin_meta, PluginMeta, PluginSourceMeta,
};
use crate::state::{plugins_dir, AppState};
use serde::Serialize;
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

const IGNORED_DIR_NAMES: &[&str] = &[
    "node_modules",
    "target",
    "build",
    "dist",
    "__pycache__",
    ".git",
    ".meta",
    ".versions",
    ".data",
    ".workspace",
];

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalPluginItem {
    pub id: String,
    pub name: String,
    pub author: String,
    pub version: String,
    pub file: String,
    pub source_path: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalPluginRemoved {
    pub id: String,
    pub name: String,
    pub author: String,
    pub file: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalPluginConflict {
    pub source_path: String,
    pub id: String,
    pub name: String,
    pub author: String,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalPluginFailure {
    pub source_path: String,
    pub reason: String,
}

#[derive(Debug, Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalPluginBatchResult {
    pub installed: Vec<LocalPluginItem>,
    pub updated: Vec<LocalPluginItem>,
    pub unchanged: Vec<LocalPluginItem>,
    pub removed: Vec<LocalPluginRemoved>,
    pub conflicts: Vec<LocalPluginConflict>,
    pub failed: Vec<LocalPluginFailure>,
    pub total_loaded: usize,
    pub changed: bool,
}

#[derive(Debug, Clone, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LocalPluginSourceEntry {
    pub name: String,
    pub source: String,
}

struct CandidateFile {
    path: Option<PathBuf>,
    inline_source: Option<String>,
    display_path: String,
    relative_path: Option<String>,
}

struct ExistingInstalledPlugin {
    file: String,
    source: String,
    meta: PluginMeta,
    source_meta: Option<PluginSourceMeta>,
}

struct StagedPluginWrite {
    id: String,
    meta: PluginMeta,
    source: String,
    file: String,
    source_path: String,
    relative_path: Option<String>,
    is_update: bool,
    source_changed: bool,
}

fn normalize_identity_part(raw: &str) -> String {
    raw.trim().to_lowercase()
}

pub(crate) fn identity_key(author: &str, name: &str) -> (String, String) {
    (normalize_identity_part(author), normalize_identity_part(name))
}

pub(crate) fn same_plugin_identity(a: &PluginMeta, b: &PluginMeta) -> bool {
    identity_key(&a.author, &a.name) == identity_key(&b.author, &b.name)
}

fn is_js_file(path: &Path) -> bool {
    path.extension()
        .and_then(|ext| ext.to_str())
        .is_some_and(|ext| ext.eq_ignore_ascii_case("js"))
}

fn should_skip_dir(name: &str) -> bool {
    name.starts_with('.') || IGNORED_DIR_NAMES.iter().any(|ignored| ignored.eq_ignore_ascii_case(name))
}

fn normalize_watch_root(path: &Path) -> Result<String, String> {
    let canonical = path
        .canonicalize()
        .map_err(|e| format!("无法访问目录 {}: {e}", path.display()))?;
    if !canonical.is_dir() {
        return Err(format!("所选路径不是目录: {}", path.display()));
    }
    Ok(canonical.to_string_lossy().into_owned())
}

fn format_relative_path(root: &Path, file: &Path) -> String {
    let rel = file.strip_prefix(root).unwrap_or(file);
    rel.components()
        .map(|c| c.as_os_str().to_string_lossy().into_owned())
        .collect::<Vec<_>>()
        .join("/")
}

fn collect_js_files_recursive(root: &Path) -> Result<(String, Vec<CandidateFile>), String> {
    let watch_root = normalize_watch_root(root)?;
    let root_path = PathBuf::from(&watch_root);
    let mut stack = vec![root_path.clone()];
    let mut out = Vec::new();

    while let Some(dir) = stack.pop() {
        let entries = std::fs::read_dir(&dir)
            .map_err(|e| format!("读取目录 {} 失败: {e}", dir.display()))?;
        for entry in entries {
            let entry = match entry {
                Ok(e) => e,
                Err(_) => continue,
            };
            let file_type = match entry.file_type() {
                Ok(t) => t,
                Err(_) => continue,
            };
            if file_type.is_symlink() {
                continue;
            }
            let name = entry.file_name().to_string_lossy().into_owned();
            let path = entry.path();
            if file_type.is_dir() {
                if !should_skip_dir(&name) {
                    stack.push(path);
                }
                continue;
            }
            if !file_type.is_file() || name.starts_with('.') || !is_js_file(&path) {
                continue;
            }
            let rel = format_relative_path(&root_path, &path);
            out.push(CandidateFile {
                display_path: rel.clone(),
                relative_path: Some(rel),
                path: Some(path),
                inline_source: None,
            });
        }
    }

    out.sort_by(|a, b| a.display_path.cmp(&b.display_path));
    Ok((watch_root, out))
}

fn snapshot_installed_plugins(dir: &Path) -> HashMap<String, ExistingInstalledPlugin> {
    let mut map = HashMap::new();
    let Ok(rd) = std::fs::read_dir(dir) else {
        return map;
    };
    let mut entries: Vec<_> = rd.flatten().collect();
    entries.sort_by_key(|e| e.file_name());
    for entry in entries {
        let path = entry.path();
        if !path.is_file() || !is_js_file(&path) {
            continue;
        }
        let Some(file) = path.file_name().and_then(|s| s.to_str()).map(str::to_owned) else {
            continue;
        };
        let Ok(source) = std::fs::read_to_string(&path) else {
            continue;
        };
        let meta = parse_meta(&source);
        if meta.id.is_empty() {
            continue;
        }
        let source_meta = read_plugin_meta(dir, &meta.id);
        map.entry(meta.id.clone()).or_insert(ExistingInstalledPlugin {
            file,
            source,
            meta,
            source_meta,
        });
    }
    map
}

fn now_unix() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn author_display(author: &str) -> String {
    let trimmed = author.trim();
    if trimmed.is_empty() {
        "未署名".to_string()
    } else {
        trimmed.to_string()
    }
}

fn dev_meta_matches(
    source_meta: Option<&PluginSourceMeta>,
    watch_root: &str,
    relative_path: Option<&str>,
    meta: &PluginMeta,
) -> bool {
    let Some(sm) = source_meta else {
        return false;
    };
    sm.dev_watch_root.as_deref() == Some(watch_root)
        && sm.dev_relative_path.as_deref() == relative_path
        && sm.dev_author.as_deref().map(normalize_identity_part)
            == Some(normalize_identity_part(&meta.author))
        && sm.dev_name.as_deref().map(normalize_identity_part)
            == Some(normalize_identity_part(&meta.name))
}

fn should_keep_missing_dev_plugin(
    source_meta: &PluginSourceMeta,
    watch_root: &str,
    present_relative_paths: &HashSet<String>,
) -> bool {
    let Some(rel) = source_meta.dev_relative_path.as_deref() else {
        return false;
    };
    if present_relative_paths.contains(rel) {
        return true;
    }
    Path::new(watch_root).join(rel).is_file()
}

/// 单个或批量安装用户选择的本地 `.js` 文件。
pub async fn install_local_plugin_files(
    state: &AppState,
    paths: Vec<String>,
) -> Result<LocalPluginBatchResult, String> {
    if paths.is_empty() {
        return Err("请至少选择一个本地 .js 插件文件".into());
    }
    let mut candidates = Vec::with_capacity(paths.len());
    let mut seen_paths = HashSet::new();
    let mut result = LocalPluginBatchResult::default();

    for raw in paths {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        let path = PathBuf::from(trimmed);
        let canonical_key = path
            .canonicalize()
            .unwrap_or_else(|_| path.clone())
            .to_string_lossy()
            .into_owned();
        if !seen_paths.insert(canonical_key) {
            continue;
        }
        if !path.is_file() {
            result.failed.push(LocalPluginFailure {
                source_path: trimmed.to_string(),
                reason: "文件不存在或不是普通文件".into(),
            });
            continue;
        }
        if !is_js_file(&path) {
            result.failed.push(LocalPluginFailure {
                source_path: trimmed.to_string(),
                reason: "仅支持 .js 插件文件".into(),
            });
            continue;
        }
        candidates.push(CandidateFile {
            display_path: path
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or(trimmed)
                .to_string(),
            relative_path: None,
            path: Some(path),
            inline_source: None,
        });
    }

    apply_local_plugin_batch(state, candidates, None, false, result).await
}

/// 批量安装直接传入源码内容的本地 `.js` 插件（兼容移动端 content URI 等无本地路径场景）。
pub async fn install_local_plugin_entries(
    state: &AppState,
    entries: Vec<LocalPluginSourceEntry>,
) -> Result<LocalPluginBatchResult, String> {
    if entries.is_empty() {
        return Err("请至少选择一个本地 .js 插件文件".into());
    }
    let mut candidates = Vec::with_capacity(entries.len());
    for entry in entries {
        let name = if entry.name.trim().is_empty() {
            "本地插件.js".to_string()
        } else {
            entry.name.trim().to_string()
        };
        candidates.push(CandidateFile {
            display_path: name,
            relative_path: None,
            path: None,
            inline_source: Some(entry.source),
        });
    }
    apply_local_plugin_batch(
        state,
        candidates,
        None,
        false,
        LocalPluginBatchResult::default(),
    )
    .await
}

/// 递归扫描本地目录批量导入或执行开发目录热重载同步。
pub async fn sync_local_plugin_directory(
    state: &AppState,
    directory: &str,
    dev_watch: bool,
    sync_deletes: bool,
) -> Result<LocalPluginBatchResult, String> {
    let trimmed = directory.trim();
    if trimmed.is_empty() {
        return Err("请选择有效的本地目录".into());
    }
    let (watch_root, candidates) = collect_js_files_recursive(Path::new(trimmed))?;
    if let Ok(internal_dir) = plugins_dir(&state.data_dir).canonicalize() {
        if Path::new(&watch_root) == internal_dir {
            return Err("请选择外部本地开发目录，不能直接导入或监听应用内置插件目录".into());
        }
    }
    let watch_root_opt = if dev_watch { Some(watch_root) } else { None };
    apply_local_plugin_batch(
        state,
        candidates,
        watch_root_opt,
        dev_watch && sync_deletes,
        LocalPluginBatchResult::default(),
    )
    .await
}

async fn apply_local_plugin_batch(
    state: &AppState,
    candidates: Vec<CandidateFile>,
    watch_root: Option<String>,
    sync_deletes: bool,
    mut result: LocalPluginBatchResult,
) -> Result<LocalPluginBatchResult, String> {
    let dir = plugins_dir(&state.data_dir);
    let (existing_map, snapshot_epoch) = {
        let _guard = crate::source_catalog::write_lock()?;
        (snapshot_installed_plugins(&dir), state.js_epoch_locked())
    };

    let mut present_relative_paths = HashSet::new();
    let mut active_ids = HashSet::new();
    let mut batch_seen_ids: HashMap<String, String> = HashMap::new();
    let mut staged_writes: Vec<StagedPluginWrite> = Vec::new();

    for candidate in candidates {
        if let Some(rel) = &candidate.relative_path {
            present_relative_paths.insert(rel.clone());
        }
        let source = if let Some(inline) = candidate.inline_source {
            inline
        } else if let Some(path) = candidate.path {
            match std::fs::read_to_string(&path) {
                Ok(s) => s,
                Err(e) => {
                    result.failed.push(LocalPluginFailure {
                        source_path: candidate.display_path,
                        reason: format!("读取文件失败: {e}"),
                    });
                    continue;
                }
            }
        } else {
            result.failed.push(LocalPluginFailure {
                source_path: candidate.display_path,
                reason: "插件来源为空".into(),
            });
            continue;
        };
        if source.trim().is_empty() {
            result.failed.push(LocalPluginFailure {
                source_path: candidate.display_path,
                reason: "插件内容为空".into(),
            });
            continue;
        }
        let meta = parse_meta(&source);
        if meta.id == crate::registry::DEMO_PROVIDER_ID {
            result.failed.push(LocalPluginFailure {
                source_path: candidate.display_path,
                reason: crate::registry::DEMO_READONLY_ERR.to_string(),
            });
            continue;
        }
        if meta.id.is_empty() {
            result.failed.push(LocalPluginFailure {
                source_path: candidate.display_path,
                reason: "缺少 @id 头部注释".into(),
            });
            continue;
        }
        if !valid_plugin_id(&meta.id) {
            result.failed.push(LocalPluginFailure {
                source_path: candidate.display_path,
                reason: format!("@id 含非法字符（仅允许字母/数字/-/_）: {}", meta.id),
            });
            continue;
        }
        if meta.name.is_empty() {
            result.failed.push(LocalPluginFailure {
                source_path: candidate.display_path,
                reason: format!("插件 {} 缺少 @name 头部注释", meta.id),
            });
            continue;
        }

        if let Some(first_path) = batch_seen_ids.get(&meta.id) {
            result.conflicts.push(LocalPluginConflict {
                source_path: candidate.display_path,
                id: meta.id,
                name: meta.name,
                author: meta.author,
                reason: format!("与同批文件「{first_path}」的 @id 重复，已跳过"),
            });
            continue;
        }
        batch_seen_ids.insert(meta.id.clone(), candidate.display_path.clone());

        if let Some(existing) = existing_map.get(&meta.id) {
            if !same_plugin_identity(&existing.meta, &meta) {
                result.conflicts.push(LocalPluginConflict {
                    source_path: candidate.display_path,
                    id: meta.id,
                    name: meta.name.clone(),
                    author: meta.author.clone(),
                    reason: format!(
                        "与已安装插件「{}」（作者：{}）@id 相同但作者或插件名不一致，已跳过以免误覆盖",
                        existing.meta.name,
                        author_display(&existing.meta.author),
                    ),
                });
                continue;
            }
            active_ids.insert(meta.id.clone());
            let content_same = same_content(&existing.source, &source);
            let meta_same = match watch_root.as_deref() {
                Some(root) => dev_meta_matches(
                    existing.source_meta.as_ref(),
                    root,
                    candidate.relative_path.as_deref(),
                    &meta,
                ),
                None => true,
            };
            if content_same && meta_same {
                result.unchanged.push(LocalPluginItem {
                    id: meta.id,
                    name: meta.name,
                    author: meta.author,
                    version: meta.version,
                    file: existing.file.clone(),
                    source_path: candidate.display_path,
                });
                continue;
            }
            if !content_same {
                if let Err(e) = validate_source_syntax(&source) {
                    result.failed.push(LocalPluginFailure {
                        source_path: candidate.display_path,
                        reason: format!("脚本校验失败：{e}"),
                    });
                    continue;
                }
            }
            staged_writes.push(StagedPluginWrite {
                id: meta.id.clone(),
                meta,
                source,
                file: existing.file.clone(),
                source_path: candidate.display_path,
                relative_path: candidate.relative_path,
                is_update: true,
                source_changed: !content_same,
            });
        } else {
            if let Err(e) = validate_source_syntax(&source) {
                result.failed.push(LocalPluginFailure {
                    source_path: candidate.display_path,
                    reason: format!("脚本校验失败：{e}"),
                });
                continue;
            }
            active_ids.insert(meta.id.clone());
            let file = format!("{}.js", meta.id);
            staged_writes.push(StagedPluginWrite {
                id: meta.id.clone(),
                meta,
                source,
                file,
                source_path: candidate.display_path,
                relative_path: candidate.relative_path,
                is_update: false,
                source_changed: true,
            });
        }
    }

    let mut needs_reload = false;
    let committed_epoch = {
        let _guard = crate::source_catalog::write_lock()?;
        state.check_js_epoch_locked(snapshot_epoch)?;
        std::fs::create_dir_all(&dir).map_err(|e| format!("创建插件目录失败: {e}"))?;

        for write in staged_writes {
            let target_path = dir.join(&write.file);
            if !write.is_update && target_path.exists() {
                if let Ok(existing_src) = std::fs::read_to_string(&target_path) {
                    let existing_meta = parse_meta(&existing_src);
                    if existing_meta.id != write.id {
                        result.conflicts.push(LocalPluginConflict {
                            source_path: write.source_path,
                            id: write.id,
                            name: write.meta.name,
                            author: write.meta.author,
                            reason: format!(
                                "目标文件名 {} 已被另一插件「{}」占用，已跳过",
                                write.file, existing_meta.name
                            ),
                        });
                        continue;
                    }
                }
            }
            if write.source_changed {
                if let Err(e) = store_write_atomic(&target_path, &write.source) {
                    result.failed.push(LocalPluginFailure {
                        source_path: write.source_path,
                        reason: format!("写入插件失败: {e}"),
                    });
                    continue;
                }
                needs_reload = true;
            }

            let mut src_meta = read_plugin_meta(&dir, &write.id).unwrap_or_default();
            src_meta.file = write.file.clone();
            src_meta.installed_version = write.meta.version.clone();
            src_meta.installed_at = now_unix();
            if let Some(root) = &watch_root {
                src_meta.dev_watch_root = Some(root.clone());
                src_meta.dev_relative_path = write.relative_path.clone();
                src_meta.dev_author = Some(write.meta.author.clone());
                src_meta.dev_name = Some(write.meta.name.clone());
            }
            let _ = write_plugin_meta(&dir, &write.id, &src_meta);

            let item = LocalPluginItem {
                id: write.id,
                name: write.meta.name,
                author: write.meta.author,
                version: write.meta.version,
                file: write.file,
                source_path: write.source_path,
            };
            if !write.is_update {
                result.installed.push(item);
            } else if write.source_changed {
                result.updated.push(item);
            } else {
                result.unchanged.push(item);
            }
        }

        if sync_deletes {
            if let Some(root) = watch_root.as_deref() {
                let current_installed = snapshot_installed_plugins(&dir);
                for (id, existing) in current_installed {
                    if active_ids.contains(&id) {
                        continue;
                    }
                    let Some(sm) = existing.source_meta.as_ref() else {
                        continue;
                    };
                    if sm.dev_watch_root.as_deref() != Some(root) {
                        continue;
                    }
                    // 再次核验「作者 + 插件名」归属，确保不是其它渠道覆盖的插件
                    let expected_author = sm.dev_author.as_deref().unwrap_or("");
                    let expected_name = sm.dev_name.as_deref().unwrap_or("");
                    if identity_key(&existing.meta.author, &existing.meta.name)
                        != identity_key(expected_author, expected_name)
                    {
                        continue;
                    }
                    // 若源文件仍在磁盘上（例如保存了一半有语法错），不误删既有插件
                    if should_keep_missing_dev_plugin(sm, root, &present_relative_paths) {
                        continue;
                    }
                    let file_path = dir.join(&existing.file);
                    if let Err(e) = std::fs::remove_file(&file_path) {
                        if e.kind() != std::io::ErrorKind::NotFound {
                            result.failed.push(LocalPluginFailure {
                                source_path: sm
                                    .dev_relative_path
                                    .clone()
                                    .unwrap_or_else(|| existing.file.clone()),
                                reason: format!("同步删除插件文件失败: {e}"),
                            });
                            continue;
                        }
                    }
                    state.registry.unregister(&id);
                    let _ = crate::source_catalog::remove_plugin_locked(state, &id);
                    if let Some(meta_path) = plugin_source_meta_path(&dir, &id) {
                        let _ = std::fs::remove_file(meta_path);
                    }
                    needs_reload = true;
                    result.removed.push(LocalPluginRemoved {
                        id,
                        name: existing.meta.name,
                        author: existing.meta.author,
                        file: existing.file,
                    });
                }
            }
        }

        if needs_reload {
            Some(state.advance_js_epoch_locked()?)
        } else {
            None
        }
    };

    if let Some(epoch) = committed_epoch {
        result.total_loaded =
            crate::commands_provider::reload_plugins_at_epoch(state, epoch).await?;
        result.changed = true;
    } else {
        result.total_loaded = state
            .registry
            .manifests()
            .iter()
            .filter(|m| m.kind == "js")
            .count();
        result.changed = false;
    }

    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::AppState;
    use std::sync::Arc;

    fn make_plugin_src(id: &str, name: &str, author: &str, version: &str) -> String {
        format!(
            "/**\n * @id {id}\n * @name {name}\n * @author {author}\n * @version {version}\n */\nglobalThis.plugin = {{\n  home: async () => ({{ sections: [] }}),\n}};\n"
        )
    }

    fn temp_test_dir(tag: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "sourin-local-dev-{tag}-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    async fn test_state(tag: &str) -> (PathBuf, Arc<AppState>) {
        keyring::set_default_credential_builder(keyring::mock::default_credential_builder());
        let data_dir = temp_test_dir(tag);
        for (name, body) in [
            ("github-discovery.json", r#"{"automatic":false}"#),
            ("tvbox-update-schedule.json", r#"{"enabled":false,"intervalSecs":86400}"#),
            ("global-proxy.json", r#"{"mode":"direct","scope":"all"}"#),
        ] {
            std::fs::write(data_dir.join(name), body).unwrap();
        }
        let state = AppState::bootstrap(data_dir.clone()).await.unwrap();
        (data_dir, state)
    }

    #[tokio::test]
    async fn batch_install_files_supports_single_and_multi_with_error_isolation() {
        let (data_dir, state) = test_state("batch-data").await;
        let src_dir = temp_test_dir("batch-src");

        let p1 = src_dir.join("alpha.js");
        let p2 = src_dir.join("beta.js");
        let bad = src_dir.join("broken.js");
        let demo = src_dir.join("demo.js");
        std::fs::write(&p1, make_plugin_src("dev_alpha", "Alpha 源", "alice", "1.0.0")).unwrap();
        std::fs::write(&p2, make_plugin_src("dev_beta", "Beta 源", "alice", "1.0.0")).unwrap();
        std::fs::write(&bad, "/** @id bad_one @name Bad */ globalThis.plugin = {").unwrap();
        std::fs::write(&demo, make_plugin_src("demo", "伪装示例", "alice", "1.0.0")).unwrap();

        let res = install_local_plugin_files(
            &state,
            vec![
                p1.to_string_lossy().into_owned(),
                p2.to_string_lossy().into_owned(),
                bad.to_string_lossy().into_owned(),
                demo.to_string_lossy().into_owned(),
            ],
        )
        .await
        .unwrap();

        assert!(res.changed);
        assert_eq!(res.installed.len(), 2);
        assert_eq!(res.failed.len(), 2);
        assert!(res.conflicts.is_empty());
        assert!(state.registry.get("dev_alpha").is_some());
        assert!(state.registry.get("dev_beta").is_some());

        // 再次安装相同内容应全部走 unchanged 且不触发重载
        let res2 = install_local_plugin_files(
            &state,
            vec![p1.to_string_lossy().into_owned(), p2.to_string_lossy().into_owned()],
        )
        .await
        .unwrap();
        assert!(!res2.changed);
        assert_eq!(res2.unchanged.len(), 2);

        let _ = std::fs::remove_dir_all(&data_dir);
        let _ = std::fs::remove_dir_all(&src_dir);
    }

    #[tokio::test]
    async fn identity_check_blocks_cross_author_or_name_overwrite() {
        let (data_dir, state) = test_state("id-data").await;
        let src_dir = temp_test_dir("id-src");

        let original = src_dir.join("a.js");
        std::fs::write(
            &original,
            make_plugin_src("shared_id", "站点甲", "alice", "1.0.0"),
        )
        .unwrap();
        let first = install_local_plugin_files(&state, vec![original.to_string_lossy().into_owned()])
            .await
            .unwrap();
        assert_eq!(first.installed.len(), 1);

        // 不同作者 + 相同 @id -> 冲突拒绝覆盖
        let other_author = src_dir.join("b.js");
        std::fs::write(
            &other_author,
            make_plugin_src("shared_id", "站点甲", "bob", "2.0.0"),
        )
        .unwrap();
        let conflict_author = install_local_plugin_files(
            &state,
            vec![other_author.to_string_lossy().into_owned()],
        )
        .await
        .unwrap();
        assert!(!conflict_author.changed);
        assert_eq!(conflict_author.conflicts.len(), 1);
        assert_eq!(
            state.registry.get("shared_id").unwrap().manifest().version,
            "1.0.0"
        );

        // 同作者但不同名称 + 相同 @id -> 冲突拒绝覆盖
        let other_name = src_dir.join("c.js");
        std::fs::write(
            &other_name,
            make_plugin_src("shared_id", "站点乙", "alice", "2.0.0"),
        )
        .unwrap();
        let conflict_name = install_local_plugin_files(
            &state,
            vec![other_name.to_string_lossy().into_owned()],
        )
        .await
        .unwrap();
        assert!(!conflict_name.changed);
        assert_eq!(conflict_name.conflicts.len(), 1);

        // 同作者 + 同名（忽略大小写与首尾空格）-> 允许热更新
        let same_owner = src_dir.join("d.js");
        std::fs::write(
            &same_owner,
            make_plugin_src("shared_id", " 站点甲 ", " ALICE ", "1.1.0"),
        )
        .unwrap();
        let updated = install_local_plugin_files(
            &state,
            vec![same_owner.to_string_lossy().into_owned()],
        )
        .await
        .unwrap();
        assert!(updated.changed);
        assert_eq!(updated.updated.len(), 1);
        assert_eq!(
            state.registry.get("shared_id").unwrap().manifest().version,
            "1.1.0"
        );

        let _ = std::fs::remove_dir_all(&data_dir);
        let _ = std::fs::remove_dir_all(&src_dir);
    }

    #[tokio::test]
    async fn dev_directory_watch_recurses_updates_and_sync_deletes_safely() {
        let (data_dir, state) = test_state("watch-data").await;
        let dev_dir = temp_test_dir("watch-dir");
        let other_dir = temp_test_dir("other-dir");

        // 1. 先安装一个外部非开发目录纳管的插件，确认后续同步删除不会误删它
        let external_file = other_dir.join("ext.js");
        std::fs::write(
            &external_file,
            make_plugin_src("ext_keep", "外部源", "community", "1.0.0"),
        )
        .unwrap();
        install_local_plugin_files(&state, vec![external_file.to_string_lossy().into_owned()])
            .await
            .unwrap();

        // 2. 在开发目录嵌套子目录中放置两个插件，同时放一个应被忽略的 node_modules 目录
        let nested = dev_dir.join("nested").join("vod");
        let ignored = dev_dir.join("node_modules");
        std::fs::create_dir_all(&nested).unwrap();
        std::fs::create_dir_all(&ignored).unwrap();
        let f1 = dev_dir.join("root_one.js");
        let f2 = nested.join("sub_two.js");
        let f_ignored = ignored.join("skip.js");
        std::fs::write(&f1, make_plugin_src("dev_root", "根插件", "me", "1.0.0")).unwrap();
        std::fs::write(&f2, make_plugin_src("dev_sub", "子目录插件", "me", "1.0.0")).unwrap();
        std::fs::write(&f_ignored, make_plugin_src("ignored_pkg", "忽略", "me", "1.0.0")).unwrap();

        let sync1 = sync_local_plugin_directory(
            &state,
            &dev_dir.to_string_lossy(),
            true,
            true,
        )
        .await
        .unwrap();
        assert!(sync1.changed);
        assert_eq!(sync1.installed.len(), 2);
        assert!(state.registry.get("dev_root").is_some());
        assert!(state.registry.get("dev_sub").is_some());
        assert!(state.registry.get("ignored_pkg").is_none());
        assert!(state.registry.get("ext_keep").is_some());

        // 3. 修改子目录插件为语法错误（文件仍在磁盘上）：必须保留原插件，不误删
        std::fs::write(&f2, "/** @id dev_sub @name 子目录插件 @author me */ globalThis.plugin = {")
            .unwrap();
        let sync_broken = sync_local_plugin_directory(
            &state,
            &dev_dir.to_string_lossy(),
            true,
            true,
        )
        .await
        .unwrap();
        assert!(!sync_broken.changed);
        assert_eq!(sync_broken.failed.len(), 1);
        assert!(sync_broken.removed.is_empty());
        assert!(state.registry.get("dev_sub").is_some());

        // 4. 修复子目录插件并升版本，同时删除根目录插件 -> 同步更新 + 同步删除
        std::fs::write(&f2, make_plugin_src("dev_sub", "子目录插件", "me", "1.2.0")).unwrap();
        std::fs::remove_file(&f1).unwrap();
        let sync2 = sync_local_plugin_directory(
            &state,
            &dev_dir.to_string_lossy(),
            true,
            true,
        )
        .await
        .unwrap();
        assert!(sync2.changed);
        assert_eq!(sync2.updated.len(), 1);
        assert_eq!(sync2.removed.len(), 1);
        assert_eq!(sync2.removed[0].id, "dev_root");
        assert!(state.registry.get("dev_root").is_none());
        assert_eq!(
            state.registry.get("dev_sub").unwrap().manifest().version,
            "1.2.0"
        );
        // 外部插件完好无损
        assert!(state.registry.get("ext_keep").is_some());

        // 5. 若应用内插件已被其它来源替换（失去 dev_watch_root），删除开发目录文件不应误删
        let internal_dir = plugins_dir(&state.data_dir);
        write_plugin_meta(
            &internal_dir,
            "dev_sub",
            &PluginSourceMeta {
                source_url: Some("https://fixture.invalid/dev_sub.js".into()),
                installed_version: "2.0.0".into(),
                file: "dev_sub.js".into(),
                ..Default::default()
            },
        )
        .unwrap();
        std::fs::remove_file(&f2).unwrap();
        let sync3 = sync_local_plugin_directory(
            &state,
            &dev_dir.to_string_lossy(),
            true,
            true,
        )
        .await
        .unwrap();
        assert!(sync3.removed.is_empty());
        assert!(state.registry.get("dev_sub").is_some());

        // 6. 禁止把内置 plugins/ 目录直接作为外部目录导入或监听
        let err = sync_local_plugin_directory(
            &state,
            &internal_dir.to_string_lossy(),
            true,
            true,
        )
        .await
        .unwrap_err();
        assert!(err.contains("内置插件目录"));

        let _ = std::fs::remove_dir_all(&data_dir);
        let _ = std::fs::remove_dir_all(&dev_dir);
        let _ = std::fs::remove_dir_all(&other_dir);
    }

    #[tokio::test]
    async fn batch_install_entries_works_without_readable_local_path() {
        let (data_dir, state) = test_state("entries-data").await;
        let res = install_local_plugin_entries(
            &state,
            vec![
                LocalPluginSourceEntry {
                    name: "entry_one.js".into(),
                    source: make_plugin_src("entry_one", "直传插件甲", "alice", "1.0.0"),
                },
                LocalPluginSourceEntry {
                    name: "entry_two.js".into(),
                    source: make_plugin_src("entry_two", "直传插件乙", "alice", "1.0.0"),
                },
            ],
        )
        .await
        .unwrap();
        assert!(res.changed);
        assert_eq!(res.installed.len(), 2);
        assert!(state.registry.get("entry_one").is_some());
        assert!(state.registry.get("entry_two").is_some());

        let _ = std::fs::remove_dir_all(&data_dir);
    }

    #[tokio::test]
    async fn p1_14_local_batch_rejects_bad_id_avoids_top_level_side_effects_and_writes_atomically() {
        let (data_dir, state) = test_state("p1-14-local-dev").await;

        // 1. 含目录穿越字符的 @id 被拒绝，且不写盘
        let bad_id_src = r#"/**
 * @id ../evil
 * @name 恶意插件
 * @author attacker
 * @version 1.0.0
 */
globalThis.plugin = { async home() { return []; } };
"#;
        // 2. 含顶层副作用但语法错误的脚本不得执行顶层代码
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

        let side_effect_src = format!(
            "/**\n * @id side_effect_bad\n * @name 副作用测试\n * @author bob\n * @version 1.0.0\n */\nhost.http('GET', '{probe_url}');\nconst broken = (\n"
        );

        let res = install_local_plugin_entries(
            &state,
            vec![
                LocalPluginSourceEntry {
                    name: "evil.js".into(),
                    source: bad_id_src.into(),
                },
                LocalPluginSourceEntry {
                    name: "side_effect.js".into(),
                    source: side_effect_src,
                },
                LocalPluginSourceEntry {
                    name: "good_one.js".into(),
                    source: make_plugin_src("good_one", "正常插件", "alice", "1.0.0"),
                },
            ],
        )
        .await
        .unwrap();

        server.abort();
        assert_eq!(
            hits.load(std::sync::atomic::Ordering::SeqCst),
            0,
            "validate_source_syntax 阶段绝不能执行顶层网络调用"
        );
        assert_eq!(res.failed.len(), 2);
        assert!(res.failed.iter().any(|f| f.reason.contains("非法字符")));
        assert!(res.failed.iter().any(|f| f.reason.contains("脚本校验失败")));
        assert_eq!(res.installed.len(), 1);
        assert_eq!(res.installed[0].id, "good_one");

        let pdir = plugins_dir(&data_dir);
        let leftover_tmp = std::fs::read_dir(&pdir)
            .unwrap()
            .flatten()
            .any(|e| e.path().extension().and_then(|s| s.to_str()) == Some("tmp"));
        assert!(!leftover_tmp, "本地批量原子写完成后不得残留 .tmp 文件");

        let _ = std::fs::remove_dir_all(&data_dir);
    }

    #[tokio::test]
    async fn p1_14_local_batch_check_js_epoch_detects_concurrent_advance() {
        let (data_dir, state) = test_state("p1-14-epoch").await;
        let initial_epoch = {
            let _guard = crate::source_catalog::write_lock().unwrap();
            state.js_epoch_locked()
        };
        {
            let _guard = crate::source_catalog::write_lock().unwrap();
            let advanced = state.advance_js_epoch_locked().unwrap();
            assert!(advanced > initial_epoch);
            let err = state.check_js_epoch_locked(initial_epoch).unwrap_err();
            assert!(err.contains("已过期"), "陈旧 epoch 应被拒绝，实际: {err}");
        }
        let _ = std::fs::remove_dir_all(&data_dir);
    }
}
