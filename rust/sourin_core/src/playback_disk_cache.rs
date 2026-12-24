//! Persistent playback-only blocks. Explicit data roots; never user downloads.
//! The HTTP transport and playlist rewriting remain owned by streamproxy.
use bytes::Bytes;
use ring::digest::{Context, SHA256};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

pub const DEFAULT_LIMIT_BYTES: u64 = 5 * 1024 * 1024 * 1024;
pub const BLOCK_BYTES: usize = 1024 * 1024;
/// Bounds SQLite plus rollback-journal overhead inside the total cache limit.
pub const METADATA_RESERVE_BYTES: u64 = 20 * 1024 * 1024;
const MAX_LIMIT_BYTES: u64 = 1024 * 1024 * 1024 * 1024;
const ROOT_NAME: &str = "playback-cache-v1";
/// Parallel SHA-256 worker cap during offline reopen verification.
const REOPEN_VERIFY_WORKERS: usize = 4;
/// 仅对已知长度且不超过此上限的 `vod_hls` 分片解除 2 槽下游背压，避免 FFmpeg 暂停读
/// `next_seg` 时把上游连接冻死数十秒；`range_file` 大文件仍保持严格背压。
const HLS_TEE_DECOUPLE_MAX_BYTES: u64 = 32 * 1024 * 1024;
/// 至少包含 4 个媒体分片的点播清单才启用前向并发预读，跳过极短测试/片头清单。
const HLS_PREFETCH_MIN_SEGMENTS: usize = 4;
/// 前向滑动预读窗口：最多向前看 12 个分片且累计时长不超过 75 秒，不一次性拉完整集。
const HLS_PREFETCH_LOOKAHEAD_SEGMENTS: usize = 12;
const HLS_PREFETCH_LOOKAHEAD_MS: u64 = 75_000;
/// 单会话后台预读并发连接上限（实测 4 路并发在跨网丢包下吞吐最优且可控）。
const HLS_PREFETCH_CONCURRENCY: usize = 4;
const HLS_PREFETCH_BOOST_CONCURRENCY: usize = 6;
/// 单分片共享下载与后台预读体积上限。
const HLS_PREFETCH_MAX_SEGMENT_BYTES: u64 = 32 * 1024 * 1024;
/// `vod_hls` 安全快连重试预算（仅超时/中途断连重试，`ConnectionRefused` 立即返回）。
const HLS_FAST_CONNECT_FIRST_TIMEOUT: std::time::Duration = std::time::Duration::from_millis(3_500);
const HLS_FAST_CONNECT_RETRY_TIMEOUT: std::time::Duration = std::time::Duration::from_millis(4_000);
const HLS_FAST_CONNECT_FINAL_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(6);
const HLS_PREFETCH_HEADER_TIMEOUT: std::time::Duration = std::time::Duration::from_millis(3_500);
const HLS_FAST_CONNECT_MAX_RETRIES: usize = 2;
/// 单分片读块空闲超时与慢流 Range 断点接管参数。
const HLS_CHUNK_IDLE_TIMEOUT: std::time::Duration = std::time::Duration::from_millis(3_500);
const HLS_SLOW_OBSERVE_WINDOW: std::time::Duration = std::time::Duration::from_millis(2_500);
const HLS_SLOW_SPEED_THRESHOLD_BPS: u64 = 160 * 1024;
const HLS_TAKEOVER_MIN_REMAINING: u64 = 256 * 1024;
const HLS_TAKEOVER_SPLIT_MIN_BYTES: u64 = 1024 * 1024;
const HLS_MAX_TAKEOVERS_PER_SEGMENT: usize = 3;
/// 播放器长时间无新分片活动后自动暂停后台预读的止损窗口。
const HLS_PREFETCH_IDLE_STOP: std::time::Duration = std::time::Duration::from_secs(60);

