// ═══════════════════════════════════════════════════════════════════════
//  第三方源清单的持久化 —— 从 Tauri lib.rs 搬过来的（2026-09-22）
// ═══════════════════════════════════════════════════════════════════════
//
// # 为什么单独一个文件
//
// 这组函数原来散在 Tauri 的 `lib.rs` 里（`load_persisted` /
// `save_persisted` / `providers_file` / `persist_from_registry`），
// 而 `AppState::bootstrap` 需要它们。
//
// 它们本质是**存储层**的东西，跟 UI 框架无关，所以搬到核心层。
//
// # 原注释里记录的设计意图（保留）
//
// ## 为什么用「内存状态反推」而不是维护一份并行清单
//
// `persist_from_registry` 从 `state.third_party` 反推要写什么，
// 而不是另外维护一份列表 —— 避免两处状态不一致
// （用户移除源后忘了同步清单 = 幽灵源复活）。

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use crate::model::PersistedProvider;
use crate::state::AppState;

static ATOMIC_WRITE_SEQ: AtomicU64 = AtomicU64::new(0);

/// 通用原子写盘：写入同目录唯一临时文件 `.{name}.tmp.{pid}.{seq}` 后 `rename` 替换目标。
///
/// 写入或替换失败时会尽力清理残留临时文件，避免并发写入相互覆盖或遗留半截文件。
pub(crate) fn atomic_write(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)?;
        }
    }
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|n| !n.is_empty())
        .unwrap_or("file");
    let seq = ATOMIC_WRITE_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_name = format!(".{file_name}.tmp.{}.{seq}", std::process::id());
    let tmp = match path.parent() {
        Some(parent) if !parent.as_os_str().is_empty() => parent.join(tmp_name),
        _ => PathBuf::from(tmp_name),
    };
    if let Err(e) = std::fs::write(&tmp, bytes) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    if let Err(e) = std::fs::rename(&tmp, path) {
        let _ = std::fs::remove_file(&tmp);
        return Err(e);
    }
    Ok(())
}

/// 首页源快照缓存文件路径（与 Dart `HomeCache._fileNameFor` 逐字同形）
pub(crate) fn home_cache_file(dir: &Path, provider_id: &str) -> PathBuf {
    let safe: String = provider_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | '-') {
                c
            } else {
                '_'
            }
        })
        .collect();
    dir.join(format!("home-cache-{safe}.json"))
}

/// 清理指定源的首页磁盘缓存（不存在时静默忽略）
pub(crate) fn remove_home_cache(dir: &Path, provider_id: &str) {
    if provider_id.is_empty() {
        return;
    }
    let path = home_cache_file(dir, provider_id);
    if let Err(e) = std::fs::remove_file(&path) {
        if e.kind() != std::io::ErrorKind::NotFound {
            log::warn!("清理首页缓存文件失败（{}）：{e}", path.display());
        }
    }
}

/// 清单文件路径
pub fn providers_file(dir: &Path) -> PathBuf {
    dir.join("third-party-providers.json")
}

/// 读取持久化的第三方源清单
///
/// # 容错
///
/// 文件不存在 → 空列表（首次启动的正常情况）
/// 文件损坏   → 记 warn + 空列表（**不能崩** —— 一份坏 JSON
///              不该让整个应用起不来）
pub fn load_persisted(dir: &Path) -> Vec<PersistedProvider> {
    let p = providers_file(dir);
    match std::fs::read_to_string(&p) {
        Ok(s) => serde_json::from_str(&s).unwrap_or_else(|e| {
            log::warn!("第三方源清单解析失败（将忽略）: {e}");
            Vec::new()
        }),
        Err(_) => Vec::new(),
    }
}

/// 原子写入清单
///
/// # 为什么要「先写临时文件再 rename」
///
/// 直接 `fs::write` 到目标文件，如果写到一半断电/崩溃，
/// 文件就是**半截 JSON** —— 下次启动读不出来，用户的源全丢。
///
/// `rename` 在同一个文件系统内是**原子操作**：
/// 要么还是旧文件，要么已经完整是新文件，不存在中间态。
pub fn save_persisted(dir: &Path, list: &[PersistedProvider]) -> Result<(), String> {
    let p = providers_file(dir);
    let body = serde_json::to_string_pretty(list).map_err(|e| e.to_string())?;
    atomic_write(&p, body.as_bytes()).map_err(|e| format!("写入清单失败: {e}"))?;
    Ok(())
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
    save_persisted(&state.data_dir, &list)
}

