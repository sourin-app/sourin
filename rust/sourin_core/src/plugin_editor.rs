//! The editor keeps the link and local JS independently. Only `kind` selects
//! the executable file; an inactive draft is never validated or downloaded.
use crate::{plugins, source_catalog, state::{plugins_dir, AppState}};
use serde::{Deserialize, Serialize};
use std::path::Path;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum InputKind { Link, Source }

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EditorConfig {
    pub kind: InputKind,
    pub link: String,
    pub source: String,
}

pub fn read(state: &AppState, file: &str, id: &str) -> Result<EditorConfig, String> {
    let _guard = source_catalog::write_lock()?;
    let dir = plugins_dir(&state.data_dir);
    let (_, source) = crate::commands_provider::plugin_url_edit_target(&dir, id, Some(file))?;
    let meta = plugins::read_plugin_meta(&dir, id).unwrap_or_default();
    Ok(meta.editor.unwrap_or_else(|| {
        let link = meta.source_url.unwrap_or_default();
        EditorConfig { kind: if link.trim().is_empty() { InputKind::Source } else { InputKind::Link }, link, source }
    }))
}

/// A caught write/catalog failure restores the previous on-disk configuration.
/// Every replacement is staged first; no remove-before-rename window is used.
/// Caller holds the catalog gate. This is not a crash-recovery journal.
pub(crate) fn commit(
    dir: &Path, file: &str, source: &str, meta: &plugins::PluginSourceMeta,
    id: &str, epoch: u64, catalog: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    let meta_path = plugins::plugin_source_meta_path(dir, id).ok_or("插件标识无效")?;
    std::fs::create_dir_all(meta_path.parent().ok_or("插件配置目录无效")?).map_err(|e| e.to_string())?;
    let body = serde_json::to_vec_pretty(meta).map_err(|e| e.to_string())?;
    let entries = [(dir.join(file), source.as_bytes().to_vec()), (meta_path, body)];
    let catalog_path = dir.parent().ok_or("插件目录无效")?.join("source-catalog.json");
    let old_catalog = read_optional(&catalog_path)?;
    let prepared = entries.into_iter().map(|(path, bytes)| {
        let old = read_optional(&path)?;
        Ok((path, bytes, old))
    }).collect::<Result<Vec<_>, String>>()?;
    let mut staged = Vec::new();
    for (path, bytes, old) in prepared {
        let temp = path.with_extension(format!("editor-{}-{epoch}.tmp", std::process::id()));
        if let Err(error) = stage(&temp, &bytes) {
            for (_, temp, _) in &staged { let _ = std::fs::remove_file(temp); }
            return Err(error);
        }
        staged.push((path, temp, old));
    }
    let mut replaced = 0;
    let result = (|| {
        for (path, temp, _) in &staged {
            std::fs::rename(temp, path).map_err(|e| format!("保存插件失败：{e}"))?;
            replaced += 1;
        }
        catalog()
    })();
    if let Err(error) = result {
        let mut errors = vec![error];
        for (path, _, old) in staged.iter().take(replaced).rev() {
            if let Err(e) = restore(path, old.as_deref(), epoch) { errors.push(e); }
        }
        if replaced == staged.len() {
            if let Err(e) = restore(&catalog_path, old_catalog.as_deref(), epoch) { errors.push(e); }
        }
        for (_, temp, _) in &staged { let _ = std::fs::remove_file(temp); }
        return Err(errors.join("；"));
    }
    Ok(())
}

fn read_optional(path: &Path) -> Result<Option<Vec<u8>>, String> {
    match std::fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(format!("读取原配置失败：{e}")),
    }
}

fn stage(path: &Path, bytes: &[u8]) -> Result<(), String> {
    use std::io::Write;
    let mut file = std::fs::OpenOptions::new().write(true).create_new(true).open(path).map_err(|e| e.to_string())?;
    let result = file.write_all(bytes).and_then(|_| file.sync_all()).map_err(|e| e.to_string());
    drop(file);
    if result.is_err() { let _ = std::fs::remove_file(path); }
    result
}