type CacheResult<T> = Result<T, String>;
fn error(_: impl std::fmt::Display) -> String {
    "视频播放缓存暂不可用".into()
}
pub fn hash(data: &[u8]) -> String {
    ring::digest::digest(&SHA256, data)
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn key(parts: &[&str]) -> String {
    let mut digest = Context::new(&SHA256);
    for part in parts {
        digest.update(&(part.len() as u64).to_le_bytes());
        digest.update(part.as_bytes());
    }
    digest
        .finish()
        .as_ref()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn plain(path: &Path, directory: bool) -> CacheResult<()> {
    let info = fs::symlink_metadata(path).map_err(error)?;
    #[cfg(windows)]
    let reparse = {
        use std::os::windows::fs::MetadataExt;
        info.file_attributes() & 0x400 != 0
    };
    #[cfg(not(windows))]
    let reparse = false;
    if info.file_type().is_symlink()
        || reparse
        || (directory && !info.is_dir())
        || (!directory && !info.is_file())
    {
        return Err("视频播放缓存路径不可用".into());
    }
    Ok(())
}
fn label(value: &str) -> String {
    value
        .chars()
        .filter(|c| !c.is_control())
        .take(256)
        .collect()
}
fn valid_hash(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

#[derive(Clone, Debug, Deserialize, Serialize)]
pub struct CacheIdentity {
    pub source_id: String,
    pub content_id: String,
    pub episode_id: String,
    pub line_id: String,
    #[serde(default)]
    pub variant_id: String,
}
impl CacheIdentity {
    fn reopen_identity_key(&self) -> CacheResult<String> {
        self.content_key()?;
        Ok(key(&[
            "playback-reopen-v1",
            &self.source_id,
            &self.content_id,
            &self.episode_id,
            &self.line_id,
        ]))
    }

    pub fn content_key(&self) -> CacheResult<String> {
        if [
            &self.source_id,
            &self.content_id,
            &self.episode_id,
            &self.line_id,
        ]
        .iter()
        .any(|s| s.trim().is_empty() || s.len() > 8192 || s.chars().any(char::is_control))
            || self.variant_id.len() > 8192
        {
            return Err("缺少视频缓存内容身份".into());
        }
        Ok(key(&[
            "playback-v1",
            &self.source_id,
            &self.content_id,
            &self.episode_id,
            &self.line_id,
            &self.variant_id,
        ]))
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct Resource {
    pub resource_key: String,
    pub content_key: String,
    pub url_key: String,
    pub effective_locator: String,
    pub kind: String,
    pub content_type: String,
    pub total_bytes: u64,
    pub validator: String,
    pub strong: bool,
    pub complete: bool,
    pub start_ms: Option<u64>,
    pub end_ms: Option<u64>,
    #[serde(skip)]
    pub epoch: u64,
}

struct State {
    db: Connection,
    enabled: bool,
    limit: u64,
    reserved: u64,
    pins: HashMap<i64, usize>,
    rejected_blocks: HashMap<i64, String>,
    blocked: bool,
    last_error: Option<String>,
    epoch: u64,
}

pub struct DiskCache {
    root: PathBuf,
    state: Mutex<State>,
}

type CleanupJob = Box<dyn FnOnce() + Send + 'static>;

fn cleanup_sender() -> &'static std::sync::mpsc::Sender<CleanupJob> {
    static TX: OnceLock<std::sync::mpsc::Sender<CleanupJob>> = OnceLock::new();
    TX.get_or_init(|| {
        let (tx, rx) = std::sync::mpsc::channel::<CleanupJob>();
        let _ = std::thread::Builder::new()
            .name("sourin-cache-cleanup".into())
            .spawn(move || {
                while let Ok(job) = rx.recv() {
                    job();
                }
            });
        tx
    })
}

/// 在 Tokio 运行时上下文中卸载 Drop 阻塞清理到专用后台线程；同步上下文立即执行。
fn offload_or_run_cleanup(job: impl FnOnce() + Send + 'static) {
    if tokio::runtime::Handle::try_current().is_ok() {
        if let Err(err) = cleanup_sender().send(Box::new(job)) {
            (err.0)();
        }
    } else {
        job();
    }
}

fn valid_bucket_name(name: &str) -> bool {
    name.len() == 2
        && name
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

fn blob_bucket(name: &str) -> Option<&str> {
    let stem = name
        .strip_suffix(".blob")
        .or_else(|| name.strip_suffix(".part"))?;
    if valid_hash(stem) {
        Some(&stem[..2])
    } else {
        None
    }
}

fn is_flight_spill_name(name: &str) -> bool {
    name.strip_prefix("flight-")
        .and_then(|rest| rest.strip_suffix(".part"))
        .is_some_and(valid_hash)
}

impl Drop for DiskCache {
    fn drop(&mut self) {
        if let Ok(state) = self.state.lock() {
            let _ = state.db.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
        }
    }
}

pub struct BlockLease {
    cache: Arc<DiskCache>,
    id: i64,
    pub start: u64,
    pub bytes: Bytes,
}
impl AsRef<[u8]> for BlockLease {
    fn as_ref(&self) -> &[u8] {
        self.bytes.as_ref()
    }
}
impl Drop for BlockLease {
    fn drop(&mut self) {
        let cache = self.cache.clone();
        let id = self.id;
        offload_or_run_cleanup(move || {
            let mut state = cache.state.lock().unwrap_or_else(|e| e.into_inner());
            cache.release_pin_locked(&mut state, id);
        });
    }
}

pub struct Reservation {
    cache: Arc<DiskCache>,
    bytes: u64,
}
impl Drop for Reservation {
    fn drop(&mut self) {
        let mut state = self.cache.state.lock().unwrap_or_else(|e| e.into_inner());
        state.reserved = state.reserved.saturating_sub(self.bytes);
    }
}

impl DiskCache {
    pub fn open(data_root: &Path) -> CacheResult<Arc<Self>> {
        if !data_root.is_absolute() {
            return Err("视频播放缓存需要绝对数据目录".into());
        }
        fs::create_dir_all(data_root).map_err(error)?;
        let root = data_root.join(ROOT_NAME);
        fs::create_dir_all(&root).map_err(error)?;
        plain(&root, true)?;
        let blobs = root.join("blocks");
        fs::create_dir_all(&blobs).map_err(error)?;
        plain(&blobs, true)?;
        let index = root.join("index.sqlite");
        if index.exists() {
            plain(&index, false)?;
        }
        let db = Connection::open(&index).map_err(error)?;
        db.busy_timeout(std::time::Duration::from_millis(5000))
            .map_err(error)?;
        // A retained exclusive SQLite connection prevents two processes from
        // sharing an index while their in-memory read/write pins are independent.
        // WAL + NORMAL reduces fsync stalls while 65536 * 4 KiB = 256 MiB supports large catalogs.
        db.execute_batch("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA wal_autocheckpoint=200;
            PRAGMA locking_mode=EXCLUSIVE; PRAGMA page_size=4096; PRAGMA auto_vacuum=INCREMENTAL; PRAGMA max_page_count=65536;
            CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value INTEGER NOT NULL);
            INSERT OR IGNORE INTO settings VALUES ('enabled',1);
            INSERT OR IGNORE INTO settings VALUES ('limit_bytes',5368709120);
            CREATE TABLE IF NOT EXISTS content (
                key TEXT PRIMARY KEY, title TEXT NOT NULL, episode_title TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS resources (
                key TEXT PRIMARY KEY, content_key TEXT NOT NULL, kind TEXT NOT NULL,
                content_type TEXT NOT NULL, total_bytes INTEGER NOT NULL,
                validator TEXT NOT NULL, effective_locator TEXT NOT NULL, strong INTEGER NOT NULL, complete INTEGER NOT NULL,
                start_ms INTEGER, end_ms INTEGER, auth_hash TEXT NOT NULL DEFAULT '');
            CREATE TABLE IF NOT EXISTS aliases (key TEXT PRIMARY KEY, resource_key TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS blocks (
                id INTEGER PRIMARY KEY AUTOINCREMENT, resource_key TEXT NOT NULL,
                start INTEGER NOT NULL, bytes INTEGER NOT NULL, digest TEXT NOT NULL,
                name TEXT NOT NULL UNIQUE, UNIQUE(resource_key,start,bytes));
            CREATE TABLE IF NOT EXISTS reopen_bindings (
                identity_key TEXT NOT NULL, variant_key TEXT NOT NULL, content_key TEXT NOT NULL,
                root_key TEXT NOT NULL, kind TEXT NOT NULL,
                PRIMARY KEY(identity_key,variant_key,content_key,root_key,kind));
            CREATE TABLE IF NOT EXISTS reopen_leaves (
                content_key TEXT NOT NULL, root_key TEXT NOT NULL, leaf_key TEXT NOT NULL,
                PRIMARY KEY(content_key,root_key,leaf_key));
            CREATE INDEX IF NOT EXISTS blocks_by_resource ON blocks(resource_key,start);
            CREATE INDEX IF NOT EXISTS resources_by_locator ON resources(content_key,effective_locator,kind);
            CREATE INDEX IF NOT EXISTS resources_by_content ON resources(content_key);
            CREATE INDEX IF NOT EXISTS aliases_by_resource ON aliases(resource_key);") .map_err(error)?;
        let has_auth_hash = {
            let mut query = db.prepare("PRAGMA table_info(resources)").map_err(error)?;
            let cols = query
                .query_map([], |r| r.get::<_, String>(1))
                .map_err(error)?
                .collect::<Result<Vec<_>, _>>()
                .map_err(error)?;
            cols.iter().any(|name| name == "auth_hash")
        };
        if !has_auth_hash {
            db.execute(
                "ALTER TABLE resources ADD COLUMN auth_hash TEXT NOT NULL DEFAULT ''",
                [],
            )
            .map_err(error)?;
        }
        let enabled = db
            .query_row("SELECT value FROM settings WHERE key='enabled'", [], |r| {
                r.get::<_, i64>(0)
            })
            .map_err(error)?
            != 0;
        let limit = db
            .query_row(
                "SELECT value FROM settings WHERE key='limit_bytes'",
                [],
                |r| r.get::<_, u64>(0),
            )
            .map_err(error)?
            .min(MAX_LIMIT_BYTES);
        let me = Arc::new(Self {
            root,
            state: Mutex::new(State {
                db,
                enabled,
                limit,
                reserved: 0,
                pins: HashMap::new(),
                rejected_blocks: HashMap::new(),
                blocked: false,
                last_error: None,
                epoch: 0,
            }),
        });
        me.recover()?;
        Ok(me)
    }

    fn blob_path_legacy(&self, name: &str) -> PathBuf {
        self.root.join("blocks").join(name)
    }

    fn blob_path_new(&self, name: &str) -> PathBuf {
        if let Some(bucket) = blob_bucket(name) {
            self.root.join("blocks").join(bucket).join(name)
        } else {
            self.blob_path_legacy(name)
        }
    }

    fn resolve_existing_blob_path(&self, name: &str) -> PathBuf {
        let sharded = self.blob_path_new(name);
        if fs::symlink_metadata(&sharded).is_ok() {
            return sharded;
        }
        let legacy = self.blob_path_legacy(name);
        if fs::symlink_metadata(&legacy).is_ok() {
            return legacy;
        }
        sharded
    }

    fn new_flight_spill_path(&self) -> PathBuf {
        let tok: String = super::new_token()
            .chars()
            .chain(std::iter::repeat('0'))
            .take(64)
            .collect::<String>()
            .to_ascii_lowercase();
        self.root.join("blocks").join(format!("flight-{tok}.part"))
    }

    fn recover(&self) -> CacheResult<()> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let rows = {
            let mut query = state
                .db
                .prepare("SELECT id,name,bytes FROM blocks ORDER BY id")
                .map_err(error)?;
            let values = query
                .query_map([], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, u64>(2)?,
                    ))
                })
                .map_err(error)?;
            values.collect::<Result<Vec<_>, _>>().map_err(error)?
        };
        let mut retained_paths = HashSet::new();
        for (id, name, bytes) in rows {
            let safe = name.strip_suffix(".blob").is_some_and(valid_hash);
            let path = self.resolve_existing_blob_path(&name);
            let valid = safe
                && bytes > 0
                && bytes <= BLOCK_BYTES as u64
                && plain(&path, false).is_ok()
                && fs::metadata(&path)
                    .map(|m| m.len() == bytes)
                    .unwrap_or(false);
            if valid {
                retained_paths.insert(path);
            } else {
                // A missing block revokes the resource's complete time span.
                // Commit both changes together so recovery cannot leave a
                // complete alias pointing at a partially removed resource.
                let transaction = state.db.transaction().map_err(error)?;
                transaction
                    .execute(
                        "UPDATE resources SET complete=0 WHERE key=(SELECT resource_key FROM blocks WHERE id=?1)",
                        [id],
                    )
                    .map_err(error)?;
                transaction
                    .execute("DELETE FROM blocks WHERE id=?1", [id])
                    .map_err(error)?;
                transaction.commit().map_err(error)?;
            }
        }
        // Only our own strict-name blobs/parts and flight spill parts are cleaned, never adjacent data.
        for item in fs::read_dir(self.root.join("blocks")).map_err(error)? {
            let item = item.map_err(error)?;
            let item_path = item.path();
            let name = item.file_name().to_string_lossy().into_owned();
            if valid_bucket_name(&name) && plain(&item_path, true).is_ok() {
                if let Ok(sub_entries) = fs::read_dir(&item_path) {
                    for sub in sub_entries.flatten() {
                        let sub_path = sub.path();
                        let sub_name = sub.file_name().to_string_lossy().into_owned();
                        let ours = sub_name
                            .strip_suffix(".blob")
                            .or_else(|| sub_name.strip_suffix(".part"))
                            .is_some_and(valid_hash);
                        if ours
                            && !retained_paths.contains(&sub_path)
                            && plain(&sub_path, false).is_ok()
                        {
                            let _ = fs::remove_file(sub_path);
                        }
                    }
                }
                continue;
            }
            let ours = name
                .strip_suffix(".blob")
                .or_else(|| name.strip_suffix(".part"))
                .is_some_and(valid_hash)
                || is_flight_spill_name(&name);
            if ours && !retained_paths.contains(&item_path) && plain(&item_path, false).is_ok() {
                let _ = fs::remove_file(item_path);
            }
        }
        self.evict_locked(&mut state, 0)?;
        Self::prune_all_orphans_locked(&mut state)?;
        let auto_vacuum: i64 = state
            .db
            .query_row("PRAGMA auto_vacuum", [], |r| r.get(0))
            .unwrap_or(0);
        if auto_vacuum != 2 {
            // Migrate legacy auto_vacuum=NONE indexes once after pruning orphans so
            // freed pages are reclaimed and future incremental_vacuum works.
            let _ = state
                .db
                .execute_batch("PRAGMA auto_vacuum=INCREMENTAL; VACUUM; PRAGMA max_page_count=65536;");
        } else {
            let _ = state.db.execute_batch("PRAGMA incremental_vacuum;");
        }
        Ok(())
    }

    fn used(state: &State) -> CacheResult<u64> {
        state
            .db
            .query_row("SELECT coalesce(sum(bytes),0) FROM blocks", [], |r| {
                r.get(0)
            })
            .map_err(error)
    }

    fn remove_locked_with_resource(
        &self,
        state: &mut State,
        id: i64,
        name: &str,
    ) -> CacheResult<(u64, Option<String>)> {
        if state.pins.contains_key(&id) {
            return Ok((0, None));
        }
        if !name.strip_suffix(".blob").is_some_and(valid_hash) {
            return Err("视频播放缓存索引无效".into());
        }
        let sharded = self.blob_path_new(name);
        let legacy = self.blob_path_legacy(name);
        let mut bytes = 0u64;
        for path in [sharded, legacy] {
            if fs::symlink_metadata(&path).is_ok() {
                plain(&path, false)?;
                bytes = bytes.max(fs::metadata(&path).map(|m| m.len()).unwrap_or(0));
                fs::remove_file(&path).map_err(error)?;
            }
        }
        let resource_key: Option<String> = state
            .db
            .query_row("SELECT resource_key FROM blocks WHERE id=?1", [id], |r| {
                r.get(0)
            })
            .optional()
            .map_err(error)?;
        if let Some(ref rk) = resource_key {
            state
                .db
                .execute("UPDATE resources SET complete=0 WHERE key=?1", [rk])
                .map_err(error)?;
        }
        state
            .db
            .execute("DELETE FROM blocks WHERE id=?1", [id])
            .map_err(error)?;
        state.rejected_blocks.remove(&id);
        Ok((bytes, resource_key))
    }

    fn remove_locked(&self, state: &mut State, id: i64, name: &str) -> CacheResult<u64> {
        // Used by corruption-repair paths (read_block / release_pin_locked): keep the
        // resource row (with complete=0) and its url_aliases so an active Resource handle
        // can re-store and finish_resource in place. Orphan cleanup runs on evict/abandon/clear/recover.
        let (bytes, _) = self.remove_locked_with_resource(state, id, name)?;
        Ok(bytes)
    }

    /// Prune metadata rows whose blocks have all been evicted/removed.
    /// Restricting to `resource_keys` touched by actual deletions guarantees we
    /// never delete an unrelated in-flight `prepare_resource` row.
    fn prune_resource_orphans_locked(
        state: &mut State,
        resource_keys: &[String],
        prune_empty_content: bool,
    ) -> CacheResult<()> {
        if resource_keys.is_empty() {
            return Ok(());
        }
        let unique: HashSet<&str> = resource_keys.iter().map(String::as_str).collect();
        let transaction = state.db.transaction().map_err(error)?;
        let mut affected_contents: HashSet<String> = HashSet::new();
        for rk in unique {
            let has_blocks: bool = transaction
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM blocks WHERE resource_key=?1)",
                    [rk],
                    |r| r.get(0),
                )
                .map_err(error)?;
            if has_blocks {
                continue;
            }
            let content_key: Option<String> = transaction
                .query_row("SELECT content_key FROM resources WHERE key=?1", [rk], |r| {
                    r.get(0)
                })
                .optional()
                .map_err(error)?;
            let alias_keys: Vec<String> = {
                let mut q = transaction
                    .prepare("SELECT key FROM aliases WHERE resource_key=?1")
                    .map_err(error)?;
                let rows = q.query_map([rk], |r| r.get(0)).map_err(error)?;
                rows.collect::<Result<Vec<_>, _>>().map_err(error)?
            };
            transaction
                .execute("DELETE FROM aliases WHERE resource_key=?1", [rk])
                .map_err(error)?;
            transaction
                .execute("DELETE FROM resources WHERE key=?1", [rk])
                .map_err(error)?;
            if let Some(ck) = content_key {
                for ak in &alias_keys {
                    transaction
                        .execute(
                            "DELETE FROM reopen_leaves WHERE content_key=?1 AND leaf_key=?2",
                            params![&ck, ak],
                        )
                        .map_err(error)?;
                    transaction
                        .execute(
                            "DELETE FROM reopen_bindings WHERE content_key=?1 AND root_key=?2 AND kind='range_file'",
                            params![&ck, ak],
                        )
                        .map_err(error)?;
                }
                affected_contents.insert(ck);
            }
        }
        for ck in &affected_contents {
            transaction
                .execute(
                    "DELETE FROM reopen_bindings
                     WHERE content_key=?1 AND kind='vod_hls'
                       AND NOT EXISTS (
                           SELECT 1 FROM reopen_leaves l
                           WHERE l.content_key=reopen_bindings.content_key
                             AND l.root_key=reopen_bindings.root_key
                       )",
                    [ck],
                )
                .map_err(error)?;
            if prune_empty_content {
                transaction
                    .execute(
                        "DELETE FROM content WHERE key=?1
                         AND NOT EXISTS (SELECT 1 FROM resources r WHERE r.content_key=content.key)",
                        [ck],
                    )
                    .map_err(error)?;
            }
        }
        transaction.commit().map_err(error)?;
        Ok(())
    }

    fn prune_content_orphans_locked(state: &mut State, content_key: &str) -> CacheResult<()> {
        let transaction = state.db.transaction().map_err(error)?;
        transaction
            .execute(
                "DELETE FROM resources WHERE content_key=?1
                 AND NOT EXISTS (SELECT 1 FROM blocks b WHERE b.resource_key=resources.key)",
                [content_key],
            )
            .map_err(error)?;
        transaction
            .execute(
                "DELETE FROM aliases WHERE NOT EXISTS (SELECT 1 FROM resources r WHERE r.key=aliases.resource_key)",
                [],
            )
            .map_err(error)?;
        transaction
            .execute(
                "DELETE FROM reopen_leaves WHERE content_key=?1
                 AND NOT EXISTS (
                     SELECT 1 FROM aliases a JOIN resources r ON r.key=a.resource_key
                     WHERE a.key=reopen_leaves.leaf_key AND r.content_key=reopen_leaves.content_key
                 )",
                [content_key],
            )
            .map_err(error)?;
        transaction
            .execute(
                "DELETE FROM reopen_bindings WHERE content_key=?1 AND (
                     (kind='range_file' AND NOT EXISTS (
                         SELECT 1 FROM aliases a JOIN resources r ON r.key=a.resource_key
                         WHERE a.key=reopen_bindings.root_key AND r.content_key=reopen_bindings.content_key
                     ))
                     OR (kind='vod_hls' AND NOT EXISTS (
                         SELECT 1 FROM reopen_leaves l
                         WHERE l.content_key=reopen_bindings.content_key AND l.root_key=reopen_bindings.root_key
                     ))
                     OR kind NOT IN ('range_file','vod_hls')
                 )",
                [content_key],
            )
            .map_err(error)?;
        transaction
            .execute(
                "DELETE FROM content WHERE key=?1
                 AND NOT EXISTS (SELECT 1 FROM resources r WHERE r.content_key=content.key)",
                [content_key],
            )
            .map_err(error)?;
        transaction.commit().map_err(error)?;
        Ok(())
    }

    /// Full metadata GC — safe only when no concurrent `prepare_resource` can be
    /// in flight (`recover()` at startup or full `clear(None)` after epoch bump).
    fn prune_all_orphans_locked(state: &mut State) -> CacheResult<()> {
        let transaction = state.db.transaction().map_err(error)?;
        transaction
            .execute(
                "DELETE FROM resources WHERE NOT EXISTS (SELECT 1 FROM blocks b WHERE b.resource_key=resources.key)",
                [],
            )
            .map_err(error)?;
        transaction
            .execute(
                "DELETE FROM aliases WHERE NOT EXISTS (SELECT 1 FROM resources r WHERE r.key=aliases.resource_key)",
                [],
            )
            .map_err(error)?;
        transaction
            .execute(
                "DELETE FROM reopen_leaves WHERE NOT EXISTS (
                     SELECT 1 FROM aliases a JOIN resources r ON r.key=a.resource_key
                     WHERE a.key=reopen_leaves.leaf_key AND r.content_key=reopen_leaves.content_key
                 )",
                [],
            )
            .map_err(error)?;
        transaction
            .execute(
                "DELETE FROM reopen_bindings WHERE
                     (kind='range_file' AND NOT EXISTS (
                         SELECT 1 FROM aliases a JOIN resources r ON r.key=a.resource_key
                         WHERE a.key=reopen_bindings.root_key AND r.content_key=reopen_bindings.content_key
                     ))
                     OR (kind='vod_hls' AND NOT EXISTS (
                         SELECT 1 FROM reopen_leaves l
                         WHERE l.content_key=reopen_bindings.content_key AND l.root_key=reopen_bindings.root_key
                     ))
                     OR kind NOT IN ('range_file','vod_hls')",
                [],
            )
            .map_err(error)?;
        transaction
            .execute(
                "DELETE FROM content WHERE NOT EXISTS (SELECT 1 FROM resources r WHERE r.content_key=content.key)",
                [],
            )
            .map_err(error)?;
        transaction.commit().map_err(error)?;
        Ok(())
    }

    fn release_pin_locked(&self, state: &mut State, id: i64) {
        let Some(count) = state.pins.get_mut(&id) else {
            return;
        };
        *count -= 1;
        if *count != 0 {
            return;
        }
        state.pins.remove(&id);
        // A rejected file stays protected until every original reader finishes.
        // Removing it now lets the next HTTP retry take the network refill path.
        if let Some(name) = state.rejected_blocks.get(&id).cloned() {
            if let Err(reason) = self.remove_locked(state, id, &name) {
                state.last_error = Some(reason);
            }
        }
    }

    fn evict_locked(&self, state: &mut State, required: u64) -> CacheResult<bool> {
        let used = Self::used(state)?;
        if used.saturating_add(state.reserved).saturating_add(required)
            <= state.limit.saturating_sub(METADATA_RESERVE_BYTES)
        {
            state.blocked = false;
            return Ok(true);
        }
        let rows = {
            let mut query = state
                .db
                .prepare("SELECT id,name FROM blocks ORDER BY id ASC")
                .map_err(error)?;
            let values = query
                .query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))
                .map_err(error)?;
            values.collect::<Result<Vec<_>, _>>().map_err(error)?
        };
        let mut touched_resources = Vec::new();
        let mut ok = false;
        for (id, name) in rows {
            if state.pins.contains_key(&id) {
                continue;
            }
            let (_, rk) = self.remove_locked_with_resource(state, id, &name)?;
            if let Some(rk) = rk {
                touched_resources.push(rk);
            }
            if Self::used(state)?
                .saturating_add(state.reserved)
                .saturating_add(required)
                <= state.limit.saturating_sub(METADATA_RESERVE_BYTES)
            {
                ok = true;
                break;
            }
        }
        if !touched_resources.is_empty() {
            Self::prune_resource_orphans_locked(state, &touched_resources, false)?;
            let _ = state.db.execute_batch("PRAGMA incremental_vacuum(64);");
        }
        state.blocked = !ok;
        Ok(ok)
    }

    pub fn configure(&self, enabled: bool, limit: u64) -> CacheResult<Value> {
        if limit > MAX_LIMIT_BYTES || (limit != 0 && limit <= METADATA_RESERVE_BYTES) {
            return Err("视频播放缓存上限超出支持范围".into());
        }
        let enabled = enabled && limit != 0;
        {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let transaction = state.db.transaction().map_err(error)?;
            transaction
                .execute(
                    "UPDATE settings SET value=?1 WHERE key='enabled'",
                    [if enabled { 1i64 } else { 0 }],
                )
                .map_err(error)?;
            transaction
                .execute(
                    "UPDATE settings SET value=?1 WHERE key='limit_bytes'",
                    [limit],
                )
                .map_err(error)?;
            transaction.commit().map_err(error)?;
            state.enabled = enabled;
            state.limit = limit;
            state.epoch = state.epoch.wrapping_add(1);
            self.evict_locked(&mut state, 0)?;
        }
        self.snapshot()
    }

    pub fn enabled(&self) -> bool {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.enabled && state.limit > METADATA_RESERVE_BYTES
    }

    pub fn register_content(
        &self,
        identity: &CacheIdentity,
        title: &str,
        episode: &str,
    ) -> CacheResult<String> {
        let content = identity.content_key()?;
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.db.execute("INSERT INTO content(key,title,episode_title) VALUES (?1,?2,?3)
            ON CONFLICT(key) DO UPDATE SET title=excluded.title,episode_title=excluded.episode_title",
            params![content,label(title),label(episode)]).map_err(error)?;
        Ok(content)
    }

    pub fn url_key(content: &str, url: &str, headers: &[(String, String)]) -> String {
        let encoded = serde_json::to_vec(headers).unwrap_or_default();
        key(&[content, url, &hash(&encoded)])
    }

    pub fn prepare_resource(
        &self,
        content: &str,
        url: &str,
        headers: &[(String, String)],
        kind: &str,
        content_type: &str,
        total: u64,
        validator: &str,
        strong: bool,
        start_ms: Option<u64>,
        end_ms: Option<u64>,
    ) -> CacheResult<Resource> {
        self.prepare_response_resource(
            content,
            url,
            url,
            headers,
            kind,
            content_type,
            total,
            validator,
            strong,
            start_ms,
            end_ms,
        )
    }

    fn prepare_response_resource(
        &self,
        content: &str,
        url: &str,
        effective: &str,
        headers: &[(String, String)],
        kind: &str,
        content_type: &str,
        total: u64,
        validator: &str,
        strong: bool,
        start_ms: Option<u64>,
        end_ms: Option<u64>,
    ) -> CacheResult<Resource> {
        if !valid_hash(content)
            || total == 0
            || total > i64::MAX as u64
            || !matches!(kind, "range" | "segment" | "manifest" | "key")
            || (kind == "key" && total > MAX_HLS_KEY_BYTES)
        {
            return Err("媒体缓存信息无效".into());
        }
        let requested = locator(url).ok_or("媒体缓存地址类型不支持")?;
        let effective_locator = locator(effective).ok_or("媒体缓存地址类型不支持")?;
        let url_key = Self::url_key(content, url, headers);
        let auth = hash(&serde_json::to_vec(headers).map_err(error)?);
        let version = if strong {
            validator.to_string()
        } else {
            super::new_token()
        };
        // A changed signed URL uses a new alias only after an actual response
        // proves both origin/path scopes, header scope, MIME, length, and version.
        let resource_key = key(&[
            content,
            &url_key,
            &requested,
            &effective_locator,
            &auth,
            kind,
            content_type,
            &total.to_string(),
            &version,
        ]);
        let stored_validator = if strong {
            hash(validator.as_bytes())
        } else {
            String::new()
        };
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.db.execute("INSERT OR IGNORE INTO resources
            (key,content_key,kind,content_type,total_bytes,validator,effective_locator,strong,complete,start_ms,end_ms,auth_hash)
            VALUES (?1,?2,?3,?4,?5,?6,?7,?8,0,?9,?10,?11)",
            params![resource_key,content,kind,content_type,total,stored_validator,effective_locator,strong,start_ms,end_ms,auth]).map_err(error)?;
        Ok(Resource {
            resource_key,
            content_key: content.into(),
            url_key,
            effective_locator,
            kind: kind.into(),
            content_type: content_type.into(),
            total_bytes: total,
            validator: stored_validator,
            strong,
            complete: false,
            start_ms,
            end_ms,
            epoch: state.epoch,
        })
    }

    pub fn lookup(
        &self,
        content: &str,
        url: &str,
        headers: &[(String, String)],
    ) -> CacheResult<Option<Resource>> {
        self.lookup_alias(content, Self::url_key(content, url, headers))
    }

    fn lookup_alias(&self, content: &str, url_key: String) -> CacheResult<Option<Resource>> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if !state.enabled || state.limit <= METADATA_RESERVE_BYTES {
            return Ok(None);
        }
        state.db.query_row("SELECT r.key,r.content_key,r.kind,r.content_type,r.total_bytes,r.validator,r.effective_locator,r.strong,r.complete,r.start_ms,r.end_ms
            FROM resources r JOIN aliases a ON a.resource_key=r.key WHERE a.key=?1 AND r.content_key=?2 AND (r.strong=1 OR r.complete=1)", params![url_key,content], |r| Ok(Resource {
                resource_key:r.get(0)?,content_key:r.get(1)?,url_key:url_key.clone(),kind:r.get(2)?,content_type:r.get(3)?,total_bytes:r.get(4)?,validator:r.get(5)?,effective_locator:r.get(6)?,strong:r.get(7)?,complete:r.get(8)?,start_ms:r.get(9)?,end_ms:r.get(10)?,epoch:state.epoch,
            })).optional().map_err(error)
    }

    fn lookup_complete_by_locator(
        self: &Arc<Self>,
        content: &str,
        url: &str,
        headers: &[(String, String)],
        expected_kind: &str,
    ) -> CacheResult<Option<Resource>> {
        if !valid_hash(content) || !matches!(expected_kind, "segment" | "key") {
            return Ok(None);
        }
        let Some(effective_locator) = locator(url) else {
            return Ok(None);
        };
        let url_key = Self::url_key(content, url, headers);
        let auth = hash(&serde_json::to_vec(headers).map_err(error)?);
        let empty_headers = headers.is_empty();
        let candidates = {
            let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if !state.enabled || state.limit <= METADATA_RESERVE_BYTES {
                return Ok(None);
            }
            let mut query = state
                .db
                .prepare(
                    "SELECT r.key,r.content_key,r.kind,r.content_type,r.total_bytes,r.validator,r.effective_locator,r.strong,r.complete,r.start_ms,r.end_ms
                     FROM resources r
                     WHERE r.content_key=?1 AND r.effective_locator=?2 AND r.kind=?3 AND r.complete=1
                       AND (r.auth_hash=?4 OR (r.auth_hash='' AND ?5=1))
                     ORDER BY (SELECT coalesce(max(b.id),0) FROM blocks b WHERE b.resource_key=r.key) DESC
                     LIMIT 8",
                )
                .map_err(error)?;
            let rows = query
                .query_map(
                    params![content, effective_locator, expected_kind, auth, empty_headers],
                    |r| {
                        Ok(Resource {
                            resource_key: r.get(0)?,
                            content_key: r.get(1)?,
                            url_key: url_key.clone(),
                            kind: r.get(2)?,
                            content_type: r.get(3)?,
                            total_bytes: r.get(4)?,
                            validator: r.get(5)?,
                            effective_locator: r.get(6)?,
                            strong: r.get(7)?,
                            complete: r.get(8)?,
                            start_ms: r.get(9)?,
                            end_ms: r.get(10)?,
                            epoch: state.epoch,
                        })
                    },
                )
                .map_err(error)?;
            rows.collect::<Result<Vec<_>, _>>().map_err(error)?
        };
        // Reuse only when a single verified complete representation exists for
        // this content_key + effective_locator + kind; never guess between variants.
        let mut verified = Vec::new();
        for candidate in candidates {
            if self.verify_full(&candidate)?.is_some() {
                verified.push(candidate);
            }
        }
        if verified.len() == 1 {
            let hit = verified.into_iter().next().unwrap();
            // Bind the refreshed signed URL alias to this verified complete resource
            // so reopen/offline manifest lookups for the new leaf can reuse it too.
            let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            if state.enabled && hit.epoch == state.epoch {
                let _ = state.db.execute(
                    "INSERT INTO aliases VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET resource_key=excluded.resource_key",
                    params![hit.url_key, hit.resource_key],
                );
            }
            Ok(Some(hit))
        } else {
            Ok(None)
        }
    }

    pub fn reserve(self: &Arc<Self>, bytes: u64) -> CacheResult<Option<Reservation>> {
        if bytes == 0 || bytes > BLOCK_BYTES as u64 {
            return Ok(None);
        }
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if !state.enabled
            || state.limit <= METADATA_RESERVE_BYTES
            || !self.evict_locked(&mut state, bytes)?
        {
            return Ok(None);
        }
        state.reserved = state.reserved.saturating_add(bytes);
        Ok(Some(Reservation {
            cache: self.clone(),
            bytes,
        }))
    }

    // The caller holds the state mutex, so index ownership and body pins cannot
    // change during this bounded physical check. Later pub reads still rehash.
    fn stored_block_matches(&self, name: &str, len: u64, digest: &str) -> CacheResult<bool> {
        if !name.strip_suffix(".blob").is_some_and(valid_hash)
            || !valid_hash(digest)
            || len == 0
            || len > BLOCK_BYTES as u64
        {
            return Err("视频播放缓存索引无效".into());
        }
        plain(&self.root, true)?;
        let blocks = self.root.join("blocks");
        plain(&blocks, true)?;
        let path = self.resolve_existing_blob_path(name);
        if let Some(parent) = path.parent() {
            if parent != blocks {
                if fs::symlink_metadata(parent).is_ok() {
                    plain(parent, true)?;
                } else {
                    return Ok(false);
                }
            }
        }
        match fs::symlink_metadata(&path) {
            Ok(_) => {}
            Err(reason) if reason.kind() == std::io::ErrorKind::NotFound => return Ok(false),
            Err(reason) => return Err(error(reason)),
        }
        plain(&path, false)?;
        let mut file = match File::open(&path) {
            Ok(file) => file,
            Err(reason) if reason.kind() == std::io::ErrorKind::NotFound => return Ok(false),
            Err(reason) => return Err(error(reason)),
        };
        let mut bytes = Vec::with_capacity(len as usize);
        std::io::Read::take(&mut file, len + 1)
            .read_to_end(&mut bytes)
            .map_err(error)?;
        Ok(bytes.len() as u64 == len && hash(&bytes) == digest)
    }

    // This repair-only transaction does not alter general FIFO eviction/clear.
    // File cleanup and SQLite commit are separate steps, not a cross-layer atom.
    fn invalidate_same_digest_locked(
        &self,
        state: &mut State,
        id: i64,
        name: &str,
    ) -> CacheResult<bool> {
        state.last_error = Some("部分缓存校验失败，将重新读取网络".into());
        if state.pins.contains_key(&id) {
            state.db.execute(
                "UPDATE resources SET complete=0 WHERE key=(SELECT resource_key FROM blocks WHERE id=?1)",
                [id],
            ).map_err(error)?;
            state.rejected_blocks.insert(id, name.to_string());
            return Ok(false); // Keep the pinned row/file and immutable in-flight body.
        }
        if !name.strip_suffix(".blob").is_some_and(valid_hash) {
            return Err("视频播放缓存索引无效".into());
        }
        let sharded = self.blob_path_new(name);
        let legacy = self.blob_path_legacy(name);
        for path in [sharded, legacy] {
            match fs::symlink_metadata(&path) {
                Ok(_) => {
                    plain(&path, false)?;
                    fs::remove_file(&path).map_err(error)?;
                }
                Err(reason) if reason.kind() == std::io::ErrorKind::NotFound => {}
                Err(reason) => return Err(error(reason)),
            }
        }
        let transaction = state.db.transaction().map_err(error)?;
        transaction.execute(
            "UPDATE resources SET complete=0 WHERE key=(SELECT resource_key FROM blocks WHERE id=?1)",
            [id],
        ).map_err(error)?;
        transaction.execute("DELETE FROM blocks WHERE id=?1", [id]).map_err(error)?;
        transaction.commit().map_err(error)?;
        state.rejected_blocks.remove(&id);
        Ok(true) // Re-enter the original reservation/write/admission path.
    }

    pub fn store_block(
        self: &Arc<Self>,
        resource: &Resource,
        start: u64,
        data: &[u8],
    ) -> CacheResult<bool> {
        let len = data.len() as u64;
        if len == 0
            || data.len() > BLOCK_BYTES
            || start
                .checked_add(len)
                .is_none_or(|end| end > resource.total_bytes)
        {
            return Ok(false);
        }
        let digest = hash(data);
        {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let existing: Option<(i64, String, String)> = state
                .db
                .query_row(
                    "SELECT id,digest,name FROM blocks WHERE resource_key=?1 AND start=?2 AND bytes=?3",
                    params![resource.resource_key, start, len],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional()
                .map_err(error)?;
            if !state.enabled || resource.epoch != state.epoch {
                return Ok(false);
            }
            if let Some((id, existing_digest, existing_name)) = existing {
                if existing_digest != digest {
                    return Err("媒体版本校验不一致".into());
                }
                if self.stored_block_matches(&existing_name, len, &existing_digest)? {
                    return Ok(true);
                }
                if !self.invalidate_same_digest_locked(&mut state, id, &existing_name)? {
                    return Ok(false);
                }
            }
        }
        let Some(_reservation) = self.reserve(len)? else {
            return Ok(false);
        };
        let name = format!(
            "{}.blob",
            key(&[
                &resource.resource_key,
                &start.to_string(),
                &len.to_string(),
                &digest
            ])
        );
        let part = format!(
            "{}.part",
            super::new_token()
                .chars()
                .chain(std::iter::repeat('0'))
                .take(64)
                .collect::<String>()
                .to_ascii_lowercase()
        );
        let blocks_dir = self.root.join("blocks");
        let final_path = self.blob_path_new(&name);
        let bucket_dir = final_path.parent().unwrap_or(&blocks_dir);
        fs::create_dir_all(bucket_dir).map_err(error)?;
        plain(bucket_dir, true)?;
        let pending = bucket_dir.join(&part);
        let legacy_path = self.blob_path_legacy(&name);
        let result = (|| -> CacheResult<bool> {
            let mut file = OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&pending)
                .map_err(error)?;
            file.write_all(data).map_err(error)?;
            file.sync_all().map_err(error)?;
            drop(file);
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            // Configuration/clear may have changed while the owned write ran.
            if !state.enabled
                || resource.epoch != state.epoch
                || Self::used(&state)?.saturating_add(state.reserved)
                    > state.limit.saturating_sub(METADATA_RESERVE_BYTES)
            {
                return Ok(false);
            }
            let existing: Option<(i64, String, String)> = state
                .db
                .query_row(
                    "SELECT id,digest,name FROM blocks WHERE resource_key=?1 AND start=?2 AND bytes=?3",
                    params![resource.resource_key, start, len],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional()
                .map_err(error)?;
            if let Some((id, existing_digest, existing_name)) = existing {
                if existing_digest != digest {
                    return Err("媒体版本校验不一致".into());
                }
                if self.stored_block_matches(&existing_name, len, &existing_digest)? {
                    return Ok(true);
                }
                if !self.invalidate_same_digest_locked(&mut state, id, &existing_name)? {
                    return Ok(false);
                }
            }
            if final_path.exists() {
                plain(&final_path, false)?;
                fs::remove_file(&final_path).map_err(error)?;
            }
            fs::rename(&pending, &final_path).map_err(error)?;
            if legacy_path != final_path && fs::symlink_metadata(&legacy_path).is_ok() {
                plain(&legacy_path, false)?;
                let _ = fs::remove_file(&legacy_path);
            }
            let transaction = state.db.transaction().map_err(error)?;
            transaction.execute("INSERT INTO blocks(resource_key,start,bytes,digest,name) VALUES (?1,?2,?3,?4,?5)",
                params![resource.resource_key,start,len,digest,name]).map_err(error)?;
            if resource.strong {
                transaction.execute("INSERT INTO aliases VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET resource_key=excluded.resource_key",
                    params![resource.url_key,resource.resource_key]).map_err(error)?;
            }
            transaction.commit().map_err(error)?;
            Ok(true)
        })();
        let _ = fs::remove_file(&pending);
        if result.is_err() {
            let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let referenced: bool = state
                .db
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM blocks WHERE name=?1)",
                    [&name],
                    |r| r.get(0),
                )
                .unwrap_or(true);
            if !referenced {
                let _ = fs::remove_file(&final_path);
            }
        }
        result
    }

    pub fn finish_resource(&self, resource: &Resource) -> CacheResult<()> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if resource.epoch != state.epoch {
            return Ok(());
        }
        let ranges = Self::ranges_locked(&state, &resource.resource_key)?;
        let mut covered = 0;
        for (start, end) in ranges {
            if start > covered {
                return Ok(());
            }
            covered = covered.max(end);
        }
        if covered != resource.total_bytes {
            return Ok(());
        }
        let transaction = state.db.transaction().map_err(error)?;
        transaction
            .execute(
                "UPDATE resources SET complete=1 WHERE key=?1",
                [&resource.resource_key],
            )
            .map_err(error)?;
        transaction.execute("INSERT INTO aliases VALUES (?1,?2) ON CONFLICT(key) DO UPDATE SET resource_key=excluded.resource_key",
            params![resource.url_key,resource.resource_key]).map_err(error)?;
        transaction.commit().map_err(error)?;
        Ok(())
    }

    fn ranges_locked(state: &State, resource: &str) -> CacheResult<Vec<(u64, u64)>> {
        let mut q = state
            .db
            .prepare("SELECT start,start+bytes FROM blocks WHERE resource_key=?1 ORDER BY start,id")
            .map_err(error)?;
        let rows = q
            .query_map([resource], |r| Ok((r.get(0)?, r.get(1)?)))
            .map_err(error)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(error)
    }

    fn verify_blob_file(&self, name: &str, len: u64, digest: &str) -> CacheResult<Vec<u8>> {
        let blocks = self.root.join("blocks");
        let path = self.resolve_existing_blob_path(name);
        if let Some(parent) = path.parent() {
            if parent != blocks {
                plain(parent, true)?;
            }
        }
        plain(&path, false)?;
        let mut file = File::open(&path).map_err(error)?;
        let mut data = Vec::with_capacity(len as usize);
        std::io::Read::take(&mut file, len + 1)
            .read_to_end(&mut data)
            .map_err(error)?;
        if data.len() as u64 != len || hash(&data) != digest {
            return Err("媒体缓存块校验失败".into());
        }
        Ok(data)
    }

    pub fn read_block(
        self: &Arc<Self>,
        resource: &Resource,
        offset: u64,
    ) -> CacheResult<Option<BlockLease>> {
        struct SinglePinGuard {
            cache: Arc<DiskCache>,
            id: i64,
            armed: bool,
        }
        impl Drop for SinglePinGuard {
            fn drop(&mut self) {
                if self.armed {
                    let mut state = self.cache.state.lock().unwrap_or_else(|e| e.into_inner());
                    self.cache.release_pin_locked(&mut state, self.id);
                }
            }
        }
        let (id, start, len, digest, name, mut pin_guard) = {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            let row: Option<(i64, u64, u64, String, String)> = state
                .db
                .query_row(
                    "SELECT id,start,bytes,digest,name FROM blocks WHERE resource_key=?1 AND start<=?2 AND start+bytes>?2 ORDER BY start DESC,id LIMIT 1",
                    params![resource.resource_key, offset],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
                )
                .optional()
                .map_err(error)?;
            let Some((id, start, len, digest, name)) = row else {
                return Ok(None);
            };
            if !state.enabled && !state.pins.contains_key(&id) {
                return Ok(None);
            }
            if !name.strip_suffix(".blob").is_some_and(valid_hash) {
                return Err("视频播放缓存索引无效".into());
            }
            // Pin before releasing state lock so eviction/clear cannot unlink the blob
            // while we perform disk I/O and SHA-256 outside the mutex.
            *state.pins.entry(id).or_insert(0) += 1;
            let guard = SinglePinGuard {
                cache: self.clone(),
                id,
                armed: true,
            };
            (id, start, len, digest, name, guard)
        };
        let read = self.verify_blob_file(&name, len, &digest);
        match read {
            Ok(data) => {
                pin_guard.armed = false;
                Ok(Some(BlockLease {
                    cache: self.clone(),
                    id,
                    start,
                    bytes: Bytes::from(data),
                }))
            }
            Err(_) => {
                let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
                state.last_error = Some("部分缓存校验失败，将重新读取网络".into());
                state
                    .db
                    .execute(
                        "UPDATE resources SET complete=0 WHERE key=?1",
                        [&resource.resource_key],
                    )
                    .map_err(error)?;
                pin_guard.armed = false;
                if state.pins.get(&id).copied().unwrap_or(0) <= 1 {
                    state.pins.remove(&id);
                    self.remove_locked(&mut state, id, &name)?;
                } else {
                    state.rejected_blocks.insert(id, name);
                    self.release_pin_locked(&mut state, id);
                }
                Ok(None)
            }
        }
    }

    pub fn clear(&self, content: Option<&str>) -> CacheResult<Value> {
        if content.is_some_and(|key| !valid_hash(key)) {
            return Err("缓存项目身份无效".into());
        }
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.epoch = state.epoch.wrapping_add(1);
        let rows = {
            let mut q=state.db.prepare("SELECT b.id,b.name FROM blocks b JOIN resources r ON r.key=b.resource_key WHERE (?1 IS NULL OR r.content_key=?1) ORDER BY b.id").map_err(error)?;
            let rows = q
                .query_map([content], |r| {
                    Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
                })
                .map_err(error)?;
            rows.collect::<Result<Vec<_>, _>>().map_err(error)?
        };
        let (mut deleted, mut skipped, mut freed) = (0u64, 0u64, 0u64);
        let mut touched_resources = Vec::new();
        for (id, name) in rows {
            if state.pins.contains_key(&id) {
                skipped += 1;
                continue;
            }
            let (bytes, rk) = self.remove_locked_with_resource(&mut state, id, &name)?;
            if let Some(rk) = rk {
                touched_resources.push(rk);
            }
            freed += bytes;
            deleted += 1;
        }
        if let Some(ck) = content {
            if skipped == 0 {
                Self::prune_content_orphans_locked(&mut state, ck)?;
            } else {
                Self::prune_resource_orphans_locked(&mut state, &touched_resources, false)?;
            }
        } else if skipped == 0 {
            Self::prune_all_orphans_locked(&mut state)?;
        } else {
            Self::prune_resource_orphans_locked(&mut state, &touched_resources, false)?;
        }
        let _ = state.db.execute_batch("PRAGMA incremental_vacuum;");
        Ok(
            json!({"deleted_blocks":deleted,"freed_bytes":freed,"skipped_pinned_blocks":skipped,"reserved_bytes":state.reserved}),
        )
    }

    pub fn snapshot(&self) -> CacheResult<Value> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let used = Self::used(&state)?;
        let index_bytes = [
            "index.sqlite",
            "index.sqlite-journal",
            "index.sqlite-wal",
            "index.sqlite-shm",
        ]
            .into_iter()
            .filter_map(|name| fs::metadata(self.root.join(name)).ok())
            .map(|m| m.len())
            .sum::<u64>();
        let mut q=state.db.prepare("SELECT c.key,c.title,c.episode_title,count(b.id),coalesce(sum(b.bytes),0),min(b.id)
            FROM content c JOIN resources r ON r.content_key=c.key JOIN blocks b ON b.resource_key=r.key
            GROUP BY c.key ORDER BY min(b.id)").map_err(error)?;
        let rows = q
            .query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, u64>(3)?,
                    r.get::<_, u64>(4)?,
                    r.get::<_, u64>(5)?,
                ))
            })
            .map_err(error)?;
        let mut entries = Vec::new();
        for row in rows {
            let (key, title, episode, blocks, bytes, sequence) = row.map_err(error)?;
            let mut qr=state.db.prepare("SELECT r.kind,b.start,b.start+b.bytes,r.total_bytes,CASE WHEN r.complete=1 THEN r.start_ms ELSE NULL END,CASE WHEN r.complete=1 THEN r.end_ms ELSE NULL END FROM blocks b JOIN resources r ON r.key=b.resource_key WHERE r.content_key=?1 ORDER BY r.key,b.start").map_err(error)?;
            let ranges=qr.query_map([&key],|r|Ok(json!({"kind":r.get::<_,String>(0)?,"start_bytes":r.get::<_,u64>(1)?,"end_bytes_exclusive":r.get::<_,u64>(2)?,"total_bytes":r.get::<_,u64>(3)?,"start_ms":r.get::<_,Option<u64>>(4)?,"end_ms":r.get::<_,Option<u64>>(5)?}))).map_err(error)?
                .collect::<Result<Vec<_>,_>>().map_err(error)?;
            entries.push(json!({"content_key":key,"title":title,"episode_title":episode,"blocks":blocks,"bytes":bytes,"admission_sequence":sequence,"ranges":ranges}));
        }
        Ok(
            json!({"enabled":state.enabled,"limit_bytes":state.limit,"used_bytes":used,"reserved_bytes":state.reserved,
            "pinned_blocks":state.pins.len(),"metadata_bytes":index_bytes,"data_capacity_bytes":state.limit.saturating_sub(METADATA_RESERVE_BYTES),
            "prefetch_paused":state.blocked || used.saturating_add(state.reserved)>state.limit.saturating_sub(METADATA_RESERVE_BYTES),
            "over_limit":used>state.limit.saturating_sub(METADATA_RESERVE_BYTES),"entries":entries,"last_error":state.last_error,
            "format_version":1,"policy":"fifo-admission","background_prefetch":false}),
        )
    }
}