// ═══════════════════════════════════════════════════════════════════════
//  恢复失败报告（第19项收口）
// ═══════════════════════════════════════════════════════════════════════

/// 一条「重启后没能恢复的源」
///
/// # 为什么要有这个（而不只是 `log::warn`）
///
/// 用户视角的故障是「我明明导入过这个源，重启后没了」。
/// 日志他在界面里看不到，所以必须有一份**可查询**的记录：
/// ```text
/// data_dir/restore-failures.json
/// [{"id":"tvbox3","api":"csp_UnavailableFixture","reason":"csp_UnavailableFixture 尚未实现"}]
/// ```
/// `reason` 直接用**实现层给的原文**（不二次改写）——
/// 「尚未实现」和「网络失败」是两件事，用户/我们据此决定该等下一个版本还是重试。
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize, PartialEq, Eq)]
pub struct RestoreFailure {
    pub id: String,
    pub api: String,
    pub reason: String,
}

/// 恢复失败报告的文件名
pub fn restore_failures_file(dir: &Path) -> PathBuf {
    dir.join("restore-failures.json")
}

/// 写恢复失败报告（覆盖写；空列表时**删掉旧报告**）
///
/// 为什么空列表要删：上一次的失败报告如果留着，用户会一直看到
/// 一个早就修好的告警 —— 陈旧数据比没有数据更误导。
pub fn write_restore_failures(dir: &Path, rows: &[RestoreFailure]) -> Result<(), String> {
    let p = restore_failures_file(dir);
    if rows.is_empty() {
        let _ = std::fs::remove_file(&p);
        return Ok(());
    }
    let body = serde_json::to_string_pretty(rows).map_err(|e| e.to_string())?;
    atomic_write(&p, body.as_bytes()).map_err(|e| format!("写报告失败: {e}"))?;
    Ok(())
}

/// 恢复失败清单的**对外视图**（FFI 命令 `restore_failures` 的唯一数据源）
///
/// # 为什么单独一个函数，而不是让 ffi 直接拼 JSON
/// 判据只有一份：`count` 与 `items` 必须同源（否则界面可能出现
/// "写了 2 条但说 0 条"这种自相矛盾的读数）。单测也只需要喂一个目录。
///
/// 返回结构（与 Dart 侧 `SourinApi.restoreFailures` 逐字对应）：
/// ```json
/// {"count": 1, "items": [{"id":"…","api":"csp_X","reason":"csp_X 尚未实现"}]}
/// ```
pub fn restore_failures_json(dir: &Path) -> serde_json::Value {
    let rows = load_restore_failures(dir);
    serde_json::json!({
        "count": rows.len(),
        "items": rows,
    })
}

/// 读恢复失败报告（不存在 / 损坏 ⇒ 空列表，**绝不 panic**）
pub fn load_restore_failures(dir: &Path) -> Vec<RestoreFailure> {
    match std::fs::read_to_string(restore_failures_file(dir)) {
        Ok(s) => serde_json::from_str(&s).unwrap_or_else(|e| {
            log::warn!("restore-failures.json 解析失败（将忽略）: {e}");
            Vec::new()
        }),
        Err(_) => Vec::new(),
    }
}