fn restore(path: &Path, bytes: Option<&[u8]>, epoch: u64) -> Result<(), String> {
    if let Some(bytes) = bytes {
        let temp = path.with_extension(format!("restore-{}-{epoch}.tmp", std::process::id()));
        stage(&temp, bytes)?;
        let result = std::fs::rename(&temp, path).map_err(|e| format!("恢复原配置失败：{e}"));
        if result.is_err() { let _ = std::fs::remove_file(temp); }
        result
    } else {
        match std::fs::remove_file(path) {
            Ok(()) => Ok(()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(format!("恢复原配置失败：{e}")),
        }
    }
}

pub async fn save(
    state: &AppState, config: EditorConfig, expected_id: Option<&str>, expected_file: Option<&str>,
) -> Result<serde_json::Value, String> {
    if expected_id.is_some() != expected_file.is_some() { return Err("编辑源需要同时指定标识和文件".into()); }
    let dir = plugins_dir(&state.data_dir);
    let (epoch, existing, origin) = {
        let _guard = source_catalog::write_lock()?;
        let existing = expected_id.map(|id| crate::commands_provider::plugin_url_edit_target(&dir, id, expected_file)).transpose()?;
        let origin = expected_id.and_then(|id| source_catalog::plugin_origin_locked(state, id));
        (state.advance_js_epoch_locked()?, existing, origin)
    };
    let backups = origin.as_ref().map(|o| o.backup_urls.clone()).unwrap_or_default();
    let (source, resolved, used) = if config.kind == InputKind::Link {
        let resolved = plugins::resolve_plugin_url(&config.link)?;
        let pool: Vec<_> = backups.iter().filter(|u| **u != resolved).cloned().collect();
        let urls = source_catalog::validated_urls(&resolved, &pool)?;
        let (source, actual, endpoint) = source_catalog::fetch_validated(&state.proxy, crate::proxy::GLOBAL_PROXY, &urls, None, |text| {
            validate_identity(text, None).map_err(source_catalog::Validation::Invalid)?;
            if expected_id.is_some_and(|id| plugins::parse_meta(text).id != id) {
                return Err(source_catalog::Validation::Terminal("源标识与正在编辑的源不一致".into()));
            }
            plugins::validate_source_syntax(text).map_err(source_catalog::Validation::Invalid)?;
            Ok(text.to_owned())
        }).await?;
        (source, Some(resolved), Some((actual, endpoint)))
    } else {
        validate_identity(&config.source, expected_id)?;
        plugins::validate_source(&config.source).await.map_err(|e| format!("保存失败：{e}"))?;
        (config.source.clone(), None, None)
    };
    let script = plugins::parse_meta(&source);
    let (committed, file) = {
        let _guard = source_catalog::write_lock()?;
        state.check_js_epoch_locked(epoch)?;
        if let Some((file, previous)) = &existing {
            let current = crate::commands_provider::plugin_url_edit_target(&dir, &script.id, Some(file))?;
            if current.1 != *previous { return Err("JS 操作已过期：源已变化".into()); }
        }
        std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
        let file = if let Some((file, _)) = &existing { file.clone() }
            else {
                let matching: Vec<_> = std::fs::read_dir(&dir).map_err(|e| e.to_string())?
                    .filter_map(Result::ok).filter(|entry| entry.path().extension().is_some_and(|e| e == "js"))
                    .filter(|entry| std::fs::read_to_string(entry.path()).ok().is_some_and(|s| plugins::parse_meta(&s).id == script.id)).collect();
                if !matching.is_empty() {
                    crate::commands_provider::plugin_url_edit_target(&dir, &script.id, None)?.0
                } else {
                    let file = format!("{}.js", script.id);
                    if dir.join(&file).exists() { return Err("同名插件文件属于另一个源，请先处理文件冲突".into()); }
                    file
                }
            };
        let mut meta = plugins::read_plugin_meta(&dir, &script.id).unwrap_or_default();
        // Inactive text is only an editor draft, never an active catalog URL.
        if let Some(resolved) = &resolved { meta.source_url = Some(resolved.clone()); }
        meta.editor = Some(config.clone());
        meta.file = file.clone();
        meta.installed_version = script.version.clone();
        meta.installed_at = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0);
        let committed = state.advance_js_epoch_locked()?;
        commit(&dir, &file, &source, &meta, &script.id, committed, || {
            if let (Some(primary), Some((actual, endpoint))) = (&resolved, &used) {
                let pool: Vec<_> = backups.iter().filter(|u| *u != primary).cloned().collect();
                source_catalog::record_plugin_edit_locked(state, &script.id, &script.name, primary, &pool, actual, endpoint)?;
            }
            Ok(())
        })?;
        (committed, file)
    };
    crate::commands_provider::reload_plugins_at_epoch(state, committed).await?;
    Ok(serde_json::json!({"id": script.id, "name": script.name, "version": script.version, "file": file, "bytes": source.len()}))
}

fn validate_identity(source: &str, expected: Option<&str>) -> Result<(), String> {
    let meta = plugins::parse_meta(source);
    if meta.id.is_empty() || !meta.id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_') || meta.name.is_empty() {
        return Err("插件需包含有效的 @id 和 @name".into());
    }
    if meta.id == crate::registry::DEMO_PROVIDER_ID {
        return Err(crate::registry::DEMO_READONLY_ERR.to_string());
    }
    if expected.is_some_and(|id| id != meta.id) { return Err("源标识与正在编辑的源不一致，请使用新增入口".into()); }
    Ok(())
}