// Identity lookup stores opaque references only; no locator, headers or token is persisted.
impl DiskCache {
    fn bind_reopen(
        &self,
        identity: &str,
        variant: &str,
        content: &str,
        root: &str,
        kind: &str,
    ) -> CacheResult<()> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state
            .db
            .execute(
                "INSERT OR IGNORE INTO reopen_bindings VALUES (?1,?2,?3,?4,?5)",
                params![identity, variant, content, root, kind],
            )
            .map_err(error)?;
        Ok(())
    }
    fn link_leaf(&self, content: &str, root: &str, leaf: &str) -> CacheResult<()> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state
            .db
            .execute(
                "INSERT OR IGNORE INTO reopen_leaves VALUES (?1,?2,?3)",
                params![content, root, leaf],
            )
            .map_err(error)?;
        Ok(())
    }
    fn leaf_aliases(&self, content: &str, root: &str) -> CacheResult<Vec<String>> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut q = state.db.prepare("SELECT leaf_key FROM reopen_leaves WHERE content_key=?1 AND root_key=?2 ORDER BY leaf_key LIMIT 129").map_err(error)?;
        let rows = q
            .query_map(params![content, root], |r| r.get(0))
            .map_err(error)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(error)
    }
    fn bindings(
        &self,
        identity: &str,
        variant: Option<&str>,
    ) -> CacheResult<Vec<(String, String, String)>> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let mut q = state.db.prepare("SELECT content_key,root_key,kind FROM reopen_bindings WHERE identity_key=?1 AND (?2 IS NULL OR variant_key=?2) ORDER BY content_key,root_key,kind LIMIT 129").map_err(error)?;
        let rows = q
            .query_map(params![identity, variant], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .map_err(error)?;
        rows.collect::<Result<Vec<_>, _>>().map_err(error)
    }
    fn current_epoch(&self, epoch: u64) -> bool {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.enabled && state.limit > METADATA_RESERVE_BYTES && state.epoch == epoch
    }
    fn verify_full(self: &Arc<Self>, resource: &Resource) -> CacheResult<Option<RangeLease>> {
        if !resource.complete || resource.total_bytes == 0 || !self.current_epoch(resource.epoch) {
            return Ok(None);
        }
        let Some((lease, end)) = self.pin_range(resource, 0, resource.total_bytes - 1, false)?
        else {
            return Ok(None);
        };
        if end + 1 != resource.total_bytes {
            return Ok(None);
        }
        let mut offset = 0;
        while offset < resource.total_bytes {
            let Some(block) = self.read_block(resource, offset)? else {
                return Ok(None);
            };
            let next = block
                .start
                .checked_add(block.bytes.len() as u64)
                .ok_or("缓存范围无效")?;
            if next <= offset || next > resource.total_bytes {
                return Ok(None);
            }
            offset = next;
        }
        Ok(self.current_epoch(resource.epoch).then_some(lease))
    }
}

pub(super) struct CacheOnlySession {
    cache: Arc<DiskCache>,
    content_key: String,
    root_alias: String,
    kind: String,
    resources: HashMap<String, Resource>,
    leaf: Option<SavedLeaf>,
    epoch: u64,
}

fn same_cached_representation(a: &CacheOnlySession, b: &CacheOnlySession) -> bool {
    if a.content_key != b.content_key || a.kind != b.kind {
        return false;
    }
    match a.kind.as_str() {
        "range_file" => a
            .resources
            .get(&a.root_alias)
            .zip(b.resources.get(&b.root_alias))
            .is_some_and(|(ra, rb)| ra.resource_key == rb.resource_key),
        "vod_hls" => {
            let (Some(la), Some(lb)) = (&a.leaf, &b.leaf) else {
                return false;
            };
            if la.lines.len() != lb.lines.len() {
                return false;
            }
            la.lines.iter().zip(lb.lines.iter()).all(|(xa, xb)| match (xa, xb) {
                (SavedLine::Tag(ta), SavedLine::Tag(tb)) => ta == tb,
                (SavedLine::Segment(ia), SavedLine::Segment(ib))
                | (SavedLine::Init(ia), SavedLine::Init(ib)) => a
                    .resources
                    .get(ia)
                    .zip(b.resources.get(ib))
                    .is_some_and(|(ra, rb)| ra.resource_key == rb.resource_key),
                (
                    SavedLine::Key { id: ia, iv: iva },
                    SavedLine::Key { id: ib, iv: ivb },
                ) => {
                    iva == ivb
                        && a.resources
                            .get(ia)
                            .zip(b.resources.get(ib))
                            .is_some_and(|(ra, rb)| ra.resource_key == rb.resource_key)
                }
                _ => false,
            })
        }
        _ => false,
    }
}
#[derive(Default)]
pub(super) struct CacheOnlyTable {
    sessions: HashMap<String, Arc<CacheOnlySession>>,
    order: VecDeque<String>,
}
impl CacheOnlyTable {
    fn issue(&mut self, session: CacheOnlySession) -> String {
        // Separate capabilities: none of these tokens exists in hdr_table or /p.
        let token = key(&[&super::new_token(), &super::new_token()]);
        while self.order.len() >= 64 {
            if let Some(old) = self.order.pop_front() {
                self.sessions.remove(&old);
            }
        }
        self.order.push_back(token.clone());
        self.sessions.insert(token.clone(), Arc::new(session));
        token
    }
}

struct BlockSpec {
    id: i64,
    resource_key: String,
    len: u64,
    digest: String,
    name: String,
}

impl DiskCache {
    fn lookup_aliases_batch(
        &self,
        content: &str,
        aliases: &[String],
        expected_epoch: u64,
    ) -> CacheResult<Option<HashMap<String, Resource>>> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if !state.enabled || state.limit <= METADATA_RESERVE_BYTES || state.epoch != expected_epoch {
            return Ok(None);
        }
        let mut stmt = state
            .db
            .prepare(
                "SELECT r.key,r.content_key,r.kind,r.content_type,r.total_bytes,r.validator,r.effective_locator,r.strong,r.complete,r.start_ms,r.end_ms
                 FROM resources r JOIN aliases a ON a.resource_key=r.key
                 WHERE a.key=?1 AND r.content_key=?2 AND r.complete=1",
            )
            .map_err(error)?;
        let mut map = HashMap::with_capacity(aliases.len());
        for alias in aliases {
            if map.contains_key(alias) {
                continue;
            }
            let row = stmt
                .query_row(params![alias, content], |r| {
                    Ok(Resource {
                        resource_key: r.get(0)?,
                        content_key: r.get(1)?,
                        url_key: alias.clone(),
                        kind: r.get(2)?,
                        content_type: r.get(3)?,
                        total_bytes: r.get(4)?,
                        validator: r.get(5)?,
                        effective_locator: r.get(6)?,
                        strong: r.get(7)?,
                        complete: r.get(8)?,
                        start_ms: r.get(9)?,
                        end_ms: r.get(10)?,
                        epoch: state.epoch,
                    })
                })
                .optional()
                .map_err(error)?;
            let Some(res) = row else {
                return Ok(None);
            };
            map.insert(alias.clone(), res);
        }
        Ok(Some(map))
    }

    /// Phase 1 (pure SQLite): verify every resource has contiguous block coverage
    /// `[0, total_bytes)` and pin all covering blocks in one lock acquisition.
    fn plan_complete_blocks_and_pin(
        self: &Arc<Self>,
        resources: &[&Resource],
        expected_epoch: u64,
    ) -> CacheResult<Option<(RangeLease, Vec<BlockSpec>)>> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if !state.enabled || state.limit <= METADATA_RESERVE_BYTES || state.epoch != expected_epoch {
            return Ok(None);
        }
        let mut specs = Vec::new();
        let mut seen_ids = HashSet::new();
        {
            let mut stmt = state
                .db
                .prepare(
                    "SELECT id,start,bytes,digest,name FROM blocks WHERE resource_key=?1 ORDER BY start,id",
                )
                .map_err(error)?;
            for resource in resources {
                if !resource.complete || resource.total_bytes == 0 || resource.epoch != expected_epoch {
                    return Ok(None);
                }
                let rows: Vec<(i64, u64, u64, String, String)> = stmt
                    .query_map([&resource.resource_key], |r| {
                        Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
                    })
                    .map_err(error)?
                    .collect::<Result<Vec<_>, _>>()
                    .map_err(error)?;
                let mut offset = 0u64;
                while offset < resource.total_bytes {
                    // Match `read_block`'s exact selection: start <= offset < start+bytes,
                    // highest start first, then lowest id.
                    let chosen = rows
                        .iter()
                        .filter(|(_, s, b, _, _)| {
                            *s <= offset && s.checked_add(*b).is_some_and(|e| e > offset)
                        })
                        .max_by(|a, b| a.1.cmp(&b.1).then_with(|| b.0.cmp(&a.0)));
                    let Some((id, start, len, digest, name)) = chosen else {
                        return Ok(None);
                    };
                    let Some(next) = start.checked_add(*len) else {
                        return Ok(None);
                    };
                    if next <= offset
                        || next > resource.total_bytes
                        || !name.strip_suffix(".blob").is_some_and(valid_hash)
                    {
                        return Ok(None);
                    }
                    if seen_ids.insert(*id) {
                        specs.push(BlockSpec {
                            id: *id,
                            resource_key: resource.resource_key.clone(),
                            len: *len,
                            digest: digest.clone(),
                            name: name.clone(),
                        });
                    }
                    offset = next;
                }
            }
        }
        let mut ids = Vec::with_capacity(specs.len());
        for spec in &specs {
            *state.pins.entry(spec.id).or_insert(0) += 1;
            ids.push(spec.id);
        }
        Ok(Some((
            RangeLease {
                cache: self.clone(),
                ids,
            },
            specs,
        )))
    }

    /// Phase 2 (lock-free parallel SHA-256): verify pinned blocks on up to
    /// `REOPEN_VERIFY_WORKERS` threads, short-circuiting on first mismatch or cancel.
    /// Returns `Ok(failed_resource_keys)`; corrupt blocks are marked incomplete and
    /// queued in `rejected_blocks` so dropping the caller's `RangeLease` cleans them.
    fn verify_blocks_parallel(
        self: &Arc<Self>,
        specs: &[BlockSpec],
        cancel: &AtomicBool,
    ) -> CacheResult<HashSet<String>> {
        if specs.is_empty() {
            return Ok(HashSet::new());
        }
        let next_idx = AtomicUsize::new(0);
        let failed = AtomicBool::new(false);
        let bad_blocks: Mutex<Vec<(i64, String, String)>> = Mutex::new(Vec::new());
        let workers = REOPEN_VERIFY_WORKERS.min(specs.len()).max(1);
        std::thread::scope(|scope| {
            for _ in 0..workers {
                scope.spawn(|| loop {
                    if failed.load(Ordering::Relaxed) || cancel.load(Ordering::Relaxed) {
                        break;
                    }
                    let idx = next_idx.fetch_add(1, Ordering::Relaxed);
                    let Some(spec) = specs.get(idx) else {
                        break;
                    };
                    if self
                        .verify_blob_file(&spec.name, spec.len, &spec.digest)
                        .is_err()
                    {
                        bad_blocks.lock().unwrap_or_else(|e| e.into_inner()).push((
                            spec.id,
                            spec.resource_key.clone(),
                            spec.name.clone(),
                        ));
                        failed.store(true, Ordering::Relaxed);
                        break;
                    }
                });
            }
        });
        let bad = bad_blocks.into_inner().unwrap_or_else(|e| e.into_inner());
        let mut bad_resources = HashSet::new();
        if !bad.is_empty() {
            let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
            state.last_error = Some("部分缓存校验失败，将重新读取网络".into());
            for (id, rk, name) in bad {
                state
                    .db
                    .execute("UPDATE resources SET complete=0 WHERE key=?1", [&rk])
                    .map_err(error)?;
                state.rejected_blocks.insert(id, name);
                bad_resources.insert(rk);
            }
        }
        Ok(bad_resources)
    }
}

fn complete_route(
    cache: &Arc<DiskCache>,
    content: &str,
    root: &str,
    kind: &str,
    verified_resources: &mut HashMap<String, bool>,
    verified_epoch: &mut Option<u64>,
    cancel: &AtomicBool,
) -> CacheResult<Option<CacheOnlySession>> {
    if cancel.load(Ordering::Relaxed) {
        return Ok(None);
    }
    let aliases = if kind == "range_file" {
        vec![root.to_string()]
    } else if kind == "vod_hls" {
        cache.leaf_aliases(content, root)?
    } else {
        return Ok(None);
    };
    if aliases.len() > 128 {
        return Ok(None);
    }
    let mut selected = None;
    for alias in aliases {
        if cancel.load(Ordering::Relaxed) {
            return Ok(None);
        }
        if !valid_hash(&alias) {
            continue;
        }
        let Some(resource) = cache.lookup_alias(content, alias.clone())? else {
            continue;
        };
        if !resource.complete || resource.total_bytes == 0 {
            continue;
        }
        if (kind == "range_file" && (resource.kind != "range" || !resource.strong))
            || (kind == "vod_hls"
                && (resource.kind != "manifest" || resource.total_bytes > BLOCK_BYTES as u64))
        {
            continue;
        }
        let epoch = resource.epoch;
        if *verified_epoch != Some(epoch) {
            verified_resources.clear();
            *verified_epoch = Some(epoch);
        }
        if verified_resources.get(&resource.resource_key) == Some(&false) {
            continue;
        }
        let mut resources = HashMap::new();
        resources.insert(alias.clone(), resource.clone());
        let leaf = if kind == "vod_hls" {
            // Read and verify the tiny manifest blob once; check exact single-block coverage.
            let Some(block) = cache.read_block(&resource, 0)? else {
                verified_resources.insert(resource.resource_key.clone(), false);
                continue;
            };
            if block.start != 0 || block.bytes.len() as u64 != resource.total_bytes {
                continue;
            }
            verified_resources.insert(resource.resource_key.clone(), true);
            let saved: SavedLeaf = match serde_json::from_slice(&block.bytes) {
                Ok(saved) => saved,
                Err(_) => continue,
            };
            drop(block);
            if saved.lines.len() > 16384
                || !saved
                    .lines
                    .iter()
                    .any(|line| matches!(line, SavedLine::Tag(tag) if tag == "#EXT-X-ENDLIST"))
            {
                continue;
            }
            // Phase 1a: validate syntax and collect all referenced segment/key aliases.
            let mut valid = true;
            let mut needed_segments: Vec<String> = Vec::new();
            let mut needed_keys: Vec<String> = Vec::new();
            let mut seen_aliases: HashSet<String> = HashSet::new();
            seen_aliases.insert(alias.clone());
            for line in &saved.lines {
                match line {
                    SavedLine::Tag(tag) => {
                        if safe_tag(tag).as_deref() != Some(tag.as_str()) {
                            valid = false;
                            break;
                        }
                    }
                    SavedLine::Segment(id) | SavedLine::Init(id) => {
                        if !valid_hash(id) {
                            valid = false;
                            break;
                        }
                        if seen_aliases.insert(id.clone()) {
                            needed_segments.push(id.clone());
                        }
                    }
                    SavedLine::Key { id, iv } => {
                        if !valid_hash(id) || iv.as_deref().is_some_and(|raw| !valid_aes_iv(raw)) {
                            valid = false;
                            break;
                        }
                        if seen_aliases.insert(id.clone()) {
                            needed_keys.push(id.clone());
                        }
                    }
                }
            }
            if !valid || (needed_segments.is_empty() && needed_keys.is_empty()) {
                continue;
            }
            // Phase 1b: single SQLite batch lookup — missing or incomplete segment aborts in <1ms.
            let mut all_needed = Vec::with_capacity(needed_segments.len() + needed_keys.len());
            all_needed.extend(needed_segments.iter().cloned());
            all_needed.extend(needed_keys.iter().cloned());
            let Some(mut resolved) = cache.lookup_aliases_batch(content, &all_needed, epoch)?
            else {
                continue;
            };
            for id in &needed_segments {
                let Some(seg) = resolved.remove(id) else {
                    valid = false;
                    break;
                };
                if seg.kind != "segment" || !seg.complete || seg.total_bytes == 0 || seg.epoch != epoch
                {
                    valid = false;
                    break;
                }
                resources.insert(id.clone(), seg);
            }
            if !valid {
                continue;
            }
            for id in &needed_keys {
                let Some(key_res) = resolved.remove(id) else {
                    valid = false;
                    break;
                };
                if key_res.kind != "key"
                    || !key_res.complete
                    || key_res.total_bytes == 0
                    || key_res.total_bytes > MAX_HLS_KEY_BYTES
                    || key_res.epoch != epoch
                {
                    valid = false;
                    break;
                }
                resources.insert(id.clone(), key_res);
            }
            if !valid || resources.len() < 2 {
                continue;
            }
            Some(saved)
        } else {
            None
        };

        // Phase 1c + Phase 2: deduplicate already-verified resource_keys across bindings,
        // confirm full SQLite block coverage, then parallel SHA-256 verify unverified blocks.
        let mut known_bad = false;
        let mut to_verify: Vec<&Resource> = Vec::new();
        let mut seen_rks: HashSet<&str> = HashSet::new();
        for res in resources.values() {
            if !seen_rks.insert(res.resource_key.as_str()) {
                continue;
            }
            match verified_resources.get(&res.resource_key) {
                Some(true) => continue,
                Some(false) => {
                    known_bad = true;
                    break;
                }
                None => to_verify.push(res),
            }
        }
        if known_bad {
            continue;
        }
        if !to_verify.is_empty() {
            let Some((lease, specs)) = cache.plan_complete_blocks_and_pin(&to_verify, epoch)?
            else {
                continue;
            };
            let bad_resources = cache.verify_blocks_parallel(&specs, cancel)?;
            // Drop temporary verification pins now so any rejected corrupt block is unlinked.
            drop(lease);
            if cancel.load(Ordering::Relaxed) {
                return Ok(None);
            }
            if !bad_resources.is_empty() {
                for rk in bad_resources {
                    verified_resources.insert(rk, false);
                }
                continue;
            }
            for res in &to_verify {
                verified_resources.insert(res.resource_key.clone(), true);
            }
        }
        if !cache.current_epoch(epoch) {
            continue;
        }
        if selected.is_some() {
            // Preserve the third state: Ambiguous must abort the outer selection,
            // not be discarded as Missing while another binding becomes a hit.
            return Err("缓存表示不唯一".into());
        }
        selected = Some(CacheOnlySession {
            cache: cache.clone(),
            content_key: content.to_string(),
            root_alias: alias,
            kind: kind.to_string(),
            resources,
            leaf,
            epoch,
        });
    }
    Ok(selected)
}

async fn reopen_command(
    proxy: &Arc<super::StreamProxy>,
    data_root: &Path,
    args: &Value,
) -> CacheResult<Value> {
    struct CancelOnDrop(Arc<AtomicBool>);
    impl Drop for CancelOnDrop {
        fn drop(&mut self) {
            self.0.store(true, Ordering::Relaxed);
        }
    }
    let identity: CacheIdentity =
        serde_json::from_value(args["identity"].clone()).map_err(error)?;
    let identity_key = identity.reopen_identity_key()?;
    let variant_key = args["identity"]
        .get("variant_id")
        .map(|_| key(&["playback-variant-v1", &identity.variant_id]));
    let owner = proxy.clone();
    let root = data_root.to_path_buf();
    let cancel = Arc::new(AtomicBool::new(false));
    let _cancel_guard = CancelOnDrop(cancel.clone());
    let selected = tokio::task::spawn_blocking(move || -> CacheResult<Option<CacheOnlySession>> {
        let cache = cache_for_root(&owner, &root)?;
        if !cache.enabled() {
            return Ok(None);
        }
        let bindings = cache.bindings(&identity_key, variant_key.as_deref())?;
        if bindings.len() > 128 {
            return Ok(None);
        }
        let mut seen_routes = HashSet::with_capacity(bindings.len());
        let mut verified_resources: HashMap<String, bool> = HashMap::new();
        let mut verified_epoch: Option<u64> = None;
        let mut selected: Option<CacheOnlySession> = None;
        for (content, root, kind) in bindings {
            if cancel.load(Ordering::Relaxed) {
                return Ok(None);
            }
            if !seen_routes.insert((content.clone(), root.clone(), kind.clone())) {
                continue;
            }
            if let Some(candidate) = complete_route(
                &cache,
                &content,
                &root,
                &kind,
                &mut verified_resources,
                &mut verified_epoch,
                &cancel,
            )? {
                if let Some(existing) = &selected {
                    if !same_cached_representation(existing, &candidate) {
                        return Ok(None);
                    }
                    continue;
                }
                selected = Some(candidate);
            }
        }
        Ok(selected)
    })
    .await
    .map_err(error)?;
    let Some(selected) = selected.unwrap_or(None) else {
        return Ok(json!({"cache_hit":false,"stage":"miss"}));
    };
    let port = match proxy.ensure_started().await {
        Ok(port) => port,
        Err(_) => return Ok(json!({"cache_hit":false,"stage":"miss"})),
    };
    if !selected.cache.current_epoch(selected.epoch) {
        return Ok(json!({"cache_hit":false,"stage":"miss"}));
    }
    let root = selected.root_alias.clone();
    let kind = selected.kind.clone();
    let token = proxy
        .cache_only
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .issue(selected);
    Ok(
        json!({"cache_hit":true,"stage":"cache_only","url":format!("http://127.0.0.1:{port}/b/{token}/{root}"),"kind":kind}),
    )
}

fn render_leaf(saved: &SavedLeaf, base: &str) -> Option<String> {
    let mut output = String::new();
    for line in &saved.lines {
        match line {
            SavedLine::Tag(tag) => {
                if safe_tag(tag).as_deref() != Some(tag.as_str()) {
                    return None;
                }
                output.push_str(tag);
            }
            SavedLine::Segment(id) if valid_hash(id) => output.push_str(&format!("{base}{id}")),
            SavedLine::Init(id) if valid_hash(id) => {
                output.push_str(&format!("#EXT-X-MAP:URI=\"{base}{id}\""))
            }
            SavedLine::Key { id, iv }
                if valid_hash(id) && iv.as_deref().is_none_or(valid_aes_iv) =>
            {
                output.push_str(&format!("#EXT-X-KEY:METHOD=AES-128,URI=\"{base}{id}\""));
                if let Some(iv) = iv {
                    output.push_str(&format!(",IV={iv}"));
                }
            }
            _ => return None,
        }
        output.push('\n');
    }
    Some(output)
}

// Accept only ordinary muxed one-level masters and URI strings produced by the
// existing scoped rewrite. Alternative audio/video/keys and unknown tags fail closed.
fn muxed_master_children(
    session: &CacheSession,
    text: &str,
    rewritten: &str,
    local_base: &str,
    headers: &[(String, String)],
) -> Option<HashSet<String>> {
    if !text.trim_start_matches('\u{feff}').starts_with("#EXTM3U") {
        return None;
    }
    let mut children = HashSet::new();
    let mut pending = false;
    for line in rewritten
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
    {
        if let Some(attributes) = line.strip_prefix("#EXT-X-STREAM-INF:") {
            if pending {
                return None;
            }
            // A plain muxed master has no quoted group references. Quoted CODECS
            // may contain commas; the existing rewriter already handles its URI.
            if ["AUDIO=", "VIDEO=", "SUBTITLES=", "CLOSED-CAPTIONS=", "URI="]
                .iter()
                .any(|key| attributes.contains(key))
                || attributes.contains("://")
                || attributes.len() > 2048
            {
                return None;
            }
            if !attributes.split(',').any(|field| {
                field
                    .strip_prefix("BANDWIDTH=")
                    .is_some_and(|n| n.parse::<u64>().is_ok_and(|n| n > 0))
            }) {
                return None;
            }
            pending = true;
        } else if line.starts_with('#') {
            if pending
                || !(line == "#EXTM3U"
                    || line == "#EXT-X-INDEPENDENT-SEGMENTS"
                    || line.starts_with("#EXT-X-VERSION:"))
            {
                return None;
            }
        } else {
            if !pending || children.len() >= 128 {
                return None;
            }
            let uri = local_uri(line, local_base)?;
            children.insert(DiskCache::url_key(&session.content, &uri, headers));
            pending = false;
        }
    }
    (!pending && !children.is_empty()).then_some(children)
}

const MAX_HLS_KEY_BYTES: u64 = 64;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
enum AllowedKind {
    Segment,
    Key,
}

impl AllowedKind {
    fn as_str(self) -> &'static str {
        match self {
            Self::Segment => "segment",
            Self::Key => "key",
        }
    }
}

#[derive(Clone, Debug)]
struct AllowedResource {
    kind: AllowedKind,
    start_ms: Option<u64>,
    end_ms: Option<u64>,
    locator_unique: bool,
}

#[derive(Clone)]
struct OrderedSegment {
    canonical_url: String,
    fetch_url: String,
    start_ms: Option<u64>,
    end_ms: Option<u64>,
    duration_ms: u64,
    locator_unique: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum RangeGateway {
    WebDav,
    AList,
}

#[derive(Clone)]
struct FlightMeta {
    content_type: String,
    total_len: u64,
    accept_ranges: bool,
    strong_etag: Option<String>,
}

#[derive(Clone)]
enum FlightPhase {
    Connecting,
    Streaming(FlightMeta),
    Completed(FlightMeta),
    Failed,
}

struct SpillFileGuard {
    path: PathBuf,
}

impl Drop for SpillFileGuard {
    fn drop(&mut self) {
        let path = std::mem::take(&mut self.path);
        if !path.as_os_str().is_empty() {
            offload_or_run_cleanup(move || {
                let _ = fs::remove_file(path);
            });
        }
    }
}

struct FlightState {
    phase: FlightPhase,
    chunks: Vec<Bytes>,
    spill: Option<Arc<SpillFileGuard>>,
    spilled_len: u64,
    received: u64,
    foreground_readers: usize,
    background_cancelled: bool,
}

struct SegmentFlight {
    state: Mutex<FlightState>,
    event_tx: tokio::sync::watch::Sender<u64>,
}

impl SegmentFlight {
    fn new(foreground: bool) -> Arc<Self> {
        let (event_tx, _) = tokio::sync::watch::channel(0u64);
        Arc::new(Self {
            state: Mutex::new(FlightState {
                phase: FlightPhase::Connecting,
                chunks: Vec::new(),
                spill: None,
                spilled_len: 0,
                received: 0,
                foreground_readers: usize::from(foreground),
                background_cancelled: false,
            }),
            event_tx,
        })
    }