/// 清理恢复失败的持久化源：
/// - `ids == None` 或空切片：清空全部当前记录在 `restore-failures.json` 中的失败源；
/// - `ids == Some(list)`（非空）：按 ID 逐条清理指定失败源。
///
/// 同步从 `third-party-providers.json` 移除待清理源，并更新（为空时删除）`restore-failures.json`。
/// 返回 `{"removed": usize, "remaining": usize, "items": Vec<RestoreFailure>}`。
pub fn clear_restore_failures(
    data_dir: &Path,
    ids: Option<&[String]>,
) -> Result<serde_json::Value, String> {
    let existing = load_restore_failures(data_dir);
    let requested: Option<std::collections::HashSet<&str>> = ids.and_then(|slice| {
        let set: std::collections::HashSet<&str> = slice
            .iter()
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
            .collect();
        if set.is_empty() {
            None
        } else {
            Some(set)
        }
    });

    let mut remaining = Vec::with_capacity(existing.len());
    let mut removed_ids: std::collections::HashSet<String> = std::collections::HashSet::new();
    let mut removed = 0usize;
    for row in existing {
        let should_remove = match &requested {
            None => true,
            Some(set) => set.contains(row.id.as_str()),
        };
        if should_remove {
            removed += 1;
            removed_ids.insert(row.id);
        } else {
            remaining.push(row);
        }
    }

    if !removed_ids.is_empty() {
        if providers_file(data_dir).exists() {
            let persisted = load_persisted(data_dir);
            let before = persisted.len();
            let kept: Vec<PersistedProvider> = persisted
                .into_iter()
                .filter(|item| !removed_ids.contains(item.id()))
                .collect();
            if kept.len() != before {
                save_persisted(data_dir, &kept)?;
            }
        }
        for id in &removed_ids {
            remove_home_cache(data_dir, id);
        }
    }

    write_restore_failures(data_dir, &remaining)?;
    Ok(serde_json::json!({
        "removed": removed,
        "remaining": remaining.len(),
        "items": remaining,
    }))
}

/// 旧源 ID 到主源 ID 的只读别名映射文件（用于去重迁移后的展示与配置回退）。
pub fn provider_aliases_file(dir: &Path) -> PathBuf {
    dir.join("provider-id-aliases.json")
}

pub fn load_provider_aliases(dir: &Path) -> std::collections::HashMap<String, String> {
    match std::fs::read_to_string(provider_aliases_file(dir)) {
        Ok(s) => serde_json::from_str(&s).unwrap_or_else(|e| {
            log::warn!("provider-id-aliases.json 解析失败（将忽略）: {e}");
            std::collections::HashMap::new()
        }),
        Err(_) => std::collections::HashMap::new(),
    }
}

pub fn save_provider_aliases(
    dir: &Path,
    aliases: &std::collections::HashMap<String, String>,
) -> Result<(), String> {
    let p = provider_aliases_file(dir);
    if aliases.is_empty() {
        let _ = std::fs::remove_file(&p);
        return Ok(());
    }
    let body = serde_json::to_string_pretty(aliases).map_err(|e| e.to_string())?;
    atomic_write(&p, body.as_bytes()).map_err(|e| format!("写入源别名表失败: {e}"))?;
    Ok(())
}

pub fn resolve_provider_alias_in(
    aliases: &std::collections::HashMap<String, String>,
    id: &str,
) -> String {
    let mut current = id;
    for _ in 0..8 {
        let Some(next) = aliases.get(current) else {
            break;
        };
        if next.is_empty() || next == current {
            break;
        }
        current = next.as_str();
    }
    current.to_string()
}

pub fn resolve_provider_alias(dir: &Path, id: &str) -> String {
    let aliases = load_provider_aliases(dir);
    resolve_provider_alias_in(&aliases, id)
}

// ═══════════════════════════════════════════════════════════════════════
//  测试
// ═══════════════════════════════════════════════════════════════════════

#[cfg(test)]
mod tests {
    use super::*;