    fn notify_all(&self) {
        self.event_tx.send_modify(|v| *v = v.wrapping_add(1));
    }

    fn has_foreground(&self) -> bool {
        self.state
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .foreground_readers
            > 0
    }

    fn is_background_cancelled(&self) -> bool {
        let st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        st.foreground_readers == 0 && st.background_cancelled
    }

    fn cancel_if_background(&self) {
        let mut st = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if st.foreground_readers == 0 {
            st.background_cancelled = true;
            drop(st);
            self.notify_all();
        }
    }
}

struct LookaheadState {
    anchor_index: Option<usize>,
    headers: Vec<(String, String)>,
    token: String,
    pumping: bool,
    repump: bool,
}

pub(super) struct CacheSession {
    pub(super) cache: Arc<DiskCache>,
    pub(super) range_gateway: Option<RangeGateway>,
    content: String,
    kind: Mutex<String>,
    root_url: String,
    reopen_binding: Option<(String, String)>,
    webdav_mkv: bool,
    startup_attempted: std::sync::atomic::AtomicBool,
    allowed: Mutex<HashMap<String, AllowedResource>>,
    ordered_segments: Mutex<Vec<OrderedSegment>>,
    permitted_ids: Mutex<HashSet<String>>,
    master_children: Mutex<HashSet<String>>,
    session_playlists: Mutex<HashMap<String, (String, std::time::Instant)>>,
    active_flights: Mutex<HashMap<String, Arc<SegmentFlight>>>,
    lookahead: Mutex<LookaheadState>,
    prefetch_slots: Arc<tokio::sync::Semaphore>,
    cancel_tx: tokio::sync::watch::Sender<bool>,
    last_activity: Mutex<std::time::Instant>,
    transfer: Mutex<(u64, Option<std::time::Instant>)>,
}
impl CacheSession {
    fn new(
        cache: Arc<DiskCache>,
        content: String,
        kind: String,
        url: String,
        range_gateway: Option<RangeGateway>,
        webdav_mkv: bool,
    ) -> Arc<Self> {
        Self::new_with_reopen_binding(cache, content, kind, url, range_gateway, webdav_mkv, None)
    }

    fn new_with_reopen_binding(
        cache: Arc<DiskCache>,
        content: String,
        kind: String,
        url: String,
        range_gateway: Option<RangeGateway>,
        webdav_mkv: bool,
        reopen_binding: Option<(String, String)>,
    ) -> Arc<Self> {
        let (cancel_tx, _) = tokio::sync::watch::channel(false);
        Arc::new(Self {
            cache,
            range_gateway,
            content,
            kind: Mutex::new(kind),
            root_url: url,
            reopen_binding,
            webdav_mkv,
            startup_attempted: std::sync::atomic::AtomicBool::new(false),
            allowed: Mutex::new(HashMap::new()),
            ordered_segments: Mutex::new(Vec::new()),
            permitted_ids: Mutex::new(HashSet::new()),
            master_children: Mutex::new(HashSet::new()),
            session_playlists: Mutex::new(HashMap::new()),
            active_flights: Mutex::new(HashMap::new()),
            lookahead: Mutex::new(LookaheadState {
                anchor_index: None,
                headers: Vec::new(),
                token: String::new(),
                pumping: false,
                repump: false,
            }),
            prefetch_slots: Arc::new(tokio::sync::Semaphore::new(HLS_PREFETCH_BOOST_CONCURRENCY)),
            cancel_tx,
            last_activity: Mutex::new(std::time::Instant::now()),
            transfer: Mutex::new((0, None)),
        })
    }

    pub(super) fn cancel_prefetch(&self) {
        let _ = self.cancel_tx.send(true);
        let flights: Vec<Arc<SegmentFlight>> = self
            .active_flights
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .values()
            .cloned()
            .collect();
        for flight in flights {
            flight.cancel_if_background();
        }
    }

    fn is_prefetch_cancelled(&self) -> bool {
        if *self.cancel_tx.borrow() {
            return true;
        }
        let elapsed = self
            .last_activity
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .elapsed();
        elapsed > HLS_PREFETCH_IDLE_STOP
    }

    fn touch_activity(&self) {
        *self.last_activity.lock().unwrap_or_else(|e| e.into_inner()) = std::time::Instant::now();
    }

    fn kind(&self) -> String {
        self.kind
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub(super) fn is_kind(&self, expected: &str) -> bool {
        self.kind
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_str()
            == expected
    }

    fn upgrade_to_vod_hls(&self) -> bool {
        let mut kind = self.kind.lock().unwrap_or_else(|e| e.into_inner());
        if kind.as_str() == "range_file" {
            *kind = "vod_hls".to_string();
            true
        } else {
            false
        }
    }

    pub(super) fn claim_webdav_startup(&self, url: &str, response: &reqwest::Response) -> bool {
        self.range_gateway == Some(RangeGateway::WebDav)
            && self.is_kind("range_file")
            && canonical_url(url) == canonical_url(&self.root_url)
            && (self.webdav_mkv || mime(response.headers()) == "video/x-matroska"
                || response.url().path().to_ascii_lowercase().ends_with(".mkv"))
            && !self.startup_attempted.swap(true, std::sync::atomic::Ordering::Relaxed)
    }
}

pub(super) fn observe_transfer(
    body: super::Body,
    session: Option<Arc<CacheSession>>,
    url: &str,
    status: super::StatusCode,
) -> super::Body {
    let Some(session) = session.filter(|s| s.range_gateway == Some(RangeGateway::WebDav)
        && s.is_kind("range_file") && canonical_url(url) == canonical_url(&s.root_url)
        && matches!(status, super::StatusCode::OK | super::StatusCode::PARTIAL_CONTENT)) else {
        return body;
    };
    // Count only successful body chunks consumed by the local media response.
    // This also covers responses that cannot be admitted to the disk cache.
    super::Body::from_stream(TransferStream { body: Box::pin(body.into_data_stream()), session })
}

struct TransferStream {
    body: std::pin::Pin<Box<axum::body::BodyDataStream>>,
    session: Arc<CacheSession>,
}
impl futures_core::Stream for TransferStream {
    type Item = Result<Bytes, axum::Error>;
    fn poll_next(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>)
        -> std::task::Poll<Option<Self::Item>> {
        let chunk = self.body.as_mut().poll_next(cx);
        if let std::task::Poll::Ready(Some(Ok(bytes))) = &chunk {
            if !bytes.is_empty() {
                let mut progress = self.session.transfer.lock().unwrap_or_else(|e| e.into_inner());
                progress.0 = progress.0.saturating_add(bytes.len() as u64);
                progress.1 = Some(std::time::Instant::now());
            }
        }
        chunk
    }
}

fn transfer_progress(proxy: &Arc<super::StreamProxy>, args: &Value) -> Value {
    let unavailable = json!({"available":false});
    let Some(handle) = args.get("handle").and_then(Value::as_str).filter(|s| s.len() <= 256) else {
        return unavailable;
    };
    let prefix = format!("http://127.0.0.1:{}/s/", proxy.port());
    let Some(token) = handle.strip_prefix(&prefix).and_then(|s| s.strip_suffix('/'))
        .filter(|s| !s.is_empty() && s.bytes().all(|c| c.is_ascii_hexdigit())) else {
        return unavailable;
    };
    let table = proxy.table.lock().unwrap_or_else(|e| e.into_inner());
    let Some(entry) = table.get(token) else { return unavailable };
    let Some(session) = session(proxy, &entry.hdr_token)
        .filter(|s| s.range_gateway == Some(RangeGateway::WebDav) && s.is_kind("range_file")) else {
        return unavailable;
    };
    let progress = session.transfer.lock().unwrap_or_else(|e| e.into_inner());
    json!({"available":true,"handle":handle,"bytes":progress.0,
        "idle_ms":progress.1.map(|at| at.elapsed().as_millis().min(u64::MAX as u128) as u64)})
}

fn release_session(proxy: &Arc<super::StreamProxy>, args: &Value) -> Value {
    let Some(handle) = args.get("handle").and_then(Value::as_str).filter(|s| s.len() <= 256) else {
        return json!({"released":false});
    };
    let prefix = format!("http://127.0.0.1:{}/s/", proxy.port());
    let Some(token) = handle
        .strip_prefix(&prefix)
        .and_then(|s| s.strip_suffix('/'))
        .filter(|s| !s.is_empty() && s.bytes().all(|c| c.is_ascii_hexdigit()))
    else {
        return json!({"released":false});
    };
    let hdr_token = proxy
        .table
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(token)
        .map(|entry| entry.hdr_token.clone());
    let Some(hdr_token) = hdr_token else {
        return json!({"released":false});
    };
    let Some(session) = session(proxy, &hdr_token) else {
        return json!({"released":false});
    };
    session.cancel_prefetch();
    json!({"released":true})
}

fn cache_for_root(proxy: &Arc<super::StreamProxy>, root: &Path) -> CacheResult<Arc<DiskCache>> {
    let mut cached = proxy
        .playback_cache
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    if let Some((registered, cache)) = cached.as_ref() {
        if registered != root {
            return Err("播放缓存数据目录不一致".into());
        }
        return Ok(cache.clone());
    }
    let cache = DiskCache::open(root)?;
    *cached = Some((root.to_path_buf(), cache.clone()));
    Ok(cache)
}

pub(super) fn session(proxy: &Arc<super::StreamProxy>, token: &str) -> Option<Arc<CacheSession>> {
    proxy
        .hdr_table
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(token)
        .and_then(|entry| entry.playback_cache.clone())
}

fn boolean(args: &Value, key: &str) -> CacheResult<bool> {
    args.get(key)
        .and_then(Value::as_bool)
        .ok_or_else(|| "播放缓存参数格式不正确".into())
}
fn text(args: &Value, key: &str) -> CacheResult<String> {
    args.get(key)
        .and_then(Value::as_str)
        .filter(|value| {
            !value.is_empty() && value.len() <= 65536 && !value.chars().any(char::is_control)
        })
        .map(str::to_string)
        .ok_or_else(|| "播放缓存参数格式不正确".into())
}
fn bypass(url: &str, reason: &str) -> Value {
    json!({"url":url,"cache_enabled":false,"stage":"bypassed","reason":reason})
}

fn validate_args(action: &str, args: &Value) -> CacheResult<()> {
    let object = args.as_object().ok_or("播放缓存参数格式不正确")?;
    let allowed: &[&str] = match action {
        "configure" => &["enabled", "limit_bytes"],
        "stats" => &[],
        "progress" | "release" => &["handle"],
        "reopen" => &["identity"],
        "clear" => &["content_key"],
        "register" => &[
            "identity",
            "url",
            "headers",
            "kind",
            "is_live",
            "drm",
            "title",
            "episode_title",
            "stream_origin",
        ],
        _ => return Err("未知播放缓存操作".into()),
    };
    if object.keys().any(|name| !allowed.contains(&name.as_str())) {
        return Err("播放缓存参数格式不正确".into());
    }
    if action == "configure" {
        if args.get("enabled").is_some() {
            boolean(args, "enabled")?;
        }
        if let Some(value) = args.get("limit_bytes") {
            let limit = value.as_u64().ok_or("播放缓存上限格式不正确")?;
            if limit > MAX_LIMIT_BYTES || (limit != 0 && limit <= METADATA_RESERVE_BYTES) {
                return Err("视频播放缓存上限超出支持范围".into());
            }
        }
    }
    if action == "clear" {
        if let Some(value) = args.get("content_key") {
            if !value.as_str().is_some_and(valid_hash) {
                return Err("缓存项目身份无效".into());
            }
        }
    }
    if action == "register" {
        if let Some(value) = args.get("stream_origin") {
            if !value.as_str().is_some_and(|raw| crate::model::StreamOrigin::from_wire(raw).is_some()) {
                return Err("播放缓存来源标记格式不正确".into());
            }
        }
    }
    if action == "reopen" {
        let identity = args
            .get("identity")
            .and_then(Value::as_object)
            .ok_or("缺少视频缓存内容身份")?;
        if identity.keys().any(|key| {
            ![
                "source_id",
                "content_id",
                "episode_id",
                "line_id",
                "variant_id",
            ]
            .contains(&key.as_str())
        }) {
            return Err("视频缓存内容身份无效".into());
        }
        let identity: CacheIdentity =
            serde_json::from_value(Value::Object(identity.clone())).map_err(error)?;
        identity.content_key()?;
    }
    if action == "register" {
        for name in ["title", "episode_title"] {
            if let Some(value) = args.get(name) {
                if !value.as_str().is_some_and(|text| text.len() <= 4096) {
                    return Err("播放缓存标题格式不正确".into());
                }
            }
        }
    }
    Ok(())
}

pub(super) async fn command(
    proxy: &Arc<super::StreamProxy>,
    data_root: &Path,
    registry: &crate::registry::Registry,
    action: &str,
    args: Value,
) -> CacheResult<Value> {
    validate_args(action, &args)?;
    if action == "progress" {
        return Ok(transfer_progress(proxy, &args));
    }
    if action == "release" {
        return Ok(release_session(proxy, &args));
    }
    if action == "reopen" {
        return reopen_command(proxy, data_root, &args).await;
    }
    if action == "register" {
        let original_url = text(&args, "url")?;
        let live = boolean(&args, "is_live")?;
        let drm = boolean(&args, "drm")?;
        let kind = text(&args, "kind")?;
        if live || drm || !matches!(kind.as_str(), "vod_hls" | "range_file") {
            return Ok(bypass(&original_url, "该媒体类型不使用持久播放缓存"));
        }
        let mut identity: CacheIdentity = serde_json::from_value(
            args.get("identity")
                .cloned()
                .ok_or("缺少视频缓存内容身份")?,
        )
        .map_err(|_| "缺少视频缓存内容身份".to_string())?;
        identity.content_key()?;
        let range_gateway = if kind == "range_file" {
            let media = crate::model::MediaId::new(&identity.source_id, &identity.content_id);
            match registry.route(&media).and_then(|provider| provider.playback_csp_class(&media)) {
                Some(crate::csp::webdav::WebDAV::CLASS) => Some(RangeGateway::WebDav),
                Some(crate::csp::a_list::AList::CLASS) => Some(RangeGateway::AList),
                _ => None,
            }
        } else {
            None
        };
        let webdav_mkv = range_gateway == Some(RangeGateway::WebDav)
            && urlencoding::decode(&identity.episode_id)
                .is_ok_and(|episode| episode.to_ascii_lowercase().ends_with(".mkv"));
        let mut headers = Vec::new();
        if let Some(value) = args.get("headers") {
            let object = value.as_object().ok_or("播放缓存请求头格式不正确")?;
            for (k, v) in object {
                let value = v.as_str().ok_or("播放缓存请求头格式不正确")?;
                reqwest::header::HeaderName::from_bytes(k.as_bytes())
                    .map_err(|_| "播放缓存请求头格式不正确")?;
                reqwest::header::HeaderValue::from_str(value)
                    .map_err(|_| "播放缓存请求头格式不正确")?;
                headers.push((k.clone(), value.to_string()));
            }
        }
        let requested_origin = args
            .get("stream_origin")
            .and_then(Value::as_str)
            .and_then(crate::model::StreamOrigin::from_wire)
            .unwrap_or(crate::model::StreamOrigin::Source);
        let fallback_provider = (!identity.source_id.trim().is_empty())
            .then(|| identity.source_id.trim().to_string());
        let (url, headers, policy, stream_origin, stream_provider) = if proxy.owns_url(&original_url) {
            let parsed = reqwest::Url::parse(&original_url).map_err(error)?;
            let token = parsed
                .path()
                .strip_prefix("/s/")
                .and_then(|rest| rest.split('/').next())
                .unwrap_or("");
            let entry = proxy
                .table
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .get(token)
                .cloned();
            let Some(entry) = entry else {
                return Ok(bypass(&original_url, "当前媒体代理地址不可重新登记"));
            };
            let origin = if entry.stream_origin != crate::model::StreamOrigin::Source {
                entry.stream_origin
            } else {
                requested_origin
            };
            (
                entry.url,
                entry.headers,
                entry.hls_query_policy,
                origin,
                entry.provider.or(fallback_provider),
            )
        } else {
            (original_url.clone(), headers, None, requested_origin, fallback_provider)
        };
        let parsed = match reqwest::Url::parse(&url) {
            Ok(url) => url,
            Err(_) => return Ok(bypass(&original_url, "当前媒体地址不支持持久播放缓存")),
        };
        if !matches!(parsed.scheme(), "http" | "https")
            || !parsed.username().is_empty()
            || parsed.password().is_some()
        {
            return Ok(bypass(&original_url, "当前媒体地址不支持持久播放缓存"));
        }
        let reopen_identity = identity.reopen_identity_key()?;
        let reopen_variant = key(&["playback-variant-v1", &identity.variant_id]);
        let session_reopen_binding = Some((reopen_identity.clone(), reopen_variant.clone()));
        let binding_url = url.clone();
        let binding_headers = headers.clone();
        let binding_kind = kind.clone();
        identity.variant_id = key(&[
            &identity.variant_id,
            policy
                .as_ref()
                .map(|policy| policy.origin_key())
                .unwrap_or("unscoped"),
        ]);
        let owner = proxy.clone();
        let root = data_root.to_path_buf();
        let title = args
            .get("title")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        let episode = args
            .get("episode_title")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        let prepared = tokio::task::spawn_blocking(move || {
            let cache = cache_for_root(&owner, &root)?;
            if !cache.enabled() {
                return Ok(None);
            }
            let content = cache.register_content(&identity, &title, &episode)?;
            let root_key = DiskCache::url_key(&content, &binding_url, &binding_headers);
            cache.bind_reopen(
                &reopen_identity,
                &reopen_variant,
                &content,
                &root_key,
                &binding_kind,
            )?;
            Ok::<_, String>(Some((cache, content)))
        })
        .await
        .map_err(error)?;
        let (cache, content) = match prepared {
            Ok(Some(prepared)) => prepared,
            Ok(None) => return Ok(bypass(&original_url, "持久播放缓存已关闭")),
            Err(_) => return Ok(bypass(&original_url, "持久播放缓存暂不可用，继续网络播放")),
        };
        if policy
            .as_ref()
            .is_some_and(|policy| !policy.allows_str(&url))
        {
            return Ok(bypass(&original_url, "媒体地址不在原播放策略范围"));
        }
        if proxy
            .scoped_forward_client_for(
                super::ForwardKind::Media,
                stream_provider.as_deref(),
                policy.as_ref(),
            )
            .is_err()
        {
            return Ok(bypass(&original_url, "原媒体连接策略不可用"));
        }
        let port = match proxy.ensure_started().await {
            Ok(port) => port,
            Err(_) => return Ok(bypass(&original_url, "播放缓存代理暂不可用")),
        };
        let local = proxy.register_at_for_provider(
            &url,
            headers,
            port,
            policy,
            stream_origin,
            stream_provider.as_deref(),
        );
        let token = local.trim_end_matches('/').rsplit('/').next().unwrap_or("");
        let header_token = proxy
            .table
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(token)
            .map(|entry| entry.hdr_token.clone())
            .ok_or("播放缓存登记已失效")?;
        let mut table = proxy.hdr_table.lock().unwrap_or_else(|e| e.into_inner());
        let entry = table.get_mut(&header_token).ok_or("播放缓存登记已失效")?;
        entry.playback_cache = Some(CacheSession::new_with_reopen_binding(
            cache,
            content,
            kind,
            url,
            range_gateway,
            webdav_mkv,
            session_reopen_binding,
        ));
        let mut result = json!({"url":local,"cache_enabled":true,"stage":"registered","cache_hit":false});
        if range_gateway == Some(RangeGateway::WebDav) {
            result["network_timeout_seconds"] = json!(super::WEBDAV_NETWORK_TIMEOUT_SECONDS);
            result["progress_handle"] = json!(local);
        }
        return Ok(result);
    }
    if !matches!(action, "configure" | "stats" | "clear") {
        return Err("未知播放缓存操作".into());
    }
    let owner = proxy.clone();
    let root = data_root.to_path_buf();
    let action = action.to_string();
    tokio::task::spawn_blocking(move || {
        let cache = cache_for_root(&owner, &root)?;
        match action.as_str() {
            "stats" => cache.snapshot(),
            "clear" => {
                let content = args
                    .get("content_key")
                    .map(|value| value.as_str().ok_or("缓存项目身份无效"))
                    .transpose()?;
                cache.clear(content)
            }
            "configure" => {
                let previous = cache.snapshot()?;
                let enabled = if args.get("enabled").is_some() {
                    boolean(&args, "enabled")?
                } else {
                    previous["enabled"].as_bool().unwrap_or(false)
                };
                let limit = if let Some(value) = args.get("limit_bytes") {
                    value.as_u64().ok_or("播放缓存上限格式不正确")?
                } else {
                    previous["limit_bytes"]
                        .as_u64()
                        .unwrap_or(DEFAULT_LIMIT_BYTES)
                };
                cache.configure(enabled, limit)
            }
            _ => unreachable!(),
        }
    })
    .await
    .map_err(error)?
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
struct SavedLeaf {
    /// Static HLS tags and opaque resource hashes only. No source URLs or headers.
    lines: Vec<SavedLine>,
}
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
enum SavedLine {
    Tag(String),
    Segment(String),
    Init(String),
    Key {
        id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        iv: Option<String>,
    },
}

fn valid_aes_iv(value: &str) -> bool {
    let Some(hex) = value.strip_prefix("0x").or_else(|| value.strip_prefix("0X")) else {
        return false;
    };
    hex.len() == 32 && hex.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Parse an `#EXT-X-KEY:` attribute list into key-value pairs.
/// Rejects malformed quotes, empty names, duplicate keys, or trailing garbage.
fn parse_hls_attributes(input: &str) -> Option<Vec<(String, String, bool)>> {
    let bytes = input.as_bytes();
    let mut index = 0usize;
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    while index < bytes.len() {
        while index < bytes.len() && bytes[index].is_ascii_whitespace() {
            index += 1;
        }
        let name_start = index;
        while index < bytes.len() && bytes[index] != b'=' {
            if bytes[index] == b',' || bytes[index].is_ascii_control() {
                return None;
            }
            index += 1;
        }
        if index >= bytes.len() || index == name_start {
            return None;
        }
        let name = input[name_start..index].trim();
        if name.is_empty()
            || !name
                .bytes()
                .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'-')
            || !seen.insert(name.to_string())
        {
            return None;
        }
        index += 1; // skip '='
        if index >= bytes.len() {
            return None;
        }
        let (value, quoted) = if bytes[index] == b'"' {
            index += 1;
            let val_start = index;
            while index < bytes.len() && bytes[index] != b'"' {
                if bytes[index].is_ascii_control() {
                    return None;
                }
                index += 1;
            }
            if index >= bytes.len() {
                return None;
            }
            let val = &input[val_start..index];
            index += 1; // skip closing '"'
            (val.to_string(), true)
        } else {
            let val_start = index;
            while index < bytes.len() && bytes[index] != b',' {
                if bytes[index] == b'"' || bytes[index].is_ascii_control() {
                    return None;
                }
                index += 1;
            }
            let val = input[val_start..index].trim();
            if val.is_empty() {
                return None;
            }
            (val.to_string(), false)
        };
        out.push((name.to_string(), value, quoted));
        while index < bytes.len() && bytes[index].is_ascii_whitespace() {
            index += 1;
        }
        if index < bytes.len() {
            if bytes[index] != b',' {
                return None;
            }
            index += 1;
            if index == bytes.len() {
                return None;
            }
        }
    }
    (!out.is_empty()).then_some(out)
}

enum ParsedExtXKey {
    None,
    Aes128 { raw_uri: String, iv: Option<String> },
}

/// Classify an `#EXT-X-KEY:` line. Only `METHOD=NONE` and standard
/// `METHOD=AES-128` (with omitted or `identity` `KEYFORMAT`) are cacheable.
/// Commercial DRM (`SAMPLE-AES`, `SAMPLE-AES-CTR`, custom `KEYFORMAT`,
/// unknown attributes, or invalid `IV`) fail closed.
fn parse_ext_x_key(line: &str) -> Option<ParsedExtXKey> {
    let attrs_raw = line.strip_prefix("#EXT-X-KEY:")?;
    let attrs = parse_hls_attributes(attrs_raw)?;
    let mut method: Option<String> = None;
    let mut uri: Option<String> = None;
    let mut iv: Option<String> = None;
    let mut keyformat: Option<String> = None;
    for (name, value, quoted) in attrs {
        match name.as_str() {
            "METHOD" if !quoted => method = Some(value),
            "URI" if quoted && !value.is_empty() => uri = Some(value),
            "IV" if !quoted => {
                if !valid_aes_iv(&value) {
                    return None;
                }
                iv = Some(value);
            }
            "KEYFORMAT" if quoted => keyformat = Some(value),
            "KEYFORMATVERSIONS" if quoted && !value.is_empty() => {
                // Allowed only alongside identity keyformat; checked below.
                if !value
                    .split('/')
                    .all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()))
                {
                    return None;
                }
            }
            _ => return None,
        }
    }
    match method.as_deref()? {
        "NONE" => {
            if uri.is_some() || iv.is_some() || keyformat.is_some() {
                return None;
            }
            Some(ParsedExtXKey::None)
        }
        "AES-128" => {
            if let Some(format) = keyformat.as_deref() {
                if !format.eq_ignore_ascii_case("identity") {
                    return None;
                }
            }
            let raw_uri = uri?;
            Some(ParsedExtXKey::Aes128 { raw_uri, iv })
        }
        _ => None,
    }
}

fn locator(url: &str) -> Option<String> {
    let url = reqwest::Url::parse(url).ok()?;
    if !matches!(url.scheme(), "http" | "https")
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    Some(key(&[&url.origin().ascii_serialization(), url.path()]))
}
fn mime(headers: &reqwest::header::HeaderMap) -> String {
    headers
        .get(reqwest::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase()
}
fn cacheable_headers(headers: &reqwest::header::HeaderMap) -> bool {
    let encoding = headers
        .get(reqwest::header::CONTENT_ENCODING)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("identity");
    let control = headers
        .get(reqwest::header::CACHE_CONTROL)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_ascii_lowercase();
    let vary = headers
        .get(reqwest::header::VARY)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    (encoding.is_empty() || encoding.eq_ignore_ascii_case("identity"))
        && vary.trim() != "*"
        && !control.split(',').any(|part| {
            matches!(
                part.trim(),
                "no-store" | "no-cache" | "must-revalidate" | "max-age=0"
            )
        })
}
pub(super) fn strong_etag(headers: &reqwest::header::HeaderMap) -> Option<String> {
    let value = headers.get(reqwest::header::ETAG)?.to_str().ok()?;
    (value.starts_with('"') && value.ends_with('"') && value.len() <= 512)
        .then(|| value.to_string())
}
pub(super) fn cacheable_request(headers: &super::HeaderMap) -> bool {
    ![
        super::header::IF_RANGE,
        super::header::IF_MATCH,
        super::header::IF_NONE_MATCH,
        super::header::IF_MODIFIED_SINCE,
        super::header::IF_UNMODIFIED_SINCE,
    ]
    .iter()
    .any(|header| headers.contains_key(header))
}
/// Cache assembly needs an actual representation length, never the forwarding
/// parser's end+1 fallback for an unknown total.
pub(super) fn strict_content_range(value: &str) -> Option<(u64, u64, u64)> {
    let value = value.trim().strip_prefix("bytes ")?;
    let (span, total) = value.split_once('/')?;
    let (start, end) = span.split_once('-')?;
    let decimal = |part: &str| {
        if part.is_empty() || !part.bytes().all(|byte| byte.is_ascii_digit()) {
            return None;
        }
        part.parse::<u64>().ok()
    };
    let (start, end, total) = (decimal(start)?, decimal(end)?, decimal(total)?);
    (total > 0 && start <= end && end < total).then_some((start, end, total))
}

enum WantedRange {
    Valid {
        start: u64,
        end: u64,
        partial: bool,
        open_ended: bool,
    },
    Unsatisfiable,
    Unsupported,
}

fn wanted_range(headers: &super::HeaderMap, total: u64) -> WantedRange {
    let Some(value) = headers.get(super::header::RANGE) else {
        if total == 0 {
            return WantedRange::Unsupported;
        }
        return WantedRange::Valid {
            start: 0,
            end: total - 1,
            partial: false,
            open_ended: false,
        };
    };
    if total == 0 {
        return WantedRange::Unsatisfiable;
    }
    let Some(value) = value.to_str().ok().and_then(|v| v.strip_prefix("bytes=")) else {
        return WantedRange::Unsupported;
    };
    if value.contains(',') {
        return WantedRange::Unsupported;
    }
    let Some((a, b)) = value.split_once('-') else {
        return WantedRange::Unsupported;
    };
    if a.is_empty() {
        let Ok(count) = b.parse::<u64>() else {
            return WantedRange::Unsupported;
        };
        if count == 0 {
            return WantedRange::Unsatisfiable;
        }
        return WantedRange::Valid {
            start: total.saturating_sub(count),
            end: total - 1,
            partial: true,
            open_ended: false,
        };
    }
    let Ok(start) = a.parse::<u64>() else {
        return WantedRange::Unsupported;
    };
    if start >= total {
        return WantedRange::Unsatisfiable;
    }
    let end = if b.is_empty() {
        total - 1
    } else {
        let Ok(req_end) = b.parse::<u64>() else {
            return WantedRange::Unsupported;
        };
        if req_end < start {
            return WantedRange::Unsatisfiable;
        }
        req_end.min(total - 1)
    };
    WantedRange::Valid {
        start,
        end,
        partial: true,
        open_ended: b.is_empty(),
    }
}
fn canonical_url(url: &str) -> String {
    reqwest::Url::parse(url)
        .map(|v| v.to_string())
        .unwrap_or_else(|_| url.to_string())
}
fn local_uri(line: &str, local_base: &str) -> Option<String> {
    let raw = if line.starts_with('#') {
        line.split_once("URI=\"")?.1.split('"').next()?
    } else {
        line
    };
    let rest = raw.strip_prefix(local_base)?;
    let (path, query) = rest
        .split_once('?')
        .map_or((rest, None), |(path, query)| (path, Some(query)));
    // Match the one Path decoding step in the actual /p handler. Query bytes stay exact.
    let path = urlencoding::decode(path).ok()?;
    let (scheme, rest) = path.split_once('/')?;
    let (host, tail) = rest.split_once('/').unwrap_or((rest, ""));
    if !matches!(scheme, "http" | "https") {
        return None;
    }
    Some(match query {
        Some(query) => format!("{scheme}://{host}/{tail}?{query}"),
        None => format!("{scheme}://{host}/{tail}"),
    })
}
fn safe_tag(line: &str) -> Option<String> {
    if let Some(value) = line.strip_prefix("#EXTINF:") {
        let duration = value.split(',').next()?;
        duration
            .parse::<f64>()
            .ok()
            .filter(|v| v.is_finite() && *v >= 0.0)?;
        return Some(format!("#EXTINF:{duration},"));
    }
    if let Some(value) = line.strip_prefix("#EXT-X-BITRATE:") {
        if !(1..=20).contains(&value.len()) || !value.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        value.parse::<u64>().ok()?;
        return Some(line.to_string());
    }
    if line == "#EXT-X-KEY:METHOD=NONE" {
        return Some(line.to_string());
    }
    if line.contains("URI=") || line.contains("://") || line.len() > 512 {
        return None;
    }
    let allowed = [
        "#EXTM3U",
        "#EXT-X-VERSION:",
        "#EXT-X-TARGETDURATION:",
        "#EXT-X-MEDIA-SEQUENCE:",
        "#EXT-X-DISCONTINUITY-SEQUENCE:",
        "#EXT-X-PLAYLIST-TYPE:VOD",
        "#EXT-X-INDEPENDENT-SEGMENTS",
        "#EXT-X-ENDLIST",
        "#EXT-X-DISCONTINUITY",
        "#EXT-X-GAP",
        "#EXT-X-ALLOW-CACHE:",
    ];
    allowed
        .iter()
        .any(|tag| {
            if tag.ends_with(':') {
                line.starts_with(*tag)
            } else {
                line == *tag
            }
        })
        .then(|| line.to_string())
}
struct ParsedLeaf {
    saved: SavedLeaf,
    resources: HashMap<String, AllowedResource>,
    ordered_segments: Vec<OrderedSegment>,
    permitted_ids: HashSet<String>,
}

fn parse_leaf_template(
    content: &str,
    text: &str,
    rewritten: &str,
    local_base: &str,
    headers: &[(String, String)],
) -> Option<ParsedLeaf> {
    if !text.trim_start_matches('\u{feff}').starts_with("#EXTM3U")
        || !text.lines().any(|l| l.trim() == "#EXT-X-ENDLIST")
        || text.lines().any(|l| {
            let trimmed = l.trim();
            trimmed.contains("BYTERANGE")
                || trimmed.starts_with("#EXT-X-SESSION-KEY:")
                || (trimmed.starts_with("#EXT-X-KEY:") && parse_ext_x_key(trimmed).is_none())
        })
    {
        return None;
    }
    let mut lines = Vec::new();
    let mut resources = HashMap::new();
    let mut ordered_segments = Vec::new();
    let mut permitted_ids = HashSet::new();
    let (mut elapsed, mut duration) = (0u64, 0u64);
    let mut has_media = false;
    for line in rewritten
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
    {
        if line.starts_with("#EXT-X-KEY:") {
            match parse_ext_x_key(line)? {
                ParsedExtXKey::None => {
                    lines.push(SavedLine::Tag("#EXT-X-KEY:METHOD=NONE".to_string()));
                }
                ParsedExtXKey::Aes128 { raw_uri, iv } => {
                    let uri = local_uri(&raw_uri, local_base)?;
                    let id = DiskCache::url_key(content, &uri, headers);
                    permitted_ids.insert(id.clone());
                    lines.push(SavedLine::Key { id, iv });
                    resources.insert(
                        canonical_url(&uri),
                        AllowedResource {
                            kind: AllowedKind::Key,
                            start_ms: None,
                            end_ms: None,
                            locator_unique: false,
                        },
                    );
                }
            }
        } else if let Some(uri) = local_uri(line, local_base) {
            let id = DiskCache::url_key(content, &uri, headers);
            permitted_ids.insert(id.clone());
            if line.starts_with("#EXT-X-MAP:") {
                lines.push(SavedLine::Init(id));
                has_media = true;
                resources.insert(
                    canonical_url(&uri),
                    AllowedResource {
                        kind: AllowedKind::Segment,
                        start_ms: None,
                        end_ms: None,
                        locator_unique: false,
                    },
                );
            } else if !line.starts_with('#') {
                lines.push(SavedLine::Segment(id));
                has_media = true;
                let end = elapsed.checked_add(duration)?;
                let canon = canonical_url(&uri);
                ordered_segments.push(OrderedSegment {
                    canonical_url: canon.clone(),
                    fetch_url: uri.clone(),
                    start_ms: Some(elapsed),
                    end_ms: Some(end),
                    duration_ms: duration,
                    locator_unique: false,
                });
                resources.insert(
                    canon,
                    AllowedResource {
                        kind: AllowedKind::Segment,
                        start_ms: Some(elapsed),
                        end_ms: Some(end),
                        locator_unique: false,
                    },
                );
                elapsed = end;
                duration = 0;
            } else {
                return None;
            }
        } else if line.starts_with('#') {
            let tag = safe_tag(line)?;
            if let Some(raw) = line
                .strip_prefix("#EXTINF:")
                .and_then(|v| v.split(',').next())
            {
                duration = (raw.parse::<f64>().ok()? * 1000.0).round() as u64;
            }
            lines.push(SavedLine::Tag(tag));
        } else {
            return None;
        }
    }
    if !has_media || resources.is_empty() {
        return None;
    }
    let mut locator_counts: HashMap<(AllowedKind, String), usize> = HashMap::new();
    for (url, entry) in &resources {
        if let Some(loc) = locator(url) {
            *locator_counts.entry((entry.kind, loc)).or_insert(0) += 1;
        }
    }
    for (url, entry) in &mut resources {
        entry.locator_unique = locator(url)
            .and_then(|loc| locator_counts.get(&(entry.kind, loc)).copied())
            == Some(1);
    }
    for seg in &mut ordered_segments {
        seg.locator_unique = resources
            .get(&seg.canonical_url)
            .is_some_and(|entry| entry.locator_unique);
    }
    Some(ParsedLeaf {
        saved: SavedLeaf { lines },
        resources,
        ordered_segments,
        permitted_ids,
    })
}

fn apply_parsed_leaf_to_session(session: &CacheSession, parsed: ParsedLeaf, clear_master_children: bool) -> SavedLeaf {
    *session.allowed.lock().unwrap_or_else(|e| e.into_inner()) = parsed.resources;
    *session
        .ordered_segments
        .lock()
        .unwrap_or_else(|e| e.into_inner()) = parsed.ordered_segments;
    {
        let mut lookahead = session
            .lookahead
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        lookahead.anchor_index = None;
    }
    *session
        .permitted_ids
        .lock()
        .unwrap_or_else(|e| e.into_inner()) = parsed.permitted_ids;
    if clear_master_children {
        session
            .master_children
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
    }
    parsed.saved
}

pub(super) async fn observe_playlist(
    session: Arc<CacheSession>,
    url: &str,
    text: &str,
    rewritten: &str,
    local_base: &str,
    headers: &[(String, String)],
    response: &reqwest::header::HeaderMap,
) {
    let is_root = canonical_url(url) == canonical_url(&session.root_url);
    let current_kind = session.kind();
    let upgrading_from_range = current_kind == "range_file" && is_root;
    if current_kind != "vod_hls" && !upgrading_from_range {
        return;
    }
    let root_key = DiskCache::url_key(&session.content, &session.root_url, headers);
    let leaf_key = DiskCache::url_key(&session.content, url, headers);
    let content_type = mime(response);
    let manifest_mime_ok = content_type.contains("mpegurl")
        || content_type.contains("m3u")
        || matches!(
            content_type.as_str(),
            "" | "text/plain" | "application/octet-stream" | "binary/octet-stream" | "application/binary"
        );
    // Parse purely BEFORE touching session tables or awaiting SQLite so concurrent
    // segment requests never observe an empty whitelist window during playlist refreshes.
    let Some(parsed) = parse_leaf_template(&session.content, text, rewritten, local_base, headers)
    else {
        let master_children = if is_root && cacheable_headers(response) && manifest_mime_ok {
            muxed_master_children(&session, text, rewritten, local_base, headers)
        } else {
            None
        };
        if !upgrading_from_range {
            if is_root {
                let cache = session.cache.clone();
                let content = session.content.clone();
                let root = root_key.clone();
                let _ = tokio::task::spawn_blocking(move || {
                    let state = cache.state.lock().unwrap_or_else(|e| e.into_inner());
                    state.db.execute(
                        "DELETE FROM reopen_leaves WHERE content_key=?1 AND root_key=?2",
                        params![content, root],
                    )
                })
                .await;
            }
            session
                .allowed
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clear();
            session
                .ordered_segments
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clear();
            {
                let mut lookahead = session
                    .lookahead
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                lookahead.anchor_index = None;
            }
            session
                .permitted_ids
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .clear();
            if is_root {
                *session
                    .master_children
                    .lock()
                    .unwrap_or_else(|e| e.into_inner()) = master_children.unwrap_or_default();
            }
        } else if let Some(children) = master_children {
            session.upgrade_to_vod_hls();
            if let Some((reopen_identity, reopen_variant)) = session.reopen_binding.clone() {
                let cache = session.cache.clone();
                let content = session.content.clone();
                let root = root_key.clone();
                let _ = tokio::task::spawn_blocking(move || {
                    let _ = cache.bind_reopen(
                        &reopen_identity,
                        &reopen_variant,
                        &content,
                        &root,
                        "vod_hls",
                    );
                })
                .await;
            }
            *session
                .master_children
                .lock()
                .unwrap_or_else(|e| e.into_inner()) = children;
        }
        return;
    };
    if upgrading_from_range {
        // 仅当首次根请求返回满足点播白名单（#EXTM3U + #EXT-X-ENDLIST、无商业 DRM/BYTERANGE）
        // 且响应头可缓存的清单时，才将 range_file 会话升级为 vod_hls。
        if !cacheable_headers(response) || !manifest_mime_ok {
            return;
        }
        session.upgrade_to_vod_hls();
    }
    let linked_to_root = is_root
        || session
            .master_children
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains(&leaf_key);
    let saved = apply_parsed_leaf_to_session(&session, parsed, is_root || upgrading_from_range);
    let can_persist = cacheable_headers(response) && manifest_mime_ok;
    if can_persist && !rewritten.is_empty() && rewritten.len() <= BLOCK_BYTES {
        session
            .session_playlists
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(canonical_url(url), (rewritten.to_string(), std::time::Instant::now()));
    }
    let manifest_bytes = if can_persist {
        serde_json::to_vec(&saved)
            .ok()
            .filter(|b| !b.is_empty() && b.len() <= BLOCK_BYTES)
    } else {
        None
    };
    if !is_root && !upgrading_from_range && manifest_bytes.is_none() {
        return;
    }
    let url = url.to_string();
    let headers = headers.to_vec();
    let binding = upgrading_from_range
        .then(|| session.reopen_binding.clone())
        .flatten();
    let _ = tokio::task::spawn_blocking(move || -> CacheResult<()> {
        if is_root || upgrading_from_range {
            let state = session.cache.state.lock().unwrap_or_else(|e| e.into_inner());
            let _ = state.db.execute(
                "DELETE FROM reopen_leaves WHERE content_key=?1 AND root_key=?2",
                params![&session.content, &root_key],
            );
            if let Some((ref reopen_identity, ref reopen_variant)) = binding {
                let _ = state.db.execute(
                    "DELETE FROM reopen_bindings WHERE identity_key=?1 AND variant_key=?2 AND content_key=?3 AND root_key=?4 AND kind='range_file'",
                    params![reopen_identity, reopen_variant, &session.content, &root_key],
                );
            }
            drop(state);
            if let Some((reopen_identity, reopen_variant)) = binding {
                let _ = session.cache.bind_reopen(
                    &reopen_identity,
                    &reopen_variant,
                    &session.content,
                    &root_key,
                    "vod_hls",
                );
            }
        }
        if let Some(bytes) = manifest_bytes {
            let resource = session.cache.prepare_resource(
                &session.content,
                &url,
                &headers,
                "manifest",
                "application/vnd.apple.mpegurl",
                bytes.len() as u64,
                "",
                false,
                None,
                None,
            )?;
            if session.cache.store_block(&resource, 0, &bytes)? {
                session.cache.finish_resource(&resource)?;
                if linked_to_root {
                    session
                        .cache
                        .link_leaf(&session.content, &root_key, &leaf_key)?;
                }
            }
        }
        Ok(())
    })
    .await;
}

pub(super) struct ResponseCapture {
    session: Arc<CacheSession>,
    mode: CaptureMode,
}

enum CaptureMode {
    KnownLength {
        resource: Resource,
        start: u64,
        expected: u64,
    },
    ChunkedKey {
        url: String,
        effective: String,
        headers: Vec<(String, String)>,
        content_type: String,
        validator: String,
        strong: bool,
    },
}
fn allowed_segment_mime(content_type: &str) -> bool {
    if matches!(
        content_type,
        "text/html" | "application/json" | "text/xml" | "application/xml"
    ) {
        return false;
    }
    content_type.is_empty()
        || content_type.starts_with("video/")
        || content_type.starts_with("audio/")
        || matches!(
            content_type,
            "application/octet-stream"
                | "binary/octet-stream"
                | "image/png"
                | "image/jpeg"
                | "image/gif"
                | "image/webp"
        )
}

fn allowed_key_mime(content_type: &str) -> bool {
    if matches!(
        content_type,
        "text/html"
            | "application/json"
            | "text/xml"
            | "application/xml"
            | "application/x-mpegurl"
            | "application/vnd.apple.mpegurl"
    ) {
        return false;
    }
    matches!(
        content_type,
        "" | "application/octet-stream"
            | "binary/octet-stream"
            | "text/plain"
            | "application/pgp-keys"
    )
}

pub(super) async fn response_capture(
    session: Arc<CacheSession>,
    url: &str,
    effective: &str,
    headers: &[(String, String)],
    status: super::StatusCode,
    response: &reqwest::header::HeaderMap,
    request: &super::HeaderMap,
) -> Option<ResponseCapture> {
    if !session.cache.enabled() || !cacheable_headers(response) {
        return None;
    }
    let content_type = mime(response);
    let (kind, span) = if session.is_kind("range_file")
        && canonical_url(url) == canonical_url(&session.root_url)
    {
        (
            "range",
            AllowedResource {
                kind: AllowedKind::Segment,
                start_ms: None,
                end_ms: None,
                locator_unique: false,
            },
        )
    } else if session.is_kind("vod_hls") {
        let entry = session
            .allowed
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(&canonical_url(url))
            .cloned()?;
        (entry.kind.as_str(), entry)
    } else {
        return None;
    };
    let mime_ok = match kind {
        "range" => {
            content_type.starts_with("video/")
                || content_type.starts_with("audio/")
                || content_type == "application/octet-stream"
        }
        "segment" => allowed_segment_mime(&content_type),
        "key" => allowed_key_mime(&content_type),
        _ => false,
    };
    if !mime_ok {
        return None;
    }
    let length = response
        .get(reqwest::header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse::<u64>().ok());
    let tag = strong_etag(response);
    let content_type = if content_type.is_empty() {
        "application/octet-stream".to_string()
    } else {
        content_type
    };
    let Some(length) = length else {
        if status == super::StatusCode::OK && kind == "key" {
            return Some(ResponseCapture {
                session,
                mode: CaptureMode::ChunkedKey {
                    url: url.to_string(),
                    effective: effective.to_string(),
                    headers: headers.to_vec(),
                    content_type,
                    validator: tag.clone().unwrap_or_default(),
                    strong: tag.is_some(),
                },
            });
        }
        return None;
    };
    if kind == "key" && (length == 0 || length > MAX_HLS_KEY_BYTES) {
        return None;
    }
    let (start, total) = if status == super::StatusCode::PARTIAL_CONTENT {
        let (start, end, total) = strict_content_range(
            response
                .get(reqwest::header::CONTENT_RANGE)?
                .to_str()
                .ok()?,
        )?;
        let WantedRange::Valid {
            start: requested_start,
            end: requested_end,
            partial,
            ..
        } = wanted_range(request, total)
        else {
            return None;
        };
        let complete_hls_item =
            matches!(kind, "segment" | "key") && start == 0 && end + 1 == total && length == total;
        if !partial
            || (!complete_hls_item && tag.is_none())
            || start != requested_start
            || end > requested_end
            || end.checked_sub(start)?.checked_add(1)? != length
            || (kind == "key" && total > MAX_HLS_KEY_BYTES)
        {
            return None;
        }
        (start, total)
    } else if status == super::StatusCode::OK && matches!(kind, "segment" | "key") && length > 0 {
        (0, length)
    } else {
        return None;
    };
    let owner = session.clone();
    let url = url.to_string();
    let effective = effective.to_string();
    let headers = headers.to_vec();
    let strong = tag.is_some();
    let validator = tag.unwrap_or_default();
    let resource = tokio::task::spawn_blocking(move || {
        owner.cache.prepare_response_resource(
            &owner.content,
            &url,
            &effective,
            &headers,
            kind,
            &content_type,
            total,
            &validator,
            strong,
            span.start_ms,
            span.end_ms,
        )
    })
    .await
    .ok()?
    .ok()?;
    Some(ResponseCapture {
        session,
        mode: CaptureMode::KnownLength {
            resource,
            start,
            expected: length,
        },
    })
}

async fn put(cache: Arc<DiskCache>, resource: Resource, start: u64, bytes: Vec<u8>) -> bool {
    tokio::task::spawn_blocking(move || cache.store_block(&resource, start, &bytes))
        .await
        .ok()
        .and_then(Result::ok)
        .unwrap_or(false)
}
struct PendingCapture {
    cache: Arc<DiskCache>,
    resource: Resource,
    finished: bool,
}
impl Drop for PendingCapture {
    fn drop(&mut self) {
        if !self.finished && !self.resource.strong {
            let cache = self.cache.clone();
            let resource = self.resource.clone();
            offload_or_run_cleanup(move || {
                let _ = cache.abandon(&resource);
            });
        }
    }
}
pub(super) fn tee_response(
    capture: ResponseCapture,
    mut upstream: axum::body::BodyDataStream,
) -> super::Body {
    let (tx, rx) = tokio::sync::mpsc::channel::<Result<Bytes, std::io::Error>>(2);
    match capture.mode {
        CaptureMode::ChunkedKey {
            url,
            effective,
            headers,
            content_type,
            validator,
            strong,
        } => {
            let session = capture.session;
            tokio::spawn(async move {
                let mut collected = Vec::with_capacity(MAX_HLS_KEY_BYTES as usize);
                let mut storing = true;
                let mut pending_send: Option<Bytes> = None;
                loop {
                    let chunk = tokio::select! {
                        _ = tx.closed() => return,
                        chunk = std::future::poll_fn(|cx| futures_core::Stream::poll_next(std::pin::Pin::new(&mut upstream), cx)) => chunk,
                    };
                    match chunk {
                        Some(Ok(bytes)) => {
                            if bytes.is_empty() {
                                continue;
                            }
                            if let Some(prev) = pending_send.take() {
                                if tx.send(Ok(prev)).await.is_err() {
                                    return;
                                }
                            }
                            if storing {
                                if (collected.len() as u64).saturating_add(bytes.len() as u64)
                                    <= MAX_HLS_KEY_BYTES
                                {
                                    collected.extend_from_slice(&bytes);
                                } else {
                                    storing = false;
                                    collected.clear();
                                }
                            }
                            pending_send = Some(bytes);
                        }
                        None => {
                            if storing
                                && !collected.is_empty()
                                && (collected.len() as u64) <= MAX_HLS_KEY_BYTES
                            {
                                let total = collected.len() as u64;
                                let owner = session.clone();
                                let _ = tokio::task::spawn_blocking(move || -> CacheResult<()> {
                                    let resource = owner.cache.prepare_response_resource(
                                        &owner.content,
                                        &url,
                                        &effective,
                                        &headers,
                                        "key",
                                        &content_type,
                                        total,
                                        &validator,
                                        strong,
                                        None,
                                        None,
                                    )?;
                                    if owner.cache.store_block(&resource, 0, &collected)? {
                                        owner.cache.finish_resource(&resource)?;
                                    } else if !resource.strong {
                                        let _ = owner.cache.abandon(&resource);
                                    }
                                    Ok(())
                                })
                                .await;
                            }
                            if let Some(last) = pending_send {
                                let _ = tx.send(Ok(last)).await;
                            }
                            return;
                        }
                        Some(Err(_)) => {
                            let _ = tx
                                .send(Err(std::io::Error::other("读取媒体响应失败")))
                                .await;
                            return;
                        }
                    }
                }
            });
            return super::Body::from_stream(super::ChannelStream { rx });
        }
        CaptureMode::KnownLength {
            resource,
            start,
            expected,
        } => {
            let session = capture.session;
            let decouple_downstream =
                session.is_kind("vod_hls") && expected <= HLS_TEE_DECOUPLE_MAX_BYTES;
            tokio::spawn(async move {
                let mut guard = PendingCapture {
                    cache: session.cache.clone(),
                    resource: resource.clone(),
                    finished: false,
                };
                let (mut received, mut block_start) = (0u64, start);
                let mut pending = Vec::with_capacity(BLOCK_BYTES);
                let mut storing = true;
                // Content-Length lets the client finish without polling body EOF. Hold
                // one byte until upstream EOF and this capture's admission attempt have
                // completed, so the next request cannot race an unfinished cache write.
                // Cancellation still drops the capture; network bytes never depend on
                // admission succeeding, only on the bounded write attempt completing.
                let mut final_byte = None;
                if decouple_downstream {
                    let mut outbox: VecDeque<Bytes> = VecDeque::new();
                    loop {
                        let chunk = if !outbox.is_empty() {
                            tokio::select! {
                                permit = tx.reserve() => {
                                    match permit {
                                        Ok(permit) => {
                                            if let Some(front) = outbox.pop_front() {
                                                permit.send(Ok(front));
                                            }
                                            continue;
                                        }
                                        Err(_) => return,
                                    }
                                }
                                chunk = std::future::poll_fn(|cx| futures_core::Stream::poll_next(std::pin::Pin::new(&mut upstream), cx)) => chunk,
                            }
                        } else {
                            tokio::select! {
                                _ = tx.closed() => return,
                                chunk = std::future::poll_fn(|cx| futures_core::Stream::poll_next(std::pin::Pin::new(&mut upstream), cx)) => chunk,
                            }
                        };
                        match chunk {
                            Some(Ok(bytes)) => {
                                if bytes.is_empty() {
                                    continue;
                                }
                                if let Some(last) = final_byte.take() {
                                    outbox.push_back(last);
                                }
                                received = received.saturating_add(bytes.len() as u64);
                                if received == expected && !bytes.is_empty() {
                                    let last = bytes.len() - 1;
                                    if last > 0 {
                                        outbox.push_back(bytes.slice(..last));
                                    }
                                    final_byte = Some(bytes.slice(last..));
                                } else {
                                    outbox.push_back(bytes.clone());
                                }
                                if received > expected {
                                    storing = false;
                                    pending.clear();
                                }
                                if storing {
                                    let mut slice = bytes.as_ref();
                                    while !slice.is_empty() {
                                        let take = (BLOCK_BYTES - pending.len()).min(slice.len());
                                        pending.extend_from_slice(&slice[..take]);
                                        slice = &slice[take..];
                                        if pending.len() == BLOCK_BYTES {
                                            let full = std::mem::replace(
                                                &mut pending,
                                                Vec::with_capacity(BLOCK_BYTES),
                                            );
                                            let length = full.len() as u64;
                                            if !put(
                                                session.cache.clone(),
                                                resource.clone(),
                                                block_start,
                                                full,
                                            )
                                            .await
                                            {
                                                storing = false;
                                                pending.clear();
                                                break;
                                            }
                                            block_start += length;
                                        }
                                    }
                                }
                                // 尽早把已有队列向就绪的下游冲刷，保持零首字节延迟
                                while let Some(front) = outbox.front() {
                                    match tx.try_reserve() {
                                        Ok(permit) => {
                                            let _ = front;
                                            if let Some(item) = outbox.pop_front() {
                                                permit.send(Ok(item));
                                            }
                                        }
                                        Err(tokio::sync::mpsc::error::TrySendError::Full(())) => {
                                            break;
                                        }
                                        Err(tokio::sync::mpsc::error::TrySendError::Closed(())) => {
                                            return;
                                        }
                                    }
                                }
                            }
                            None => {
                                if received != expected {
                                    while let Some(item) = outbox.pop_front() {
                                        if tx.send(Ok(item)).await.is_err() {
                                            return;
                                        }
                                    }
                                    let _ = tx
                                        .send(Err(std::io::Error::other("媒体响应长度不完整")))
                                        .await;
                                    return;
                                }
                                if storing && !pending.is_empty() {
                                    storing = put(
                                        session.cache.clone(),
                                        resource.clone(),
                                        block_start,
                                        pending,
                                    )
                                    .await;
                                }
                                if storing {
                                    let cache = session.cache.clone();
                                    let resource = resource;
                                    guard.finished = tokio::task::spawn_blocking(move || {
                                        cache.finish_resource(&resource)
                                    })
                                    .await
                                    .is_ok_and(|result| result.is_ok());
                                }
                                if let Some(last) = final_byte {
                                    outbox.push_back(last);
                                }
                                while let Some(item) = outbox.pop_front() {
                                    if tx.send(Ok(item)).await.is_err() {
                                        return;
                                    }
                                }
                                return;
                            }
                            Some(Err(_)) => {
                                while let Some(item) = outbox.pop_front() {
                                    if tx.send(Ok(item)).await.is_err() {
                                        return;
                                    }
                                }
                                let _ = tx
                                    .send(Err(std::io::Error::other("读取媒体响应失败")))
                                    .await;
                                return;
                            }
                        }
                    }
                }
                loop {
                    let chunk = tokio::select! {
                        _ = tx.closed() => return,
                        chunk = std::future::poll_fn(|cx| futures_core::Stream::poll_next(std::pin::Pin::new(&mut upstream), cx)) => chunk,
                    };
                    match chunk {
                        Some(Ok(bytes)) => {
                            if let Some(last) = final_byte.take() {
                                if tx.send(Ok(last)).await.is_err() {
                                    return;
                                }
                            }
                            received = received.saturating_add(bytes.len() as u64);
                            if received == expected && !bytes.is_empty() {
                                let last = bytes.len() - 1;
                                if last > 0 && tx.send(Ok(bytes.slice(..last))).await.is_err() {
                                    return;
                                }
                                final_byte = Some(bytes.slice(last..));
                            } else if tx.send(Ok(bytes.clone())).await.is_err() {
                                return;
                            }
                            if received > expected {
                                storing = false;
                                pending.clear();
                            }
                            if storing {
                                let mut slice = bytes.as_ref();
                                while !slice.is_empty() {
                                    let take = (BLOCK_BYTES - pending.len()).min(slice.len());
                                    pending.extend_from_slice(&slice[..take]);
                                    slice = &slice[take..];
                                    if pending.len() == BLOCK_BYTES {
                                        let full = std::mem::replace(
                                            &mut pending,
                                            Vec::with_capacity(BLOCK_BYTES),
                                        );
                                        let length = full.len() as u64;
                                        if !put(
                                            session.cache.clone(),
                                            resource.clone(),
                                            block_start,
                                            full,
                                        )
                                        .await
                                        {
                                            storing = false;
                                            pending.clear();
                                            break;
                                        }
                                        block_start += length;
                                    }
                                }
                            }
                        }
                        None => {
                            if received != expected {
                                let _ = tx
                                    .send(Err(std::io::Error::other("媒体响应长度不完整")))
                                    .await;
                                return;
                            }
                            if storing && !pending.is_empty() {
                                storing = put(
                                    session.cache.clone(),
                                    resource.clone(),
                                    block_start,
                                    pending,
                                )
                                .await;
                            }
                            if storing {
                                let cache = session.cache.clone();
                                let resource = resource;
                                guard.finished = tokio::task::spawn_blocking(move || {
                                    cache.finish_resource(&resource)
                                })
                                .await
                                .is_ok_and(|result| result.is_ok());
                            }
                            if let Some(last) = final_byte {
                                let _ = tx.send(Ok(last)).await;
                            }
                            return;
                        }
                        Some(Err(_)) => {
                            let _ = tx
                                .send(Err(std::io::Error::other("读取媒体响应失败")))
                                .await;
                            return;
                        }
                    }
                }
            });
            super::Body::from_stream(super::ChannelStream { rx })
        }
    }
}

fn session_is_active(
    proxy: &Arc<super::StreamProxy>,
    token: &str,
    session: &Arc<CacheSession>,
) -> bool {
    let table = proxy.hdr_table.lock().unwrap_or_else(|e| e.into_inner());
    table
        .get(token)
        .and_then(|entry| entry.playback_cache.as_ref())
        .is_some_and(|current| Arc::ptr_eq(current, session))
}

pub(super) enum VodHlsSegmentOutcome {
    Served(super::Response),
    UpstreamFallback(reqwest::Response),
    UpstreamError(super::HeaderFailure),
    Bypass,
}

struct ForegroundReaderGuard {
    flight: Arc<SegmentFlight>,
}

impl Drop for ForegroundReaderGuard {
    fn drop(&mut self) {
        let mut st = self.flight.state.lock().unwrap_or_else(|e| e.into_inner());
        st.foreground_readers = st.foreground_readers.saturating_sub(1);
        drop(st);
        self.flight.notify_all();
    }
}

struct FlightCleanupGuard {
    session: Arc<CacheSession>,
    canonical_url: String,
    flight: Arc<SegmentFlight>,
    completed: bool,
}

impl FlightCleanupGuard {
    fn new(session: Arc<CacheSession>, canonical_url: String, flight: Arc<SegmentFlight>) -> Self {
        Self {
            session,
            canonical_url,
            flight,
            completed: false,
        }
    }
}

impl Drop for FlightCleanupGuard {
    fn drop(&mut self) {
        if !self.completed {
            let mut st = self.flight.state.lock().unwrap_or_else(|e| e.into_inner());
            if !matches!(st.phase, FlightPhase::Completed(_)) {
                st.phase = FlightPhase::Failed;
            }
            drop(st);
            self.flight.notify_all();
        }
        let mut flights = self
            .session
            .active_flights
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if flights
            .get(&self.canonical_url)
            .is_some_and(|existing| Arc::ptr_eq(existing, &self.flight))
        {
            flights.remove(&self.canonical_url);
        }
    }
}

fn is_full_segment_request(req_headers: &super::HeaderMap) -> Option<bool> {
    let Some(raw) = req_headers.get(super::header::RANGE) else {
        return Some(false);
    };
    let text = raw.to_str().ok()?.trim();
    if text.eq_ignore_ascii_case("bytes=0-") {
        Some(true)
    } else {
        None
    }
}

fn inspect_segment_headers(
    status: super::StatusCode,
    up_headers: &reqwest::header::HeaderMap,
) -> Option<FlightMeta> {
    if !cacheable_headers(up_headers) {
        return None;
    }
    let raw_mime = mime(up_headers);
    if !allowed_segment_mime(&raw_mime) {
        return None;
    }
    let content_type = if raw_mime.is_empty() {
        "application/octet-stream".to_string()
    } else {
        raw_mime
    };
    let length = up_headers
        .get(reqwest::header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse::<u64>().ok())?;
    if length == 0 || length > HLS_PREFETCH_MAX_SEGMENT_BYTES {
        return None;
    }
    let complete_ok = if status == super::StatusCode::OK {
        true
    } else if status == super::StatusCode::PARTIAL_CONTENT {
        up_headers
            .get(reqwest::header::CONTENT_RANGE)
            .and_then(|v| v.to_str().ok())
            .and_then(strict_content_range)
            .is_some_and(|(s, e, total)| s == 0 && e + 1 == total && length == total)
    } else {
        false
    };
    if !complete_ok {
        return None;
    }
    let accept_ranges = status == super::StatusCode::PARTIAL_CONTENT
        || up_headers
            .get(reqwest::header::ACCEPT_RANGES)
            .and_then(|v| v.to_str().ok())
            .is_some_and(|v| v.trim().eq_ignore_ascii_case("bytes"));
    Some(FlightMeta {
        content_type,
        total_len: length,
        accept_ranges,
        strong_etag: strong_etag(up_headers),
    })
}

fn validate_range_response(
    resp: &reqwest::Response,
    expected_start: u64,
    expected_end: u64,
    meta: &FlightMeta,
) -> bool {
    if resp.status() != super::StatusCode::PARTIAL_CONTENT {
        return false;
    }
    let headers = resp.headers();
    let Some((start, end, total)) = headers
        .get(reqwest::header::CONTENT_RANGE)
        .and_then(|v| v.to_str().ok())
        .and_then(strict_content_range)
    else {
        return false;
    };
    if start != expected_start || end != expected_end || total != meta.total_len {
        return false;
    }
    let expected_len = expected_end - expected_start + 1;
    if let Some(cl) = headers
        .get(reqwest::header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse::<u64>().ok())
    {
        if cl != expected_len {
            return false;
        }
    }
    // Range split/takeover stitching requires a strong ETag validator so we
    // never splice bytes across mutated upstream representations.
    let Some(ref expected_etag) = meta.strong_etag else {
        return false;
    };
    if strong_etag(headers).as_deref() != Some(expected_etag.as_str()) {
        return false;
    }
    true
}

fn build_vod_hls_get(
    client: &reqwest::Client,
    url: &str,
    headers: &[(String, String)],
    range: Option<&str>,
    has_proxy_store: bool,
    force_fresh_conn: bool,
) -> reqwest::RequestBuilder {
    let mut req_headers = super::HeaderMap::new();
    if let Some(r) = range {
        if let Ok(val) = reqwest::header::HeaderValue::from_str(r) {
            req_headers.insert(super::header::RANGE, val);
        }
    }
    let mut rb = super::build_upstream_get(client, url, headers, &req_headers, has_proxy_store);
    if force_fresh_conn {
        rb = rb.header(reqwest::header::CONNECTION, "close");
    }
    rb
}

fn should_abort_background(
    session: &Arc<CacheSession>,
    proxy: &Arc<super::StreamProxy>,
    token: &str,
    flight: &Arc<SegmentFlight>,
) -> bool {
    if flight.has_foreground() {
        return false;
    }
    session.is_prefetch_cancelled()
        || flight.is_background_cancelled()
        || proxy.in_yield_window()
        || !session_is_active(proxy, token, session)
}

async fn wait_background_cancel(
    session: &Arc<CacheSession>,
    proxy: &Arc<super::StreamProxy>,
    token: &str,
    flight: &Arc<SegmentFlight>,
) {
    let mut cancel_rx = session.cancel_tx.subscribe();
    let mut flight_rx = flight.event_tx.subscribe();
    loop {
        let _ = cancel_rx.borrow_and_update();
        let _ = flight_rx.borrow_and_update();
        if should_abort_background(session, proxy, token, flight) {
            return;
        }
        tokio::select! {
            res = cancel_rx.changed() => {
                if res.is_err() && !flight.has_foreground() {
                    return;
                }
            }
            res = flight_rx.changed() => {
                if res.is_err() && !flight.has_foreground() {
                    return;
                }
            }
            _ = tokio::time::sleep(std::time::Duration::from_millis(200)) => {}
        }
    }
}

async fn send_headers_cancellable(
    rb: reqwest::RequestBuilder,
    timeout: std::time::Duration,
    session: &Arc<CacheSession>,
    proxy: &Arc<super::StreamProxy>,
    token: &str,
    flight: &Arc<SegmentFlight>,
) -> Option<Result<reqwest::Response, super::HeaderFailure>> {
    if should_abort_background(session, proxy, token, flight) {
        return None;
    }
    tokio::select! {
        res = super::send_headers(rb, timeout) => Some(res),
        _ = wait_background_cancel(session, proxy, token, flight) => None,
    }
}

async fn fetch_headers_with_fast_retry(
    session: &Arc<CacheSession>,
    proxy: &Arc<super::StreamProxy>,
    token: &str,
    client: &reqwest::Client,
    url: &str,
    headers: &[(String, String)],
    range: Option<&str>,
    flight: &Arc<SegmentFlight>,
    initial_force_close: bool,
) -> Option<Result<reqwest::Response, super::HeaderFailure>> {
    let mut attempt = 0usize;
    loop {
        if should_abort_background(session, proxy, token, flight) {
            return None;
        }
        let is_fg = flight.has_foreground();
        let max_retries = if is_fg {
            HLS_FAST_CONNECT_MAX_RETRIES
        } else {
            1
        };
        let timeout = if is_fg {
            match attempt {
                0 => HLS_FAST_CONNECT_FIRST_TIMEOUT,
                1 => HLS_FAST_CONNECT_RETRY_TIMEOUT,
                _ => HLS_FAST_CONNECT_FINAL_TIMEOUT,
            }
        } else {
            HLS_PREFETCH_HEADER_TIMEOUT
        };
        let force_close = initial_force_close || attempt > 0;
        let rb = build_vod_hls_get(
            client,
            url,
            headers,
            range,
            proxy.proxy_store.is_some(),
            force_close,
        );
        let Some(res) =
            send_headers_cancellable(rb, timeout, session, proxy, token, flight).await
        else {
            return None;
        };
        match res {
            Ok(resp) => return Some(Ok(resp)),
            Err(err) => {
                if err.is_retryable_vod_hls() && attempt < max_retries {
                    attempt += 1;
                    continue;
                }
                if err.connection && proxy.proxy_store.is_none() {
                    if should_abort_background(session, proxy, token, flight) {
                        return None;
                    }
                    let rb_proxy = build_vod_hls_get(
                        &proxy.proxied,
                        url,
                        headers,
                        range,
                        false,
                        true,
                    );
                    let Some(res_proxy) = send_headers_cancellable(
                        rb_proxy,
                        timeout,
                        session,
                        proxy,
                        token,
                        flight,
                    )
                    .await
                    else {
                        return None;
                    };
                    if let Ok(resp) = res_proxy {
                        return Some(Ok(resp));
                    }
                }
                return Some(Err(err));
            }
        }
    }
}

struct SegmentWriter {
    session: Arc<CacheSession>,
    flight: Arc<SegmentFlight>,
    meta: FlightMeta,
    guard: Option<PendingCapture>,
    storing: bool,
    written: u64,
    block_start: u64,
    pending_block: Vec<u8>,
    held_final_byte: Option<Bytes>,
    spill_mode: Option<bool>,
    spill_path: Option<PathBuf>,
    spill_file: Option<File>,
}

impl SegmentWriter {
    fn new(
        session: Arc<CacheSession>,
        flight: Arc<SegmentFlight>,
        meta: FlightMeta,
        resource: Option<Resource>,
    ) -> Self {
        let storing = resource.is_some();
        let guard = resource.map(|res| PendingCapture {
            cache: session.cache.clone(),
            resource: res,
            finished: false,
        });
        Self {
            session,
            flight,
            meta,
            guard,
            storing,
            written: 0,
            block_start: 0,
            pending_block: Vec::with_capacity(BLOCK_BYTES),
            held_final_byte: None,
            spill_mode: None,
            spill_path: None,
            spill_file: None,
        }
    }

    async fn append_spill(&mut self, data: Bytes) -> bool {
        if data.is_empty() {
            return true;
        }
        let Some(path) = self.spill_path.clone() else {
            return false;
        };
        let file_opt = self.spill_file.take();
        let res = tokio::task::spawn_blocking(move || -> std::io::Result<File> {
            let mut file = match file_opt {
                Some(f) => f,
                None => OpenOptions::new().write(true).create_new(true).open(&path)?,
            };
            file.write_all(&data)?;
            file.flush()?;
            Ok(file)
        })
        .await;
        match res {
            Ok(Ok(file)) => {
                self.spill_file = Some(file);
                true
            }
            _ => false,
        }
    }

    fn ensure_spill_mode(&mut self) -> bool {
        if let Some(use_spill) = self.spill_mode {
            return use_spill;
        }
        let mut st = self.flight.state.lock().unwrap_or_else(|e| e.into_inner());
        let use_spill = if st.foreground_readers == 0 && st.chunks.is_empty() {
            let path = self.session.cache.new_flight_spill_path();
            st.spill = Some(Arc::new(SpillFileGuard { path: path.clone() }));
            self.spill_path = Some(path);
            true
        } else {
            false
        };
        self.spill_mode = Some(use_spill);
        use_spill
    }

    async fn push(&mut self, bytes: Bytes) -> bool {
        if bytes.is_empty() {
            return true;
        }
        let next_written = self.written.saturating_add(bytes.len() as u64);
        if next_written > self.meta.total_len {
            return false;
        }
        let use_spill = self.ensure_spill_mode();
        // 保留最后 1 字节直到磁盘 finish_resource 提交完成后再吐出，避免紧邻请求竞态。
        let publish_bytes = if next_written == self.meta.total_len {
            let split_at = bytes.len() - 1;
            self.held_final_byte = Some(bytes.slice(split_at..));
            bytes.slice(..split_at)
        } else {
            bytes.clone()
        };
        if !publish_bytes.is_empty() {
            if use_spill {
                let publish_len = publish_bytes.len() as u64;
                if !self.append_spill(publish_bytes).await {
                    return false;
                }
                let mut st = self.flight.state.lock().unwrap_or_else(|e| e.into_inner());
                st.spilled_len = st.spilled_len.saturating_add(publish_len);
                st.received = st.received.saturating_add(publish_len);
                drop(st);
                self.flight.notify_all();
            } else {
                let mut st = self.flight.state.lock().unwrap_or_else(|e| e.into_inner());
                st.received = st.received.saturating_add(publish_bytes.len() as u64);
                st.chunks.push(publish_bytes);
                drop(st);
                self.flight.notify_all();
            }
        }
        if self.storing {
            if let Some(ref guard) = self.guard {
                let mut slice = bytes.as_ref();
                while !slice.is_empty() {
                    let take = (BLOCK_BYTES - self.pending_block.len()).min(slice.len());
                    self.pending_block.extend_from_slice(&slice[..take]);
                    slice = &slice[take..];
                    if self.pending_block.len() == BLOCK_BYTES {
                        let full = std::mem::replace(
                            &mut self.pending_block,
                            Vec::with_capacity(BLOCK_BYTES),
                        );
                        let block_len = full.len() as u64;
                        if put(
                            self.session.cache.clone(),
                            guard.resource.clone(),
                            self.block_start,
                            full,
                        )
                        .await
                        {
                            self.block_start += block_len;
                        } else {
                            self.storing = false;
                            self.pending_block.clear();
                            break;
                        }
                    }
                }
            }
        }
        self.written = next_written;
        true
    }

    async fn finish(mut self) -> bool {
        if self.written != self.meta.total_len {
            return false;
        }
        if self.storing {
            if let Some(ref mut guard) = self.guard {
                if !self.pending_block.is_empty() {
                    let tail = std::mem::take(&mut self.pending_block);
                    self.storing = put(
                        self.session.cache.clone(),
                        guard.resource.clone(),
                        self.block_start,
                        tail,
                    )
                    .await;
                }
                if self.storing {
                    let cache = self.session.cache.clone();
                    let res = guard.resource.clone();
                    guard.finished =
                        tokio::task::spawn_blocking(move || cache.finish_resource(&res))
                            .await
                            .is_ok_and(|r| r.is_ok());
                }
            }
        }
        if self.spill_mode == Some(true) {
            if let Some(last) = self.held_final_byte.take() {
                if !self.append_spill(last).await {
                    return false;
                }
            }
            // 先释放写句柄，避免 Windows 上后续清理受句柄占用影响。
            self.spill_file.take();
            let mut st = self.flight.state.lock().unwrap_or_else(|e| e.into_inner());
            st.spilled_len = self.meta.total_len;
            st.received = self.meta.total_len;
            st.phase = FlightPhase::Completed(self.meta.clone());
            drop(st);
            self.flight.notify_all();
        } else {
            let mut st = self.flight.state.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(last) = self.held_final_byte.take() {
                st.chunks.push(last);
            }
            st.received = self.meta.total_len;
            st.phase = FlightPhase::Completed(self.meta.clone());
            drop(st);
            self.flight.notify_all();
        }
        true
    }
}

enum DrainOutcome {
    Done,
    Cancelled,
    TakeoverNeeded,
    Fatal,
}

async fn drain_stream_until(
    response: reqwest::Response,
    target_end: u64,
    can_takeover: bool,
    writer: &mut SegmentWriter,
    session: &Arc<CacheSession>,
    proxy: &Arc<super::StreamProxy>,
    token: &str,
    flight: &Arc<SegmentFlight>,
) -> DrainOutcome {
    let mut stream = response.bytes_stream();
    let idle_limit = if can_takeover {
        HLS_CHUNK_IDLE_TIMEOUT
    } else {
        std::time::Duration::from_secs(30)
    };
    let mut window_start = tokio::time::Instant::now();
    let mut window_bytes = 0u64;
    loop {
        if writer.written == target_end {
            return DrainOutcome::Done;
        }
        if should_abort_background(session, proxy, token, flight) {
            return DrainOutcome::Cancelled;
        }
        let next = tokio::select! {
            _ = wait_background_cancel(session, proxy, token, flight) => {
                return DrainOutcome::Cancelled;
            }
            _ = tokio::time::sleep(idle_limit) => {
                return if can_takeover {
                    DrainOutcome::TakeoverNeeded
                } else {
                    DrainOutcome::Fatal
                };
            }
            chunk = std::future::poll_fn(|cx| {
                futures_core::Stream::poll_next(std::pin::Pin::new(&mut stream), cx)
            }) => chunk,
        };
        match next {
            Some(Ok(bytes)) => {
                if bytes.is_empty() {
                    continue;
                }
                if writer.written.saturating_add(bytes.len() as u64) > target_end {
                    return DrainOutcome::Fatal;
                }
                let chunk_len = bytes.len() as u64;
                if !writer.push(bytes).await {
                    return DrainOutcome::Fatal;
                }
                if writer.written == target_end {
                    return DrainOutcome::Done;
                }
                if can_takeover {
                    window_bytes = window_bytes.saturating_add(chunk_len);
                    let elapsed = window_start.elapsed();
                    if elapsed >= HLS_SLOW_OBSERVE_WINDOW {
                        let bps =
                            (window_bytes as f64 / elapsed.as_secs_f64().max(0.001)) as u64;
                        let remaining = target_end.saturating_sub(writer.written);
                        if bps < HLS_SLOW_SPEED_THRESHOLD_BPS
                            && remaining >= HLS_TAKEOVER_MIN_REMAINING
                        {
                            return DrainOutcome::TakeoverNeeded;
                        }
                        window_start = tokio::time::Instant::now();
                        window_bytes = 0;
                    }
                }
            }
            None => {
                return if writer.written == target_end {
                    DrainOutcome::Done
                } else if can_takeover {
                    DrainOutcome::TakeoverNeeded
                } else {
                    DrainOutcome::Fatal
                };
            }
            Some(Err(_)) => {
                return if can_takeover {
                    DrainOutcome::TakeoverNeeded
                } else {
                    DrainOutcome::Fatal
                };
            }
        }
    }
}

async fn fetch_tail_range_to_mem(
    session: Arc<CacheSession>,
    proxy: Arc<super::StreamProxy>,
    token: String,
    client: reqwest::Client,
    url: String,
    headers: Vec<(String, String)>,
    start: u64,
    end: u64,
    meta: FlightMeta,
    flight: Arc<SegmentFlight>,
) -> Option<Vec<Bytes>> {
    let range = format!("bytes={start}-{end}");
    let resp = fetch_headers_with_fast_retry(
        &session,
        &proxy,
        &token,
        &client,
        &url,
        &headers,
        Some(&range),
        &flight,
        true,
    )
    .await?
    .ok()?;
    if !validate_range_response(&resp, start, end, &meta) {
        return None;
    }
    let expected = end - start + 1;
    let mut stream = resp.bytes_stream();
    let mut chunks = Vec::new();
    let mut got = 0u64;
    let mut window_start = tokio::time::Instant::now();
    let mut window_bytes = 0u64;
    loop {
        if got == expected {
            return Some(chunks);
        }
        if should_abort_background(&session, &proxy, &token, &flight) {
            return None;
        }
        let next = tokio::select! {
            _ = wait_background_cancel(&session, &proxy, &token, &flight) => return None,
            _ = tokio::time::sleep(HLS_CHUNK_IDLE_TIMEOUT) => return None,
            chunk = std::future::poll_fn(|cx| {
                futures_core::Stream::poll_next(std::pin::Pin::new(&mut stream), cx)
            }) => chunk,
        };
        match next {
            Some(Ok(bytes)) => {
                if bytes.is_empty() {
                    continue;
                }
                let next_got = got.saturating_add(bytes.len() as u64);
                if next_got > expected {
                    return None;
                }
                let chunk_len = bytes.len() as u64;
                chunks.push(bytes);
                got = next_got;
                if got == expected {
                    return Some(chunks);
                }
                window_bytes = window_bytes.saturating_add(chunk_len);
                let elapsed = window_start.elapsed();
                if elapsed >= HLS_SLOW_OBSERVE_WINDOW {
                    let bps = (window_bytes as f64 / elapsed.as_secs_f64().max(0.001)) as u64;
                    let remaining = expected.saturating_sub(got);
                    if bps < HLS_SLOW_SPEED_THRESHOLD_BPS
                        && remaining >= HLS_TAKEOVER_MIN_REMAINING
                    {
                        return None;
                    }
                    window_start = tokio::time::Instant::now();
                    window_bytes = 0;
                }
            }
            None => return (got == expected).then_some(chunks),
            Some(Err(_)) => return None,
        }
    }
}

async fn download_segment_with_takeover(
    session: Arc<CacheSession>,
    proxy: Arc<super::StreamProxy>,
    token: String,
    client: reqwest::Client,
    seg_url: String,
    headers: Vec<(String, String)>,
    initial_response: reqwest::Response,
    meta: FlightMeta,
    resource: Option<Resource>,
    flight: Arc<SegmentFlight>,
    mut cleanup: FlightCleanupGuard,
) -> bool {
    let mut writer = SegmentWriter::new(session.clone(), flight.clone(), meta.clone(), resource);
    let mut current: Option<(reqwest::Response, u64)> = Some((initial_response, meta.total_len));
    let mut takeovers = 0usize;
    let mut need_continuation_only = false;
    let can_range_resume = meta.accept_ranges && meta.strong_etag.is_some();

    while writer.written < meta.total_len {
        if should_abort_background(&session, &proxy, &token, &flight) {
            return false;
        }
        if let Some((resp, target_end)) = current.take() {
            let can_takeover = can_range_resume && takeovers < HLS_MAX_TAKEOVERS_PER_SEGMENT;
            match drain_stream_until(
                resp,
                target_end,
                can_takeover,
                &mut writer,
                &session,
                &proxy,
                &token,
                &flight,
            )
            .await
            {
                DrainOutcome::Done => {
                    if writer.written == meta.total_len {
                        break;
                    }
                    need_continuation_only = true;
                    continue;
                }
                DrainOutcome::Cancelled | DrainOutcome::Fatal => return false,
                DrainOutcome::TakeoverNeeded => {
                    if !can_range_resume || takeovers >= HLS_MAX_TAKEOVERS_PER_SEGMENT {
                        return false;
                    }
                }
            }
        }

        if !can_range_resume {
            return false;
        }
        if need_continuation_only {
            need_continuation_only = false;
        } else {
            if takeovers >= HLS_MAX_TAKEOVERS_PER_SEGMENT {
                return false;
            }
            takeovers += 1;
        }

        let pos = writer.written;
        let remaining = meta.total_len.saturating_sub(pos);
        if remaining == 0 {
            break;
        }

        if remaining >= HLS_TAKEOVER_SPLIT_MIN_BYTES {
            let mid = pos + remaining / 2;
            let r1 = format!("bytes={pos}-{}", mid - 1);
            let mut tail_handle = tokio::spawn(fetch_tail_range_to_mem(
                session.clone(),
                proxy.clone(),
                token.clone(),
                client.clone(),
                seg_url.clone(),
                headers.clone(),
                mid,
                meta.total_len - 1,
                meta.clone(),
                flight.clone(),
            ));
            let Some(Ok(resp1)) = fetch_headers_with_fast_retry(
                &session,
                &proxy,
                &token,
                &client,
                &seg_url,
                &headers,
                Some(&r1),
                &flight,
                true,
            )
            .await
            else {
                tail_handle.abort();
                if takeovers < HLS_MAX_TAKEOVERS_PER_SEGMENT {
                    continue;
                }
                return false;
            };
            if !validate_range_response(&resp1, pos, mid - 1, &meta) {
                tail_handle.abort();
                return false;
            }
            let can_retry_part1 = takeovers < HLS_MAX_TAKEOVERS_PER_SEGMENT;
            match drain_stream_until(
                resp1,
                mid,
                can_retry_part1,
                &mut writer,
                &session,
                &proxy,
                &token,
                &flight,
            )
            .await
            {
                DrainOutcome::Done => {
                    // 前半段已完整流式提交；等待并行后半段，若后半段失败则退回单路补齐 [mid, total_len)。
                    let tail_chunks = tokio::select! {
                        _ = wait_background_cancel(&session, &proxy, &token, &flight) => {
                            tail_handle.abort();
                            return false;
                        }
                        res = &mut tail_handle => res.ok().flatten(),
                    };
                    if let Some(chunks) = tail_chunks {
                        let tail_total: u64 = chunks.iter().map(|c| c.len() as u64).sum();
                        if tail_total == meta.total_len - mid {
                            for chunk in chunks {
                                if !writer.push(chunk).await {
                                    return false;
                                }
                            }
                            break;
                        }
                    }
                    need_continuation_only = true;
                }
                DrainOutcome::Cancelled | DrainOutcome::Fatal => {
                    tail_handle.abort();
                    return false;
                }
                DrainOutcome::TakeoverNeeded => {
                    tail_handle.abort();
                }
            }
        } else {
            let range = format!("bytes={pos}-{}", meta.total_len - 1);
            let Some(Ok(resp)) = fetch_headers_with_fast_retry(
                &session,
                &proxy,
                &token,
                &client,
                &seg_url,
                &headers,
                Some(&range),
                &flight,
                true,
            )
            .await
            else {
                if takeovers < HLS_MAX_TAKEOVERS_PER_SEGMENT {
                    continue;
                }
                return false;
            };
            if !validate_range_response(&resp, pos, meta.total_len - 1, &meta) {
                return false;
            }
            current = Some((resp, meta.total_len));
        }
    }

    if writer.finish().await {
        cleanup.completed = true;
        true
    } else {
        false
    }
}

fn build_flight_response(
    flight: Arc<SegmentFlight>,
    fg_guard: ForegroundReaderGuard,
    meta: &FlightMeta,
    req_is_open_range_zero: bool,
) -> super::Response {
    let (tx, rx) = tokio::sync::mpsc::channel::<Result<Bytes, std::io::Error>>(4);
    tokio::spawn(async move {
        let _guard = fg_guard;
        // 保持 flight 声明早于 spill_reader：Rust 按逆序 Drop，确保先关闭文件句柄再由 SpillFileGuard 删除临时文件。
        let flight = flight;
        let mut spill_reader: Option<File> = None;
        let mut event_rx = flight.event_tx.subscribe();
        let mut idx = 0usize;
        let mut spill_offset = 0u64;
        loop {
            let _ = event_rx.borrow_and_update();
            enum NextAction {
                Chunk(Bytes),
                ReadSpill { path: PathBuf, offset: u64, len: usize },
                Done,
                Failed,
                Wait,
            }
            let action = {
                let st = flight.state.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(ref spill) = st.spill {
                    if spill_offset < st.spilled_len {
                        let avail = (st.spilled_len - spill_offset).min(256 * 1024) as usize;
                        NextAction::ReadSpill {
                            path: spill.path.clone(),
                            offset: spill_offset,
                            len: avail,
                        }
                    } else {
                        match st.phase {
                            FlightPhase::Completed(_) => NextAction::Done,
                            FlightPhase::Failed => NextAction::Failed,
                            FlightPhase::Connecting | FlightPhase::Streaming(_) => NextAction::Wait,
                        }
                    }
                } else if idx < st.chunks.len() {
                    NextAction::Chunk(st.chunks[idx].clone())
                } else {
                    match st.phase {
                        FlightPhase::Completed(_) => NextAction::Done,
                        FlightPhase::Failed => NextAction::Failed,
                        FlightPhase::Connecting | FlightPhase::Streaming(_) => NextAction::Wait,
                    }
                }
            };
            match action {
                NextAction::Chunk(chunk) => {
                    idx += 1;
                    if tx.send(Ok(chunk)).await.is_err() {
                        return;
                    }
                    continue;
                }
                NextAction::ReadSpill { path, offset, len } => {
                    let reader_opt = spill_reader.take();
                    let read_res = tokio::task::spawn_blocking(move || -> std::io::Result<(File, Vec<u8>)> {
                        let mut file = match reader_opt {
                            Some(f) => f,
                            None => {
                                let mut f = File::open(&path)?;
                                if offset > 0 {
                                    f.seek(SeekFrom::Start(offset))?;
                                }
                                f
                            }
                        };
                        let mut buf = vec![0u8; len];
                        file.read_exact(&mut buf)?;
                        Ok((file, buf))
                    })
                    .await;
                    match read_res {
                        Ok(Ok((file, buf))) => {
                            spill_reader = Some(file);
                            spill_offset = spill_offset.saturating_add(buf.len() as u64);
                            if tx.send(Ok(Bytes::from(buf))).await.is_err() {
                                return;
                            }
                            continue;
                        }
                        _ => {
                            let _ = tx
                                .send(Err(std::io::Error::other("读取媒体响应失败")))
                                .await;
                            return;
                        }
                    }
                }
                NextAction::Done => return,
                NextAction::Failed => {
                    let _ = tx
                        .send(Err(std::io::Error::other("读取媒体响应失败")))
                        .await;
                    return;
                }
                NextAction::Wait => {}
            }
            tokio::select! {
                _ = tx.closed() => return,
                res = event_rx.changed() => {
                    if res.is_err() {
                        return;
                    }
                }
            }
        }
    });

    let mut out = super::Response::builder()
        .status(if req_is_open_range_zero {
            super::StatusCode::PARTIAL_CONTENT
        } else {
            super::StatusCode::OK
        })
        .header(super::header::CONTENT_TYPE, meta.content_type.as_str())
        .header(super::header::CONTENT_LENGTH, meta.total_len.to_string())
        .header(
            super::header::ACCESS_CONTROL_ALLOW_METHODS,
            "GET, HEAD, OPTIONS",
        )
        .header(
            super::header::ACCESS_CONTROL_ALLOW_HEADERS,
            "Range, Content-Type, Accept, Origin",
        )
        .header(
            super::header::ACCESS_CONTROL_EXPOSE_HEADERS,
            "Content-Length, Content-Range, Content-Type, Accept-Ranges",
        );
    if req_is_open_range_zero {
        out = out
            .header(super::header::ACCEPT_RANGES, "bytes")
            .header(
                super::header::CONTENT_RANGE,
                format!("bytes 0-{}/{}", meta.total_len - 1, meta.total_len),
            );
    } else if meta.accept_ranges {
        out = out.header(super::header::ACCEPT_RANGES, "bytes");
    }
    out.body(super::Body::from_stream(super::ChannelStream { rx }))
        .unwrap_or_else(|_| {
            super::IntoResponse::into_response((
                super::StatusCode::INTERNAL_SERVER_ERROR,
                "组装媒体响应失败",
            ))
        })
}

async fn wait_flight_ready(flight: &Arc<SegmentFlight>) -> Option<FlightMeta> {
    let mut event_rx = flight.event_tx.subscribe();
    loop {
        let _ = event_rx.borrow_and_update();
        {
            let st = flight.state.lock().unwrap_or_else(|e| e.into_inner());
            match &st.phase {
                FlightPhase::Streaming(meta) | FlightPhase::Completed(meta) => {
                    return Some(meta.clone());
                }
                FlightPhase::Failed => return None,
                FlightPhase::Connecting => {}
            }
        }
        if event_rx.changed().await.is_err() {
            return None;
        }
    }
}

/// 前台 `vod_hls` 完整分片请求（无 Range 或 `Range: bytes=0-`）的统一共享引擎：
/// - 若该分片已有后台预读在途，立即挂载并升级为前台优先级，零延迟复用已下字节流；
/// - 否则发起新共享下载，支持超时/断连快连重试与慢流 Range 断点无损接管；
/// - 首响不满足分片缓存契约（非 200/206、超 32MB、HTML 错误页等）时通过
///   `UpstreamFallback` 把原响应原样交还 `forward_request`，零重复回源。
pub(super) async fn serve_vod_hls_segment(
    session: Arc<CacheSession>,
    proxy: Arc<super::StreamProxy>,
    token: &str,
    client: &reqwest::Client,
    upstream_url: &str,
    headers: &[(String, String)],
    req_headers: &super::HeaderMap,
) -> VodHlsSegmentOutcome {
    if !session.is_kind("vod_hls") || !session.cache.enabled() {
        return VodHlsSegmentOutcome::Bypass;
    }
    let Some(req_is_open_range_zero) = is_full_segment_request(req_headers) else {
        return VodHlsSegmentOutcome::Bypass;
    };
    let canon = canonical_url(upstream_url);
    let span = {
        let allowed = session.allowed.lock().unwrap_or_else(|e| e.into_inner());
        match allowed.get(&canon) {
            Some(entry) if entry.kind == AllowedKind::Segment => entry.clone(),
            _ => return VodHlsSegmentOutcome::Bypass,
        }
    };

    session.touch_activity();
    schedule_hls_lookahead(session.clone(), proxy.clone(), token, upstream_url, headers);

    for attach_attempt in 0..2 {
        let existing = {
            let mut flights = session
                .active_flights
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if let Some(flight) = flights.get(&canon).cloned() {
                let mut st = flight.state.lock().unwrap_or_else(|e| e.into_inner());
                if matches!(st.phase, FlightPhase::Failed) {
                    drop(st);
                    flights.remove(&canon);
                    None
                } else {
                    st.foreground_readers += 1;
                    st.background_cancelled = false;
                    drop(st);
                    flight.notify_all();
                    Some((flight.clone(), ForegroundReaderGuard { flight }))
                }
            } else {
                None
            }
        };

        if let Some((flight, fg_guard)) = existing {
            if let Some(meta) = wait_flight_ready(&flight).await {
                return VodHlsSegmentOutcome::Served(build_flight_response(
                    flight,
                    fg_guard,
                    &meta,
                    req_is_open_range_zero,
                ));
            }
            drop(fg_guard);
            if let Some(resp) = cached_response(
                session.clone(),
                proxy.clone(),
                token,
                upstream_url,
                headers,
                req_headers,
            )
            .await
            {
                return VodHlsSegmentOutcome::Served(resp);
            }
            if attach_attempt == 0 {
                continue;
            }
        }

        // 在创建新 flight 前再查一次磁盘缓存，防止后台预读刚落盘并移出 active_flights。
        if let Some(resp) = cached_response(
            session.clone(),
            proxy.clone(),
            token,
            upstream_url,
            headers,
            req_headers,
        )
        .await
        {
            return VodHlsSegmentOutcome::Served(resp);
        }

        let new_flight = SegmentFlight::new(true);
        let fg_guard = ForegroundReaderGuard {
            flight: new_flight.clone(),
        };
        let inserted = {
            let mut flights = session
                .active_flights
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            if flights.contains_key(&canon) {
                false
            } else {
                flights.insert(canon.clone(), new_flight.clone());
                true
            }
        };
        if !inserted {
            drop(fg_guard);
            continue;
        }
        let cleanup = FlightCleanupGuard::new(session.clone(), canon.clone(), new_flight.clone());

        let range_arg = req_is_open_range_zero.then_some("bytes=0-");
        let upstream = match fetch_headers_with_fast_retry(
            &session,
            &proxy,
            token,
            client,
            upstream_url,
            headers,
            range_arg,
            &new_flight,
            false,
        )
        .await
        {
            Some(Ok(resp)) => resp,
            Some(Err(err)) => return VodHlsSegmentOutcome::UpstreamError(err),
            None => return VodHlsSegmentOutcome::Bypass,
        };

        let status = upstream.status();
        let up_headers = upstream.headers().clone();
        let effective = upstream.url().to_string();
        let Some(meta) = inspect_segment_headers(status, &up_headers) else {
            return VodHlsSegmentOutcome::UpstreamFallback(upstream);
        };

        let strong = meta.strong_etag.is_some();
        let validator = meta.strong_etag.clone().unwrap_or_default();
        let owner = session.clone();
        let prep_url = upstream_url.to_string();
        let prep_headers = headers.to_vec();
        let prep_ct = meta.content_type.clone();
        let prep_len = meta.total_len;
        let resource = tokio::task::spawn_blocking(move || {
            owner.cache.prepare_response_resource(
                &owner.content,
                &prep_url,
                &effective,
                &prep_headers,
                "segment",
                &prep_ct,
                prep_len,
                &validator,
                strong,
                span.start_ms,
                span.end_ms,
            )
        })
        .await
        .ok()
        .and_then(Result::ok);

        {
            let mut st = new_flight.state.lock().unwrap_or_else(|e| e.into_inner());
            st.phase = FlightPhase::Streaming(meta.clone());
        }
        new_flight.notify_all();

        let worker_session = session.clone();
        let worker_proxy = proxy.clone();
        let worker_token = token.to_string();
        let worker_client = client.clone();
        let worker_url = upstream_url.to_string();
        let worker_headers = headers.to_vec();
        let worker_meta = meta.clone();
        let worker_flight = new_flight.clone();
        tokio::spawn(async move {
            let _ = download_segment_with_takeover(
                worker_session,
                worker_proxy,
                worker_token,
                worker_client,
                worker_url,
                worker_headers,
                upstream,
                worker_meta,
                resource,
                worker_flight,
                cleanup,
            )
            .await;
        });

        return VodHlsSegmentOutcome::Served(build_flight_response(
            new_flight,
            fg_guard,
            &meta,
            req_is_open_range_zero,
        ));
    }

    VodHlsSegmentOutcome::Bypass
}

fn compute_lookahead_window(
    segments: &[OrderedSegment],
    anchor_index: usize,
) -> Vec<OrderedSegment> {
    if segments.len() < HLS_PREFETCH_MIN_SEGMENTS || anchor_index >= segments.len() {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut accum_ms = 0u64;
    for seg in segments
        .iter()
        .skip(anchor_index + 1)
        .take(HLS_PREFETCH_LOOKAHEAD_SEGMENTS)
    {
        if !out.is_empty() && accum_ms.saturating_add(seg.duration_ms) > HLS_PREFETCH_LOOKAHEAD_MS {
            break;
        }
        accum_ms = accum_ms.saturating_add(seg.duration_ms);
        out.push(seg.clone());
    }
    out
}

/// 在 `vod_hls` 播放过程中，按有序分片清单维护有界前向滑动窗口（最多 12 片且累计 <= 75s、
/// 最多 4 路并发），通过链式泵自动填满窗口并在播放推进时持续前滑；
/// 严格服从 seek 避让窗口（`in_yield_window`）、会话生命周期、60s 无活动止损与退出释放取消。
pub(super) fn schedule_hls_lookahead(
    session: Arc<CacheSession>,
    proxy: Arc<super::StreamProxy>,
    token: &str,
    current_url: &str,
    headers: &[(String, String)],
) {
    if !session.is_kind("vod_hls")
        || !session.cache.enabled()
        || session.is_prefetch_cancelled()
        || !session_is_active(&proxy, token, &session)
    {
        return;
    }
    session.touch_activity();
    let current_key = canonical_url(current_url);
    let (pos, window_keys) = {
        let segments = session
            .ordered_segments
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if segments.len() < HLS_PREFETCH_MIN_SEGMENTS {
            return;
        }
        let Some(pos) = segments.iter().position(|s| s.canonical_url == current_key) else {
            return;
        };
        let window = compute_lookahead_window(&segments, pos);
        let mut keys: HashSet<String> = window.into_iter().map(|s| s.canonical_url).collect();
        keys.insert(current_key);
        (pos, keys)
    };

    {
        let mut lh = session.lookahead.lock().unwrap_or_else(|e| e.into_inner());
        lh.anchor_index = Some(pos);
        lh.headers = headers.to_vec();
        lh.token = token.to_string();
    }

    // 播放锚点移动后，立即取消已滑出新窗口的纯后台预读，释放并发槽位。
    let stale_flights: Vec<Arc<SegmentFlight>> = {
        let flights = session
            .active_flights
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        flights
            .iter()
            .filter(|(k, _)| !window_keys.contains(*k))
            .map(|(_, f)| f.clone())
            .collect()
    };
    for flight in stale_flights {
        flight.cancel_if_background();
    }

    if proxy.in_yield_window() || proxy.in_rate_limit_cooldown() {
        return;
    }
    spawn_lookahead_pump(session, proxy);
}

fn spawn_lookahead_pump(session: Arc<CacheSession>, proxy: Arc<super::StreamProxy>) {
    {
        let mut lh = session.lookahead.lock().unwrap_or_else(|e| e.into_inner());
        if lh.pumping {
            lh.repump = true;
            return;
        }
        lh.pumping = true;
        lh.repump = false;
    }

    tokio::spawn(async move {
        struct PumpReset(Arc<CacheSession>);
        impl Drop for PumpReset {
            fn drop(&mut self) {
                let mut lh = self.0.lookahead.lock().unwrap_or_else(|e| e.into_inner());
                lh.pumping = false;
            }
        }
        let _reset = PumpReset(session.clone());

        loop {
            let (anchor_index, token, headers) = {
                let mut lh = session.lookahead.lock().unwrap_or_else(|e| e.into_inner());
                lh.repump = false;
                let Some(idx) = lh.anchor_index else {
                    lh.pumping = false;
                    return;
                };
                (idx, lh.token.clone(), lh.headers.clone())
            };

            if token.is_empty()
                || session.is_prefetch_cancelled()
                || proxy.in_yield_window()
                || proxy.in_rate_limit_cooldown()
                || !session.cache.enabled()
                || !session_is_active(&proxy, &token, &session)
            {
                return;
            }

            let candidates = {
                let segs = session
                    .ordered_segments
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                compute_lookahead_window(&segs, anchor_index)
            };
            if candidates.is_empty() {
                return;
            }

            let to_check: Vec<OrderedSegment> = {
                let flights = session
                    .active_flights
                    .lock()
                    .unwrap_or_else(|e| e.into_inner());
                candidates
                    .into_iter()
                    .filter(|seg| !flights.contains_key(&seg.canonical_url))
                    .collect()
            };

            let target_concurrency = if proxy.weak_network_boost_active() {
                HLS_PREFETCH_BOOST_CONCURRENCY
            } else {
                HLS_PREFETCH_CONCURRENCY
            };
            let in_flight = HLS_PREFETCH_BOOST_CONCURRENCY
                .saturating_sub(session.prefetch_slots.available_permits());

            if in_flight < target_concurrency && !to_check.is_empty() {
                let cache = session.cache.clone();
                let content = session.content.clone();
                let check_headers = headers.clone();
                let uncached = tokio::task::spawn_blocking(move || -> Vec<OrderedSegment> {
                    let mut missing = Vec::new();
                    for seg in to_check {
                        let mut cached = false;
                        if let Ok(Some(exact)) =
                            cache.lookup(&content, &seg.fetch_url, &check_headers)
                        {
                            if exact.kind == "segment" && exact.complete {
                                cached = true;
                            }
                        }
                        if !cached && seg.locator_unique {
                            if let Ok(Some(found)) = cache.lookup_complete_by_locator(
                                &content,
                                &seg.fetch_url,
                                &check_headers,
                                "segment",
                            ) {
                                cached = found.complete;
                            }
                        }
                        if !cached {
                            missing.push(seg);
                        }
                    }
                    missing
                })
                .await
                .unwrap_or_default();

                for seg in uncached {
                    if session.is_prefetch_cancelled()
                        || proxy.in_yield_window()
                        || proxy.in_rate_limit_cooldown()
                        || !session_is_active(&proxy, &token, &session)
                    {
                        return;
                    }
                    let used = HLS_PREFETCH_BOOST_CONCURRENCY
                        .saturating_sub(session.prefetch_slots.available_permits());
                    if used >= target_concurrency {
                        break;
                    }
                    let Ok(permit) = session.prefetch_slots.clone().try_acquire_owned() else {
                        break;
                    };
                    let flight = {
                        let mut flights = session
                            .active_flights
                            .lock()
                            .unwrap_or_else(|e| e.into_inner());
                        if flights.contains_key(&seg.canonical_url) {
                            drop(permit);
                            continue;
                        }
                        let f = SegmentFlight::new(false);
                        flights.insert(seg.canonical_url.clone(), f.clone());
                        f
                    };
                    let session_task = session.clone();
                    let proxy_task = proxy.clone();
                    let token_task = token.clone();
                    let headers_task = headers.clone();
                    tokio::spawn(async move {
                        let succeeded = prefetch_one_segment(
                            session_task.clone(),
                            proxy_task.clone(),
                            token_task,
                            seg,
                            headers_task,
                            flight,
                        )
                        .await;
                        drop(permit);
                        if succeeded {
                            spawn_lookahead_pump(session_task, proxy_task);
                        }
                    });
                }
            }

            let should_loop = {
                let mut lh = session.lookahead.lock().unwrap_or_else(|e| e.into_inner());
                if lh.repump {
                    lh.repump = false;
                    true
                } else {
                    lh.pumping = false;
                    false
                }
            };
            if !should_loop {
                return;
            }
        }
    });
}

async fn prefetch_one_segment(
    session: Arc<CacheSession>,
    proxy: Arc<super::StreamProxy>,
    token: String,
    seg: OrderedSegment,
    headers: Vec<(String, String)>,
    flight: Arc<SegmentFlight>,
) -> bool {
    let cleanup = FlightCleanupGuard::new(session.clone(), seg.canonical_url.clone(), flight.clone());
    if should_abort_background(&session, &proxy, &token, &flight) || !session.cache.enabled() {
        return false;
    }
    let provider = proxy.provider_for_hdr_token(&token);
    let Ok(client) = proxy.scoped_forward_client_for(
        super::ForwardKind::Media,
        provider.as_deref(),
        None,
    ) else {
        return false;
    };
    let upstream = match fetch_headers_with_fast_retry(
        &session,
        &proxy,
        &token,
        &client,
        &seg.fetch_url,
        &headers,
        None,
        &flight,
        false,
    )
    .await
    {
        Some(Ok(resp)) => resp,
        Some(Err(err)) => {
            if err.deadline {
                proxy.record_prefetch_pressure_failure(None, true, "hls_prefetch_timeout");
            }
            return false;
        }
        None => return false,
    };
    if should_abort_background(&session, &proxy, &token, &flight) {
        return false;
    }
    let status = upstream.status();
    if matches!(status.as_u16(), 429 | 502 | 503) {
        proxy.record_prefetch_pressure_failure(
            Some(status.as_u16()),
            false,
            "hls_prefetch_http_pressure",
        );
        return false;
    }
    let up_headers = upstream.headers().clone();
    let effective = upstream.url().to_string();
    let Some(meta) = inspect_segment_headers(status, &up_headers) else {
        return false;
    };

    let strong = meta.strong_etag.is_some();
    let validator = meta.strong_etag.clone().unwrap_or_default();
    let owner = session.clone();
    let prep_url = seg.fetch_url.clone();
    let prep_headers = headers.clone();
    let prep_ct = meta.content_type.clone();
    let prep_len = meta.total_len;
    let Ok(Ok(resource)) = tokio::task::spawn_blocking(move || {
        owner.cache.prepare_response_resource(
            &owner.content,
            &prep_url,
            &effective,
            &prep_headers,
            "segment",
            &prep_ct,
            prep_len,
            &validator,
            strong,
            seg.start_ms,
            seg.end_ms,
        )
    })
    .await
    else {
        return false;
    };

    {
        let mut st = flight.state.lock().unwrap_or_else(|e| e.into_inner());
        st.phase = FlightPhase::Streaming(meta.clone());
    }
    flight.notify_all();

    let ok = download_segment_with_takeover(
        session,
        proxy.clone(),
        token,
        client,
        seg.fetch_url,
        headers,
        upstream,
        meta,
        Some(resource),
        flight,
        cleanup,
    )
    .await;
    if ok {
        proxy.record_prefetch_success();
    }
    ok
}

struct RangeLease {
    cache: Arc<DiskCache>,
    ids: Vec<i64>,
}
impl Drop for RangeLease {
    fn drop(&mut self) {
        let ids = std::mem::take(&mut self.ids);
        if ids.is_empty() {
            return;
        }
        let cache = self.cache.clone();
        offload_or_run_cleanup(move || {
            let mut state = cache.state.lock().unwrap_or_else(|e| e.into_inner());
            for id in ids {
                cache.release_pin_locked(&mut state, id);
            }
        });
    }
}
struct CachedBody {
    rx: tokio::sync::mpsc::Receiver<Result<Bytes, std::io::Error>>,
    _lease: RangeLease,
}
impl futures_core::Stream for CachedBody {
    type Item = Result<Bytes, std::io::Error>;
    fn poll_next(
        mut self: std::pin::Pin<&mut Self>,
        context: &mut std::task::Context<'_>,
    ) -> std::task::Poll<Option<Self::Item>> {
        self.rx.poll_recv(context)
    }
}

impl DiskCache {
    fn abandon(&self, resource: &Resource) -> CacheResult<()> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let rows = {
            let mut query = state
                .db
                .prepare("SELECT id,name FROM blocks WHERE resource_key=?1")
                .map_err(error)?;
            let rows = query
                .query_map([&resource.resource_key], |r| {
                    Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?))
                })
                .map_err(error)?;
            rows.collect::<Result<Vec<_>, _>>().map_err(error)?
        };
        let mut touched_resources = Vec::new();
        for (id, name) in rows {
            let (_, rk) = self.remove_locked_with_resource(&mut state, id, &name)?;
            if let Some(rk) = rk {
                touched_resources.push(rk);
            }
        }
        Self::prune_resource_orphans_locked(&mut state, &touched_resources, false)?;
        Ok(())
    }
    fn pin_range(
        self: &Arc<Self>,
        resource: &Resource,
        start: u64,
        end: u64,
        allow_prefix: bool,
    ) -> CacheResult<Option<(RangeLease, u64)>> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if !state.enabled || resource.epoch != state.epoch {
            return Ok(None);
        }
        let rows = {
            let mut query = state.db.prepare("SELECT id,start,start+bytes FROM blocks WHERE resource_key=?1 AND start<=?3 AND start+bytes>?2 ORDER BY start,id").map_err(error)?;
            let rows = query
                .query_map(params![resource.resource_key, start, end], |r| {
                    Ok((
                        r.get::<_, i64>(0)?,
                        r.get::<_, u64>(1)?,
                        r.get::<_, u64>(2)?,
                    ))
                })
                .map_err(error)?;
            rows.collect::<Result<Vec<_>, _>>().map_err(error)?
        };
        let (mut cursor, mut ids) = (start, Vec::new());
        for (id, from, to) in rows {
            if from > cursor || cursor > end {
                break;
            }
            if to <= cursor {
                continue;
            }
            ids.push(id);
            cursor = cursor.max(to);
        }
        if cursor <= start || (cursor <= end && !allow_prefix) {
            return Ok(None);
        }
        for id in &ids {
            *state.pins.entry(*id).or_insert(0) += 1;
        }
        Ok(Some((
            RangeLease {
                cache: self.clone(),
                ids,
            },
            cursor.min(end + 1) - 1,
        )))
    }
}