    /// 临时目录（用时间戳保证唯一）
    fn tmp_dir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!(
            "sourin-core-test-{tag}-{}",
            chrono::Utc::now().timestamp_nanos_opt().unwrap_or(0)
        ));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    /// ★ 损坏的清单必须降级为空列表，**不能崩**
    ///
    /// 为什么重要：一份坏 JSON 如果让整个应用起不来，
    /// 用户没有任何自救手段（他不知道该删哪个文件）。
    #[test]
    fn corrupt_file_degrades_to_empty() {
        let dir = tmp_dir("corrupt");
        std::fs::write(providers_file(&dir), "{ this is not json").unwrap();
        let got = load_persisted(&dir);
        assert!(got.is_empty(), "损坏清单应降级为空而不是崩溃");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 不存在的文件 → 空列表（首次启动的正常路径）
    #[test]
    fn missing_file_is_empty_not_error() {
        let dir = tmp_dir("missing");
        assert!(load_persisted(&dir).is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 写入再读出必须一致（含两种变体）
    #[test]
    fn save_load_roundtrip() {
        let dir = tmp_dir("roundtrip");
        let list = vec![
            PersistedProvider::Declarative {
                id: "d1".into(),
                json: r#"{"id":"d1"}"#.into(),
            },
            PersistedProvider::Http {
                id: "h1".into(),
                base_url: "http://127.0.0.1:9999".into(),
                headers: [("X-Test".to_string(), "1".to_string())]
                    .into_iter()
                    .collect(),
            },
        ];
        save_persisted(&dir, &list).unwrap();
        let back = load_persisted(&dir);
        assert_eq!(back.len(), 2, "读回来的条数不对");
        assert_eq!(back[0].id(), "d1");
        assert_eq!(back[1].id(), "h1");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// ★ 原子写：写完不能留下 .tmp 残file
    ///
    /// rename 成功后临时文件应该已经不存在了。
    /// 如果留了，说明 rename 没生效（如跨文件系统），
    /// 那种情况下原子性也是不成立的 —— 必须测。
    #[test]
    fn atomic_write_leaves_no_tmp_file() {
        let dir = tmp_dir("atomic");
        save_persisted(&dir, &[]).unwrap();
        let tmp = providers_file(&dir).with_extension("json.tmp");
        assert!(!tmp.exists(), "原子写不该留下临时文件: {}", tmp.display());
        assert!(providers_file(&dir).exists(), "目标文件应该存在");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 失败报告：写→读一致；空列表 ⇒ 删文件（陈旧告警比没有更糟）
    #[test]
    fn restore_failures_roundtrip_and_cleared_when_empty() {
        let dir = tmp_dir("rf");
        assert!(load_restore_failures(&dir).is_empty(), "没有报告时读出来必须是空");
        let rows = vec![RestoreFailure {
            id: "tvbox3".to_string(),
            api: "csp_UnavailableFixture".to_string(),
            reason: "csp_UnavailableFixture 尚未实现".to_string(),
        }];
        write_restore_failures(&dir, &rows).expect("写报告");
        let got = load_restore_failures(&dir);
        assert_eq!(got, rows, "写进去的必须原样读回来（reason 不许被改写）");
        assert!(restore_failures_file(&dir).exists());
        // 空列表 ⇒ 删掉旧报告
        write_restore_failures(&dir, &[]).expect("清空报告");
        assert!(!restore_failures_file(&dir).exists(), "空报告应删文件，避免陈旧告警");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// 旧清单（`Tvbox` 没有 `ext` 字段）必须照常能读 —— 阴性对照
    #[test]
    fn old_tvbox_json_without_ext_still_loads() {
        let dir = tmp_dir("oldext");
        let body = r#"[{"kind":"tvbox","id":"a","name":"n","api":"csp_Bili","categories":[]}]"#;
        std::fs::write(providers_file(&dir), body).unwrap();
        let got = load_persisted(&dir);
        assert_eq!(got.len(), 1, "旧清单不许整份被丢");
        match &got[0] {
            PersistedProvider::Tvbox { ext, api, .. } => {
                assert_eq!(api, "csp_Bili");
                assert!(ext.is_none(), "缺字段 ⇒ None（不是空串、更不是解析失败）");
            }
            _ => panic!("应识别为 tvbox"),
        }
        let _ = std::fs::remove_dir_all(&dir);
    }


    /// `restore_failures_json`：count 与 items 同源；无报告时是空数组（不是 null）
    #[test]
    fn restore_failures_json_shape_and_empty() {
        let dir = tmp_dir("rfjson");
        let empty = restore_failures_json(&dir);
        assert_eq!(empty["count"], 0, "没有报告时 count 必须是 0：{empty}");
        assert!(
            empty["items"].as_array().map(|a| a.is_empty()).unwrap_or(false),
            "items 必须是空数组（不是 null —— Dart 侧按 List 解析）：{empty}"
        );

        let rows = vec![RestoreFailure {
            id: "tvbox3".to_string(),
            api: "csp_UnavailableFixture".to_string(),
            reason: "csp_UnavailableFixture 尚未实现".to_string(),
        }];
        write_restore_failures(&dir, &rows).expect("写报告");
        let v = restore_failures_json(&dir);
        assert_eq!(v["count"], 1);
        assert_eq!(v["items"][0]["id"], "tvbox3");
        assert_eq!(v["items"][0]["reason"], "csp_UnavailableFixture 尚未实现");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn atomic_write_concurrent_leaves_no_tmp_and_preserves_valid_payload() {
        let dir = tmp_dir("atomic-concurrent");
        let target = dir.join("nested").join("config.json");
        std::thread::scope(|s| {
            for i in 0..8usize {
                let p = target.clone();
                s.spawn(move || {
                    for j in 0..10usize {
                        let payload = format!(r#"{{"worker":{i},"iter":{j}}}"#);
                        atomic_write(&p, payload.as_bytes()).expect("atomic_write");
                    }
                });
            }
        });
        let raw = std::fs::read_to_string(&target).expect("read target");
        let parsed: serde_json::Value = serde_json::from_str(&raw).expect("valid json");
        assert!(parsed.get("worker").is_some());
        let leftovers: Vec<_> = std::fs::read_dir(target.parent().unwrap())
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().contains(".tmp."))
            .collect();
        assert!(leftovers.is_empty(), "不应残留临时文件：{leftovers:?}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn remove_home_cache_sanitizes_provider_id_and_removes_only_target() {
        let dir = tmp_dir("home-cache");
        let special_id = "prov/a:b?c";
        let target = home_cache_file(&dir, special_id);
        assert_eq!(
            target.file_name().unwrap().to_string_lossy(),
            "home-cache-prov_a_b_c.json"
        );
        let sibling = home_cache_file(&dir, "keep-me");
        atomic_write(&target, b"{}").unwrap();
        atomic_write(&sibling, b"{}").unwrap();

        remove_home_cache(&dir, special_id);
        assert!(!target.exists(), "目标首页缓存应被删除");
        assert!(sibling.exists(), "其他源的首页缓存不应受影响");
        // 二次调用幂等不报错
        remove_home_cache(&dir, special_id);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn clear_restore_failures_removes_selected_and_all_and_syncs_persisted() {
        let dir = tmp_dir("clear-rf");
        let persisted = vec![
            PersistedProvider::Tvbox {
                id: "ok-keep".into(),
                name: "正常源".into(),
                api: "https://example.invalid/ok".into(),
                categories: vec![],
                parsers: vec![],
                ext: None,
                searchable: None,
            },
            PersistedProvider::Tvbox {
                id: "bad-1".into(),
                name: "失效源1".into(),
                api: "csp_AppGet".into(),
                categories: vec![],
                parsers: vec![],
                ext: None,
                searchable: None,
            },
            PersistedProvider::Tvbox {
                id: "bad-2".into(),
                name: "失效源2".into(),
                api: "csp_XBPQ".into(),
                categories: vec![],
                parsers: vec![],
                ext: None,
                searchable: None,
            },
        ];
        save_persisted(&dir, &persisted).unwrap();
        write_restore_failures(
            &dir,
            &[
                RestoreFailure {
                    id: "bad-1".into(),
                    api: "csp_AppGet".into(),
                    reason: "缺配1".into(),
                },
                RestoreFailure {
                    id: "bad-2".into(),
                    api: "csp_XBPQ".into(),
                    reason: "缺配2".into(),
                },
            ],
        )
        .unwrap();

        // 1) 按 ID 移除单个失败源（同时传入健康源 ID 不应误删健康源）
        let one = clear_restore_failures(
            &dir,
            Some(&["bad-1".to_string(), "ok-keep".to_string()]),
        )
        .unwrap();
        assert_eq!(one["removed"], 1);
        assert_eq!(one["remaining"], 1);
        assert_eq!(one["items"].as_array().unwrap().len(), 1);
        assert_eq!(one["items"][0]["id"], "bad-2");
        let left_persisted: Vec<String> = load_persisted(&dir)
            .into_iter()
            .map(|p| p.id().to_string())
            .collect();
        assert_eq!(left_persisted, vec!["ok-keep", "bad-2"]);
        assert!(restore_failures_file(&dir).exists());

        // 2) 不传 ids 清空剩余全部失败源并删除 restore-failures.json
        let all = clear_restore_failures(&dir, None).unwrap();
        assert_eq!(all["removed"], 1);
        assert_eq!(all["remaining"], 0);
        assert!(all["items"].as_array().unwrap().is_empty());
        assert!(!restore_failures_file(&dir).exists());
        let final_persisted: Vec<String> = load_persisted(&dir)
            .into_iter()
            .map(|p| p.id().to_string())
            .collect();
        assert_eq!(final_persisted, vec!["ok-keep"]);

        // 3) 再次清空幂等返回 0
        let noop = clear_restore_failures(&dir, None).unwrap();
        assert_eq!(noop["removed"], 0);
        assert_eq!(noop["remaining"], 0);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