async fn stored_response(
    cache: Arc<DiskCache>,
    resource: Resource,
    headers: &super::HeaderMap,
    allow_open_range_prefix: bool,
) -> Option<super::Response> {
    let (start, requested_end, partial, open_ended) = match wanted_range(headers, resource.total_bytes) {
        WantedRange::Valid {
            start,
            end,
            partial,
            open_ended,
        } => (start, end, partial, open_ended),
        WantedRange::Unsatisfiable => {
            return super::Response::builder()
                .status(super::StatusCode::RANGE_NOT_SATISFIABLE)
                .header(
                    super::header::CONTENT_RANGE,
                    format!("bytes */{}", resource.total_bytes),
                )
                .header(super::header::ACCEPT_RANGES, "bytes")
                        .header(
                    super::header::ACCESS_CONTROL_EXPOSE_HEADERS,
                    "Content-Length, Content-Range, Content-Type, Accept-Ranges",
                )
                .header("x-playback-cache", "hit")
                .body(super::Body::empty())
                .ok();
        }
        WantedRange::Unsupported => return None,
    };
    let owner = cache.clone();
    let r = resource.clone();
    let (lease, end) = tokio::task::spawn_blocking(move || {
        owner.pin_range(&r, start, requested_end, allow_open_range_prefix && partial && open_ended)
    })
    .await
    .ok()?
    .ok()??;
    let (tx, rx) = tokio::sync::mpsc::channel::<Result<Bytes, std::io::Error>>(2);
    let content_type = resource.content_type.clone();
    let total = resource.total_bytes;
    tokio::spawn(async move {
        let mut offset = start;
        while offset <= end {
            let owner = cache.clone();
            let r = resource.clone();
            let block = tokio::task::spawn_blocking(move || owner.read_block(&r, offset))
                .await
                .ok()
                .and_then(Result::ok)
                .flatten();
            let Some(block) = block else {
                let _ = tx
                    .send(Err(std::io::Error::other(
                        "媒体缓存校验失败，请重试网络播放",
                    )))
                    .await;
                return;
            };
            let from = (offset - block.start) as usize;
            let length = (block.bytes.len() - from).min((end - offset + 1) as usize);
            if length == 0 {
                return;
            }
            // Ownership keeps the file pin until the actual HTTP body drops this Bytes.
            let bytes = Bytes::from_owner(block).slice(from..from + length);
            if tx.send(Ok(bytes)).await.is_err() {
                return;
            }
            offset += length as u64;
        }
    });
    let mut response = super::Response::builder()
        .status(if partial {
            super::StatusCode::PARTIAL_CONTENT
        } else {
            super::StatusCode::OK
        })
        .header(super::header::CONTENT_TYPE, content_type)
        .header(super::header::CONTENT_LENGTH, (end - start + 1).to_string())
        .header(super::header::ACCEPT_RANGES, "bytes")
        .header(
            super::header::ACCESS_CONTROL_EXPOSE_HEADERS,
            "Content-Length, Content-Range, Content-Type, Accept-Ranges",
        )
        .header(
            "x-playback-cache",
            if end == requested_end {
                "hit"
            } else {
                "cached-range"
            },
        );
    if partial {
        response = response.header(
            super::header::CONTENT_RANGE,
            format!("bytes {start}-{end}/{total}"),
        );
    }
    response
        .body(super::Body::from_stream(CachedBody { rx, _lease: lease }))
        .ok()
}

pub(super) async fn cached_response(
    session: Arc<CacheSession>,
    _proxy: Arc<super::StreamProxy>,
    _token: &str,
    url: &str,
    headers: &[(String, String)],
    request: &super::HeaderMap,
) -> Option<super::Response> {
    if session.is_kind("range_file") {
        let cache = session.cache.clone();
        let content = session.content.clone();
        let url = url.to_string();
        let headers = headers.to_vec();
        let resource = tokio::task::spawn_blocking(move || cache.lookup(&content, &url, &headers))
            .await
            .ok()?
            .ok()??;
        if resource.kind != "range" || !resource.strong {
            return None;
        }
        // A short cached 206 forces the player to reconnect at the cache boundary.
        // Keep an incomplete WebDAV range in one upstream request to avoid that extra round trip.
        let allow_partial_prefix = session.range_gateway != Some(RangeGateway::WebDav);
        return stored_response(session.cache.clone(), resource, request, allow_partial_prefix).await;
    }
    if !session.is_kind("vod_hls") {
        return None;
    }
    const SESSION_PLAYLIST_TTL: std::time::Duration = std::time::Duration::from_secs(30);
    if let Some(rewritten) = {
        let now = std::time::Instant::now();
        let mut playlists = session
            .session_playlists
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let key = canonical_url(url);
        match playlists.get(&key) {
            Some((body, ts)) if now.saturating_duration_since(*ts) <= SESSION_PLAYLIST_TTL => {
                Some(body.clone())
            }
            Some(_) => {
                playlists.remove(&key);
                None
            }
            None => None,
        }
    } {
        return super::Response::builder()
            .status(super::StatusCode::OK)
            .header(super::header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                .header(
                super::header::ACCESS_CONTROL_EXPOSE_HEADERS,
                "Content-Length, Content-Range, Content-Type, Accept-Ranges",
            )
            .header("x-playback-cache", "hit")
            .body(super::Body::from(rewritten))
            .ok();
    }
    let allowed = session
        .allowed
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .get(&canonical_url(url))
        .cloned()?;
    let expected_kind = allowed.kind.as_str();
    let allow_locator_fallback = allowed.locator_unique;
    let cache = session.cache.clone();
    let content = session.content.clone();
    let url = url.to_string();
    let headers = headers.to_vec();
    let resource = tokio::task::spawn_blocking(move || -> CacheResult<Option<Resource>> {
        if let Some(exact) = cache.lookup(&content, &url, &headers)? {
            if exact.kind == expected_kind && exact.complete {
                return Ok(Some(exact));
            }
        }
        if !allow_locator_fallback {
            return Ok(None);
        }
        cache.lookup_complete_by_locator(&content, &url, &headers, expected_kind)
    })
    .await
    .ok()?
    .ok()??;
    stored_response(session.cache.clone(), resource, request, false).await
}

pub(super) async fn offline_playlist(
    session: Arc<CacheSession>,
    proxy: Arc<super::StreamProxy>,
    token: &str,
    url: &str,
    headers: &[(String, String)],
) -> Option<super::Response> {
    if !session.is_kind("vod_hls") {
        return None;
    }
    let cache = session.cache.clone();
    let content = session.content.clone();
    let url = url.to_string();
    let headers = headers.to_vec();
    let resource = tokio::task::spawn_blocking(move || -> CacheResult<Option<Resource>> {
        if let Some(resource) = cache.lookup(&content, &url, &headers)? {
            return Ok(Some(resource));
        }
        let root_key = DiskCache::url_key(&content, &url, &headers);
        let mut verified_resources = HashMap::new();
        let mut verified_epoch = None;
        let cancel = AtomicBool::new(false);
        Ok(complete_route(
            &cache,
            &content,
            &root_key,
            "vod_hls",
            &mut verified_resources,
            &mut verified_epoch,
            &cancel,
        )?
        .and_then(|route| route.resources.get(&route.root_alias).cloned()))
    })
    .await
    .ok()?
    .ok()??;
    if resource.kind != "manifest"
        || !resource.complete
        || resource.total_bytes > BLOCK_BYTES as u64
    {
        return None;
    }
    let cache = session.cache.clone();
    let block = tokio::task::spawn_blocking(move || cache.read_block(&resource, 0))
        .await
        .ok()?
        .ok()??;
    let saved: SavedLeaf = serde_json::from_slice(&block.bytes).ok()?;
    let mut output = String::new();
    let mut permitted_ids = HashSet::new();
    for line in saved.lines {
        match line {
            SavedLine::Tag(tag) => {
                if safe_tag(&tag).as_deref() != Some(tag.as_str()) {
                    return None;
                }
                output.push_str(&tag);
            }
            SavedLine::Segment(id) | SavedLine::Init(id) if !valid_hash(&id) => return None,
            SavedLine::Segment(id) => {
                permitted_ids.insert(id.clone());
                output.push_str(&format!("http://127.0.0.1:{}/b/{token}/{id}", proxy.port()))
            }
            SavedLine::Init(id) => {
                permitted_ids.insert(id.clone());
                output.push_str(&format!(
                    "#EXT-X-MAP:URI=\"http://127.0.0.1:{}/b/{token}/{id}\"",
                    proxy.port()
                ));
            }
            SavedLine::Key { id, iv } => {
                if !valid_hash(&id) || iv.as_deref().is_some_and(|raw| !valid_aes_iv(raw)) {
                    return None;
                }
                permitted_ids.insert(id.clone());
                output.push_str(&format!(
                    "#EXT-X-KEY:METHOD=AES-128,URI=\"http://127.0.0.1:{}/b/{token}/{id}\"",
                    proxy.port()
                ));
                if let Some(iv) = iv {
                    output.push_str(&format!(",IV={iv}"));
                }
            }
        }
        output.push('\n');
    }
    *session
        .permitted_ids
        .lock()
        .unwrap_or_else(|e| e.into_inner()) = permitted_ids;
    super::Response::builder()
        .status(super::StatusCode::OK)
        .header(super::header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
        .header("x-playback-cache", "offline-leaf")
        .body(super::Body::from(output))
        .ok()
}

pub(super) async fn handle_cached_media(
    super::State(proxy): super::State<Arc<super::StreamProxy>>,
    super::Path(params): super::Path<HashMap<String, String>>,
    headers: super::HeaderMap,
) -> super::Response {
    use axum::response::IntoResponse;
    let token = params.get("token").map(String::as_str).unwrap_or("");
    let id = params.get("resource").cloned().unwrap_or_default();
    if !valid_hash(&id) || !cacheable_request(&headers) {
        return (super::StatusCode::BAD_REQUEST, "缓存请求格式不适用").into_response();
    }
    let cache_only = proxy
        .cache_only
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .sessions
        .get(token)
        .cloned();
    if let Some(route) = cache_only {
        if !route.cache.current_epoch(route.epoch) {
            return (super::StatusCode::NOT_FOUND, "播放缓存会话已失效").into_response();
        }
        let Some(resource) = route.resources.get(&id).cloned() else {
            return (super::StatusCode::NOT_FOUND, "当前播放未包含此资源").into_response();
        };
        if id == route.root_alias && route.kind == "vod_hls" {
            let cache = route.cache.clone();
            let current = resource.clone();
            let valid = tokio::task::spawn_blocking(move || cache.verify_full(&current))
                .await
                .ok()
                .and_then(Result::ok)
                .flatten();
            if valid.is_none() {
                return (super::StatusCode::BAD_GATEWAY, "缓存清单不完整").into_response();
            }
            let Some(output) = route.leaf.as_ref().and_then(|leaf| {
                render_leaf(
                    leaf,
                    &format!("http://127.0.0.1:{}/b/{token}/", proxy.port()),
                )
            }) else {
                return (super::StatusCode::BAD_GATEWAY, "缓存清单无效").into_response();
            };
            return super::Response::builder()
                .status(super::StatusCode::OK)
                .header(super::header::CONTENT_TYPE, "application/vnd.apple.mpegurl")
                .header(super::header::CONTENT_LENGTH, output.len().to_string())
                .header("x-playback-cache", "offline-leaf")
                        .body(super::Body::from(output))
                .unwrap();
        }
        if let Some(response) = stored_response(route.cache.clone(), resource, &headers, false).await {
            return response;
        }
        return (super::StatusCode::BAD_GATEWAY, "当前资源不在完整缓存中").into_response();
    }
    let Some(session) = session(&proxy, token) else {
        return (super::StatusCode::NOT_FOUND, "播放缓存会话已失效").into_response();
    };
    if !session.is_kind("vod_hls")
        || !session
            .permitted_ids
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains(&id)
    {
        return (super::StatusCode::NOT_FOUND, "当前播放清单未包含此缓存分片").into_response();
    }
    let cache = session.cache.clone();
    let content = session.content.clone();
    let resource = tokio::task::spawn_blocking(move || cache.lookup_alias(&content, id))
        .await
        .ok()
        .and_then(Result::ok)
        .flatten();
    if let Some(resource) = resource
        .filter(|resource| matches!(resource.kind.as_str(), "segment" | "key") && resource.complete)
    {
        if let Some(response) = stored_response(session.cache.clone(), resource, &headers, false).await {
            return response;
        }
    }
    (
        super::StatusCode::BAD_GATEWAY,
        "当前分片不在可用缓存中，请恢复网络后重试",
    )
        .into_response()
}

#[cfg(test)]
mod bitrate_tests {
    use super::*;

    #[test]
    fn bitrate_requires_an_hls_decimal_integer() {
        for value in ["0", "377", "000377", "18446744073709551615"] {
            let tag = format!("#EXT-X-BITRATE:{value}");
            assert_eq!(safe_tag(&tag).as_deref(), Some(tag.as_str()));
        }
        for value in [
            "",
            "-1",
            "+1",
            "1.5",
            " 377",
            "377 ",
            "18446744073709551616",
            "000000000000000000000",
            "377,URI=\"seg.ts\"",
        ] {
            assert!(safe_tag(&format!("#EXT-X-BITRATE:{value}")).is_none(), "{value}");
        }
    }

    #[test]
    fn bitrate_round_trips_only_in_supported_vod_leaves() {
        let root = std::env::temp_dir().join(format!("sourin-bitrate-{}", super::super::new_token()));
        fs::create_dir(&root).unwrap();
        let url = "https://example.org/v2/prog_index.m3u8";
        let base = "http://127.0.0.1:1234/p/test/";
        let session = CacheSession::new(
            DiskCache::open(&root).unwrap(),
            "bitrate".into(),
            "vod_hls".into(),
            url.into(),
            None,
            false,
        );
        let parse = |text: &str| {
            let rewritten = super::super::rewrite_playlist(text, url, base);
            parse_leaf_template(&session.content, text, &rewritten, base, &[])
                .map(|parsed| apply_parsed_leaf_to_session(&session, parsed, false))
        };
        let vod = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\n#EXT-X-BITRATE:377\nseg.ts\n#EXT-X-ENDLIST\n";
        let saved = parse(vod).unwrap();
        let rendered = render_leaf(&saved, base).unwrap();
        assert!(rendered.lines().any(|line| line == "#EXT-X-BITRATE:377"));
        assert!(parse(vod.trim_end_matches("#EXT-X-ENDLIST\n")).is_none());
        let sample_iv = format!("0x{:032x}", 0x1234_u128);
        let aes_vod = vod.replace(
            "seg.ts",
            &format!("#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\",IV={sample_iv}\nseg.ts"),
        );
        let aes_saved = parse(&aes_vod).unwrap();
        let aes_rendered = render_leaf(&aes_saved, base).unwrap();
        assert!(aes_rendered.lines().any(|line| {
            line.starts_with("#EXT-X-KEY:METHOD=AES-128,URI=\"http://127.0.0.1:1234/p/test/")
                && line.ends_with(&format!(",IV={sample_iv}"))
        }));
        for tag in [
            "#EXT-X-BYTERANGE:1024@0",
            "#EXT-X-KEY:METHOD=SAMPLE-AES,URI=\"key.bin\"",
            "#EXT-X-KEY:METHOD=SAMPLE-AES-CTR,URI=\"key.bin\"",
            "#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\",KEYFORMAT=\"com.apple.streamingkeydelivery\"",
            "#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\",IV=0x1234",
            "#EXT-X-SESSION-KEY:METHOD=AES-128,URI=\"key.bin\"",
            "#EXT-X-BITRATE:377.5",
            "#EXT-X-BITRATE-UNKNOWN:377",
        ] {
            assert!(parse(&vod.replace("seg.ts", &format!("{tag}\nseg.ts"))).is_none(), "{tag}");
        }
        drop(session);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn sharded_block_storage_compat_with_legacy_flat_and_wal_pragmas() {
        let root = std::env::temp_dir().join(format!("sourin-p05-shard-{}", super::super::new_token()));
        fs::create_dir_all(&root).unwrap();
        let cache = DiskCache::open(&root).unwrap();
        let identity = CacheIdentity {
            source_id: "src".into(),
            content_id: "cid".into(),
            episode_id: "ep1".into(),
            line_id: "l1".into(),
            variant_id: String::new(),
        };
        let ck = cache.register_content(&identity, "Title", "Ep1").unwrap();
        let res = cache
            .prepare_response_resource(
                &ck,
                "https://media.invalid/seg0.ts",
                "https://media.invalid/seg0.ts",
                &[],
                "segment",
                "video/mp2t",
                8,
                "\"e1\"",
                true,
                None,
                None,
            )
            .unwrap();
        assert!(cache.store_block(&res, 0, b"12345678").unwrap());
        cache.finish_resource(&res).unwrap();

        // 验证 SQLite PRAGMA 配置
        {
            let st = cache.state.lock().unwrap();
            let jm: String = st
                .db
                .query_row("PRAGMA journal_mode", [], |r| r.get(0))
                .unwrap();
            assert_eq!(jm.to_ascii_lowercase(), "wal");
            let sync_mode: i64 = st
                .db
                .query_row("PRAGMA synchronous", [], |r| r.get(0))
                .unwrap();
            assert_eq!(sync_mode, 1, "synchronous=NORMAL");
            let max_pages: i64 = st
                .db
                .query_row("PRAGMA max_page_count", [], |r| r.get(0))
                .unwrap();
            assert_eq!(max_pages, 65536);
            let auto_vac: i64 = st
                .db
                .query_row("PRAGMA auto_vacuum", [], |r| r.get(0))
                .unwrap();
            assert_eq!(auto_vac, 2);
        }

        // 确认新块落盘到二级分桶 blocks/<ab>/<hash>.blob
        let block_name: String = cache
            .state
            .lock()
            .unwrap()
            .db
            .query_row("SELECT name FROM blocks LIMIT 1", [], |r| r.get(0))
            .unwrap();
        let bucket = &block_name[..2];
        let sharded_path = root.join(ROOT_NAME).join("blocks").join(bucket).join(&block_name);
        let legacy_path = root.join(ROOT_NAME).join("blocks").join(&block_name);
        assert!(sharded_path.is_file(), "new block must be stored in blocks/<ab>/<hash>.blob");
        assert!(!legacy_path.exists());

        // 模拟旧扁平布局：把分桶文件移回 blocks/<hash>.blob，同时放一个孤立的崩溃残留 flight-*.part
        fs::rename(&sharded_path, &legacy_path).unwrap();
        let orphan_flight = root
            .join(ROOT_NAME)
            .join("blocks")
            .join(format!("flight-{}.part", "b".repeat(64)));
        fs::write(&orphan_flight, b"stale-spill").unwrap();
        drop(cache);

        // 重开后应兼容读取旧扁平块并清理孤立 flight-*.part
        let reopened = DiskCache::open(&root).unwrap();
        assert!(!orphan_flight.exists(), "recover must clean orphan flight-*.part");
        let found = reopened
            .lookup(&ck, "https://media.invalid/seg0.ts", &[])
            .unwrap()
            .unwrap();
        assert!(found.complete);
        let lease = reopened.read_block(&found, 0).unwrap().unwrap();
        assert_eq!(lease.bytes.as_ref(), b"12345678");
        drop(lease);
        reopened.clear(None).unwrap();
        assert!(!legacy_path.exists(), "clear must also remove legacy flat blobs");
        drop(reopened);
        fs::remove_dir_all(root).unwrap();
    }

    #[tokio::test]
    async fn background_prefetch_spills_without_retaining_chunks_and_midflight_foreground_reads_all() {
        let root = std::env::temp_dir().join(format!("sourin-p05-spill-{}", super::super::new_token()));
        fs::create_dir_all(&root).unwrap();
        let cache = DiskCache::open(&root).unwrap();
        let identity = CacheIdentity {
            source_id: "src".into(),
            content_id: "spill-cid".into(),
            episode_id: "ep1".into(),
            line_id: "l1".into(),
            variant_id: String::new(),
        };
        let content_key = cache.register_content(&identity, "SpillTitle", "Ep1").unwrap();
        let session = CacheSession::new(
            cache.clone(),
            content_key,
            "vod_hls".into(),
            "https://media.invalid/index.m3u8".into(),
            None,
            false,
        );
        let payload: Vec<u8> = (0..(128 * 1024 + 37)).map(|i| (i % 251) as u8).collect();
        let total_len = payload.len() as u64;
        let meta = FlightMeta {
            content_type: "video/mp2t".into(),
            total_len,
            accept_ranges: true,
            strong_etag: Some("\"etag-spill\"".into()),
        };
        let resource = cache
            .prepare_response_resource(
                &session.content,
                "https://media.invalid/seg1.ts",
                "https://media.invalid/seg1.ts",
                &[],
                "segment",
                &meta.content_type,
                total_len,
                "\"etag-spill\"",
                true,
                None,
                None,
            )
            .unwrap();

        let flight = SegmentFlight::new(false);
        {
            let mut st = flight.state.lock().unwrap();
            st.phase = FlightPhase::Streaming(meta.clone());
        }
        flight.notify_all();

        let mut writer = SegmentWriter::new(session.clone(), flight.clone(), meta.clone(), Some(resource));
        // 先以纯后台身份写入前半段（foreground_readers == 0）
        let mid = 70_000usize;
        assert!(writer.push(Bytes::copy_from_slice(&payload[..32_000])).await);
        assert!(writer.push(Bytes::copy_from_slice(&payload[32_000..mid])).await);

        let spill_path = {
            let st = flight.state.lock().unwrap();
            assert!(
                st.chunks.is_empty(),
                "background prefetch must not accumulate chunks in heap memory"
            );
            assert_eq!(st.spilled_len, mid as u64);
            st.spill.as_ref().expect("spill file must be active").path.clone()
        };
        assert!(spill_path.is_file());

        // 中途前台读者加入挂载同一个 flight，并发读取前半段 spill + 后半段陆续写入
        let fg_guard = {
            let mut st = flight.state.lock().unwrap();
            st.foreground_readers += 1;
            ForegroundReaderGuard { flight: flight.clone() }
        };
        let resp = build_flight_response(flight.clone(), fg_guard, &meta, false);
        let reader = tokio::spawn(async move {
            axum::body::to_bytes(resp.into_body(), (total_len as usize) + 1024)
                .await
                .unwrap()
                .to_vec()
        });

        // 写完后半段并提交
        assert!(writer.push(Bytes::copy_from_slice(&payload[mid..])).await);
        assert!(writer.finish().await);
        assert!(
            flight.state.lock().unwrap().chunks.is_empty(),
            "spill flight keeps chunks empty throughout"
        );

        let received = reader.await.unwrap();
        assert_eq!(received, payload);

        // 释放 flight 后，临时 spill 文件应由后台异步清理线程删除
        drop(flight);
        drop(session);
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
        while spill_path.exists() {
            assert!(tokio::time::Instant::now() < deadline, "spill file should be cleaned up");
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        drop(cache);
        let _ = fs::remove_dir_all(root);
    }

    #[tokio::test]
    async fn tokio_drop_offloads_range_lease_and_pending_capture_cleanup() {
        let root = std::env::temp_dir().join(format!("sourin-p05-drop-{}", super::super::new_token()));
        fs::create_dir_all(&root).unwrap();
        let cache = DiskCache::open(&root).unwrap();
        let identity = CacheIdentity {
            source_id: "src".into(),
            content_id: "cid".into(),
            episode_id: "ep2".into(),
            line_id: "l1".into(),
            variant_id: String::new(),
        };
        let ck = cache.register_content(&identity, "DropTest", "Ep2").unwrap();
        // 1. PendingCapture 未 finish 直接在 Tokio 线程 drop，应异步 abandon 清理弱资源块
        let weak_res = cache
            .prepare_response_resource(
                &ck,
                "https://media.invalid/weak.ts",
                "https://media.invalid/weak.ts",
                &[],
                "segment",
                "video/mp2t",
                16,
                "",
                false,
                None,
                None,
            )
            .unwrap();
        assert!(cache.store_block(&weak_res, 0, b"12345678").unwrap());
        assert_eq!(cache.snapshot().unwrap()["used_bytes"], 8);
        {
            let _pending = PendingCapture {
                cache: cache.clone(),
                resource: weak_res.clone(),
                finished: false,
            };
        }
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
        while cache.snapshot().unwrap()["used_bytes"] != 0 {
            assert!(tokio::time::Instant::now() < deadline, "PendingCapture drop must abandon asynchronously");
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }

        // 2. RangeLease 与 BlockLease 在 Tokio 线程 drop，应异步释放 pin
        let strong_res = cache
            .prepare_response_resource(
                &ck,
                "https://media.invalid/strong.ts",
                "https://media.invalid/strong.ts",
                &[],
                "segment",
                "video/mp2t",
                8,
                "\"s1\"",
                true,
                None,
                None,
            )
            .unwrap();
        assert!(cache.store_block(&strong_res, 0, b"abcdefgh").unwrap());
        cache.finish_resource(&strong_res).unwrap();
        let (range_lease, _) = cache.pin_range(&strong_res, 0, 7, false).unwrap().unwrap();
        let block_lease = cache.read_block(&strong_res, 0).unwrap().unwrap();
        assert_eq!(cache.snapshot().unwrap()["pinned_blocks"], 1);
        drop(range_lease);
        drop(block_lease);
        let deadline2 = tokio::time::Instant::now() + std::time::Duration::from_secs(2);
        while cache.snapshot().unwrap()["pinned_blocks"] != 0 {
            assert!(tokio::time::Instant::now() < deadline2, "RangeLease/BlockLease drop must release pins asynchronously");
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        drop(cache);
        let _ = fs::remove_dir_all(root);
    }
}
