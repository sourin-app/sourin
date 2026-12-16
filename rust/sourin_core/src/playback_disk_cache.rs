//! Persistent playback-only blocks. Explicit data roots; never user downloads.
//! The HTTP transport and playlist rewriting remain owned by streamproxy.
use bytes::Bytes;
use ring::digest::{Context, SHA256};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

pub const DEFAULT_LIMIT_BYTES: u64 = 5 * 1024 * 1024 * 1024;
pub const BLOCK_BYTES: usize = 1024 * 1024;
/// Bounds SQLite plus rollback-journal overhead inside the total cache limit.
pub const METADATA_RESERVE_BYTES: u64 = 20 * 1024 * 1024;
const MAX_LIMIT_BYTES: u64 = 1024 * 1024 * 1024 * 1024;
const ROOT_NAME: &str = "playback-cache-v1";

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
        let mut state = self.cache.state.lock().unwrap_or_else(|e| e.into_inner());
        self.cache.release_pin_locked(&mut state, self.id);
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
        db.busy_timeout(std::time::Duration::from_millis(50))
            .map_err(error)?;
        // A retained exclusive SQLite connection prevents two processes from
        // sharing an index while their in-memory read/write pins are independent.
        db.execute_batch("PRAGMA journal_mode=DELETE; PRAGMA synchronous=FULL;
            PRAGMA locking_mode=EXCLUSIVE; PRAGMA page_size=4096; PRAGMA max_page_count=2048;
            CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value INTEGER NOT NULL);
            INSERT OR IGNORE INTO settings VALUES ('enabled',1);
            INSERT OR IGNORE INTO settings VALUES ('limit_bytes',5368709120);
            CREATE TABLE IF NOT EXISTS content (
                key TEXT PRIMARY KEY, title TEXT NOT NULL, episode_title TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS resources (
                key TEXT PRIMARY KEY, content_key TEXT NOT NULL, kind TEXT NOT NULL,
                content_type TEXT NOT NULL, total_bytes INTEGER NOT NULL,
                validator TEXT NOT NULL, effective_locator TEXT NOT NULL, strong INTEGER NOT NULL, complete INTEGER NOT NULL,
                start_ms INTEGER, end_ms INTEGER);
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
            CREATE INDEX IF NOT EXISTS blocks_by_resource ON blocks(resource_key,start);") .map_err(error)?;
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
        let mut retained = HashSet::new();
        for (id, name, bytes) in rows {
            let safe = name.strip_suffix(".blob").is_some_and(valid_hash);
            let path = self.root.join("blocks").join(&name);
            let valid = safe
                && bytes > 0
                && bytes <= BLOCK_BYTES as u64
                && plain(&path, false).is_ok()
                && fs::metadata(&path)
                    .map(|m| m.len() == bytes)
                    .unwrap_or(false);
            if valid {
                retained.insert(name);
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
        // Only our own strict-name blobs/parts are cleaned, never adjacent data.
        for item in fs::read_dir(self.root.join("blocks")).map_err(error)? {
            let item = item.map_err(error)?;
            let name = item.file_name().to_string_lossy().into_owned();
            let ours = name
                .strip_suffix(".blob")
                .or_else(|| name.strip_suffix(".part"))
                .is_some_and(valid_hash);
            if ours && !retained.contains(&name) && plain(&item.path(), false).is_ok() {
                let _ = fs::remove_file(item.path());
            }
        }
        self.evict_locked(&mut state, 0)?;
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

    fn remove_locked(&self, state: &mut State, id: i64, name: &str) -> CacheResult<u64> {
        if state.pins.contains_key(&id) {
            return Ok(0);
        }
        if !name.strip_suffix(".blob").is_some_and(valid_hash) {
            return Err("视频播放缓存索引无效".into());
        }
        let path = self.root.join("blocks").join(name);
        let bytes = fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
        if path.exists() {
            plain(&path, false)?;
            fs::remove_file(path).map_err(error)?;
        }
        state.db.execute("UPDATE resources SET complete=0 WHERE key=(SELECT resource_key FROM blocks WHERE id=?1)", [id]).map_err(error)?;
        state
            .db
            .execute("DELETE FROM blocks WHERE id=?1", [id])
            .map_err(error)?;
        state.rejected_blocks.remove(&id);
        Ok(bytes)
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
        for (id, name) in rows {
            if state.pins.contains_key(&id) {
                continue;
            }
            self.remove_locked(state, id, &name)?;
            if Self::used(state)?
                .saturating_add(state.reserved)
                .saturating_add(required)
                <= state.limit.saturating_sub(METADATA_RESERVE_BYTES)
            {
                state.blocked = false;
                return Ok(true);
            }
        }
        state.blocked = true;
        Ok(false)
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
            || !matches!(kind, "range" | "segment" | "manifest")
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
            (key,content_key,kind,content_type,total_bytes,validator,effective_locator,strong,complete,start_ms,end_ms)
            VALUES (?1,?2,?3,?4,?5,?6,?7,?8,0,?9,?10)",
            params![resource_key,content,kind,content_type,total,stored_validator,effective_locator,strong,start_ms,end_ms]).map_err(error)?;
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
        let path = blocks.join(name);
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
        let path = self.root.join("blocks").join(name);
        match fs::symlink_metadata(&path) {
            Ok(_) => {
                plain(&path, false)?;
                fs::remove_file(&path).map_err(error)?;
            }
            Err(reason) if reason.kind() == std::io::ErrorKind::NotFound => {}
            Err(reason) => return Err(error(reason)),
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
        let pending = self.root.join("blocks").join(&part);
        let final_path = self.root.join("blocks").join(&name);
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

    pub fn read_block(
        self: &Arc<Self>,
        resource: &Resource,
        offset: u64,
    ) -> CacheResult<Option<BlockLease>> {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let row: Option<(i64,u64,u64,String,String)>=state.db.query_row(
            "SELECT id,start,bytes,digest,name FROM blocks WHERE resource_key=?1 AND start<=?2 AND start+bytes>?2 ORDER BY start DESC,id LIMIT 1",
            params![resource.resource_key,offset], |r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?))).optional().map_err(error)?;
        let Some((id, start, len, digest, name)) = row else {
            return Ok(None);
        };
        if !state.enabled && !state.pins.contains_key(&id) {
            return Ok(None);
        }
        if !name.strip_suffix(".blob").is_some_and(valid_hash) {
            return Err("视频播放缓存索引无效".into());
        }
        let path = self.root.join("blocks").join(&name);
        let read = (|| -> CacheResult<Vec<u8>> {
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
        })();
        let bytes = match read {
            Ok(data) => Bytes::from(data),
            Err(_) => {
                state.last_error = Some("部分缓存校验失败，将重新读取网络".into());
                state
                    .db
                    .execute(
                        "UPDATE resources SET complete=0 WHERE key=?1",
                        [&resource.resource_key],
                    )
                    .map_err(error)?;
                if !state.pins.contains_key(&id) {
                    self.remove_locked(&mut state, id, &name)?;
                } else {
                    state.rejected_blocks.insert(id, name);
                }
                return Ok(None);
            }
        };
        *state.pins.entry(id).or_insert(0) += 1;
        Ok(Some(BlockLease {
            cache: self.clone(),
            id,
            start,
            bytes,
        }))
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
        for (id, name) in rows {
            if state.pins.contains_key(&id) {
                skipped += 1;
                continue;
            }
            freed += self.remove_locked(&mut state, id, &name)?;
            deleted += 1;
        }
        Ok(
            json!({"deleted_blocks":deleted,"freed_bytes":freed,"skipped_pinned_blocks":skipped,"reserved_bytes":state.reserved}),
        )
    }

    pub fn snapshot(&self) -> CacheResult<Value> {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        let used = Self::used(&state)?;
        let index_bytes = ["index.sqlite", "index.sqlite-journal"]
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
    root_alias: String,
    kind: String,
    resources: HashMap<String, Resource>,
    leaf: Option<SavedLeaf>,
    epoch: u64,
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

fn complete_route(
    cache: &Arc<DiskCache>,
    content: &str,
    root: &str,
    kind: &str,
) -> CacheResult<Option<CacheOnlySession>> {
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
        if !valid_hash(&alias) {
            continue;
        }
        let Some(resource) = cache.lookup_alias(content, alias.clone())? else {
            continue;
        };
        if (kind == "range_file" && (resource.kind != "range" || !resource.strong))
            || (kind == "vod_hls"
                && (resource.kind != "manifest" || resource.total_bytes > BLOCK_BYTES as u64))
        {
            continue;
        }
        let Some(root_pin) = cache.verify_full(&resource)? else {
            continue;
        };
        let mut pins = vec![root_pin];
        let mut resources = HashMap::new();
        let epoch = resource.epoch;
        resources.insert(alias.clone(), resource.clone());
        let leaf = if kind == "vod_hls" {
            let Some(block) = cache.read_block(&resource, 0)? else {
                continue;
            };
            let saved: SavedLeaf = match serde_json::from_slice(&block.bytes) {
                Ok(saved) => saved,
                Err(_) => continue,
            };
            if saved.lines.len() > 16384
                || !saved
                    .lines
                    .iter()
                    .any(|line| matches!(line, SavedLine::Tag(tag) if tag == "#EXT-X-ENDLIST"))
            {
                continue;
            }
            let mut valid = true;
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
                        if resources.contains_key(id) {
                            continue;
                        }
                        let Some(segment) = cache.lookup_alias(content, id.clone())? else {
                            valid = false;
                            break;
                        };
                        if segment.kind != "segment" || segment.epoch != epoch {
                            valid = false;
                            break;
                        }
                        let Some(pin) = cache.verify_full(&segment)? else {
                            valid = false;
                            break;
                        };
                        pins.push(pin);
                        resources.insert(id.clone(), segment);
                    }
                }
            }
            if !valid || resources.len() < 2 {
                continue;
            }
            Some(saved)
        } else {
            None
        };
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
            root_alias: alias,
            kind: kind.to_string(),
            resources,
            leaf,
            epoch,
        });
        // Candidate verification pins are temporary. HTTP bodies own their own pins.
        drop(pins);
    }
    Ok(selected)
}

async fn reopen_command(
    proxy: &Arc<super::StreamProxy>,
    data_root: &Path,
    args: &Value,
) -> CacheResult<Value> {
    let identity: CacheIdentity =
        serde_json::from_value(args["identity"].clone()).map_err(error)?;
    let identity_key = identity.reopen_identity_key()?;
    let variant_key = args["identity"]
        .get("variant_id")
        .map(|_| key(&["playback-variant-v1", &identity.variant_id]));
    let owner = proxy.clone();
    let root = data_root.to_path_buf();
    let selected = tokio::task::spawn_blocking(move || -> CacheResult<Option<CacheOnlySession>> {
        let cache = cache_for_root(&owner, &root)?;
        if !cache.enabled() {
            return Ok(None);
        }
        let bindings = cache.bindings(&identity_key, variant_key.as_deref())?;
        if bindings.len() > 128 {
            return Ok(None);
        }
        let mut selected = None;
        for (content, root, kind) in bindings {
            if let Some(candidate) = complete_route(&cache, &content, &root, &kind)? {
                if selected.is_some() {
                    return Ok(None);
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

#[derive(Clone, Debug)]
struct AllowedResource {
    start_ms: Option<u64>,
    end_ms: Option<u64>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum RangeGateway {
    WebDav,
    AList,
}

pub(super) struct CacheSession {
    pub(super) cache: Arc<DiskCache>,
    pub(super) range_gateway: Option<RangeGateway>,
    content: String,
    kind: String,
    root_url: String,
    webdav_mkv: bool,
    startup_attempted: std::sync::atomic::AtomicBool,
    allowed: Mutex<HashMap<String, AllowedResource>>,
    permitted_ids: Mutex<HashSet<String>>,
    master_children: Mutex<HashSet<String>>,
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
        Arc::new(Self {
            cache,
            range_gateway,
            content,
            kind,
            root_url: url,
            webdav_mkv,
            startup_attempted: std::sync::atomic::AtomicBool::new(false),
            allowed: Mutex::new(HashMap::new()),
            permitted_ids: Mutex::new(HashSet::new()),
            master_children: Mutex::new(HashSet::new()),
            transfer: Mutex::new((0, None)),
        })
    }

    pub(super) fn claim_webdav_startup(&self, url: &str, response: &reqwest::Response) -> bool {
        self.range_gateway == Some(RangeGateway::WebDav)
            && self.kind == "range_file"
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
        && s.kind == "range_file" && canonical_url(url) == canonical_url(&s.root_url)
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
        .filter(|s| s.range_gateway == Some(RangeGateway::WebDav) && s.kind == "range_file") else {
        return unavailable;
    };
    let progress = session.transfer.lock().unwrap_or_else(|e| e.into_inner());
    json!({"available":true,"handle":handle,"bytes":progress.0,
        "idle_ms":progress.1.map(|at| at.elapsed().as_millis().min(u64::MAX as u128) as u64)})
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
        "progress" => &["handle"],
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
        let (url, headers, policy, stream_origin) = if proxy.owns_url(&original_url) {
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
            (entry.url, entry.headers, entry.hls_query_policy, origin)
        } else {
            (original_url.clone(), headers, None, requested_origin)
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
            .scoped_forward_client(super::ForwardKind::Media, policy.as_ref())
            .is_err()
        {
            return Ok(bypass(&original_url, "原媒体连接策略不可用"));
        }
        let port = match proxy.ensure_started().await {
            Ok(port) => port,
            Err(_) => return Ok(bypass(&original_url, "播放缓存代理暂不可用")),
        };
        let local = proxy.register_at_with_options(&url, headers, port, policy, stream_origin);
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
        entry.playback_cache = Some(CacheSession::new(cache, content, kind, url, range_gateway, webdav_mkv));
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

#[derive(Clone, Serialize, Deserialize)]
struct SavedLeaf {
    /// Static HLS tags and opaque resource hashes only. No source URLs or headers.
    lines: Vec<SavedLine>,
}
#[derive(Clone, Serialize, Deserialize)]
enum SavedLine {
    Tag(String),
    Segment(String),
    Init(String),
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

fn wanted_range(headers: &super::HeaderMap, total: u64) -> Option<(u64, u64, bool, bool)> {
    if total == 0 {
        return None;
    }
    let Some(value) = headers.get(super::header::RANGE) else {
        return Some((0, total - 1, false, false));
    };
    let value = value.to_str().ok()?.strip_prefix("bytes=")?;
    if value.contains(',') {
        return None;
    }
    let (a, b) = value.split_once('-')?;
    if a.is_empty() {
        let count = b.parse::<u64>().ok()?;
        return (count > 0).then_some((total.saturating_sub(count), total - 1, true, false));
    }
    let start = a.parse::<u64>().ok()?;
    if start >= total {
        return None;
    }
    let end = if b.is_empty() {
        total - 1
    } else {
        b.parse::<u64>().ok()?.min(total - 1)
    };
    (end >= start).then_some((start, end, true, b.is_empty()))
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
fn leaf_template(
    session: &CacheSession,
    text: &str,
    rewritten: &str,
    local_base: &str,
    headers: &[(String, String)],
) -> Option<SavedLeaf> {
    if !text.trim_start_matches('\u{feff}').starts_with("#EXTM3U")
        || !text.lines().any(|l| l.trim() == "#EXT-X-ENDLIST")
        || text.lines().any(|l| {
            l.contains("BYTERANGE")
                || l.starts_with("#EXT-X-SESSION-KEY:")
                || (l.starts_with("#EXT-X-KEY:") && l.trim() != "#EXT-X-KEY:METHOD=NONE")
        })
    {
        return None;
    }
    let mut lines = Vec::new();
    let mut resources = HashMap::new();
    let mut permitted_ids = HashSet::new();
    let (mut elapsed, mut duration) = (0u64, 0u64);
    for line in rewritten
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
    {
        if let Some(uri) = local_uri(line, local_base) {
            let id = DiskCache::url_key(&session.content, &uri, headers);
            permitted_ids.insert(id.clone());
            if line.starts_with("#EXT-X-MAP:") {
                lines.push(SavedLine::Init(id));
                resources.insert(
                    canonical_url(&uri),
                    AllowedResource {
                        start_ms: None,
                        end_ms: None,
                    },
                );
            } else if !line.starts_with('#') {
                lines.push(SavedLine::Segment(id));
                let end = elapsed.checked_add(duration)?;
                resources.insert(
                    canonical_url(&uri),
                    AllowedResource {
                        start_ms: Some(elapsed),
                        end_ms: Some(end),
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
    if resources.is_empty() {
        return None;
    }
    *session.allowed.lock().unwrap_or_else(|e| e.into_inner()) = resources;
    *session
        .permitted_ids
        .lock()
        .unwrap_or_else(|e| e.into_inner()) = permitted_ids;
    Some(SavedLeaf { lines })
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
    if session.kind != "vod_hls" {
        return;
    }
    session
        .allowed
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clear();
    session
        .permitted_ids
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .clear();
    let root_key = DiskCache::url_key(&session.content, &session.root_url, headers);
    let leaf_key = DiskCache::url_key(&session.content, url, headers);
    let is_root = canonical_url(url) == canonical_url(&session.root_url);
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
        session
            .master_children
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clear();
    }
    let Some(saved) = leaf_template(&session, text, rewritten, local_base, headers) else {
        if is_root && cacheable_headers(response) {
            if let Some(children) =
                muxed_master_children(&session, text, rewritten, local_base, headers)
            {
                *session
                    .master_children
                    .lock()
                    .unwrap_or_else(|e| e.into_inner()) = children;
            }
        }
        return;
    };
    let linked_to_root = is_root
        || session
            .master_children
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .contains(&leaf_key);
    let content_type = mime(response);
    if !cacheable_headers(response)
        || !(content_type.contains("mpegurl")
            || content_type.contains("m3u")
            || matches!(
                content_type.as_str(),
                "" | "text/plain" | "application/octet-stream"
            ))
    {
        return;
    }
    let Ok(bytes) = serde_json::to_vec(&saved) else {
        return;
    };
    if bytes.is_empty() || bytes.len() > BLOCK_BYTES {
        return;
    }
    let url = url.to_string();
    let headers = headers.to_vec();
    let _ = tokio::task::spawn_blocking(move || -> CacheResult<()> {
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
        Ok(())
    })
    .await;
}

pub(super) struct ResponseCapture {
    session: Arc<CacheSession>,
    resource: Resource,
    start: u64,
    expected: u64,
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
    if !(content_type.starts_with("video/")
        || content_type.starts_with("audio/")
        || content_type == "application/octet-stream")
    {
        return None;
    }
    let length = response
        .get(reqwest::header::CONTENT_LENGTH)?
        .to_str()
        .ok()?
        .parse::<u64>()
        .ok()?;
    let tag = strong_etag(response);
    let (kind, span) =
        if session.kind == "range_file" && canonical_url(url) == canonical_url(&session.root_url) {
            (
                "range",
                AllowedResource {
                    start_ms: None,
                    end_ms: None,
                },
            )
        } else if session.kind == "vod_hls" {
            (
                "segment",
                session
                    .allowed
                    .lock()
                    .unwrap_or_else(|e| e.into_inner())
                    .get(&canonical_url(url))
                    .cloned()?,
            )
        } else {
            return None;
        };
    let (start, total) = if status == super::StatusCode::PARTIAL_CONTENT {
        let (start, end, total) = strict_content_range(
            response
                .get(reqwest::header::CONTENT_RANGE)?
                .to_str()
                .ok()?,
        )?;
        let (requested_start, requested_end, partial, _) = wanted_range(request, total)?;
        if !partial
            || tag.is_none()
            || start != requested_start
            || end > requested_end
            || end.checked_sub(start)?.checked_add(1)? != length
        {
            return None;
        }
        (start, total)
    } else if status == super::StatusCode::OK && kind == "segment" && length > 0 {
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
        resource,
        start,
        expected: length,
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
            let _ = self.cache.abandon(&self.resource);
        }
    }
}
pub(super) fn tee_response(
    capture: ResponseCapture,
    mut upstream: axum::body::BodyDataStream,
) -> super::Body {
    let (tx, rx) = tokio::sync::mpsc::channel::<Result<Bytes, std::io::Error>>(2);
    tokio::spawn(async move {
        let mut guard = PendingCapture {
            cache: capture.session.cache.clone(),
            resource: capture.resource.clone(),
            finished: false,
        };
        let (mut received, mut block_start) = (0u64, capture.start);
        let mut pending = Vec::with_capacity(BLOCK_BYTES);
        let mut storing = true;
        // Content-Length lets the client finish without polling body EOF. Hold
        // one byte until upstream EOF and this capture's admission attempt have
        // completed, so the next request cannot race an unfinished cache write.
        // Cancellation still drops the capture; network bytes never depend on
        // admission succeeding, only on the bounded write attempt completing.
        let mut final_byte = None;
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
                    if received == capture.expected && !bytes.is_empty() {
                        let last = bytes.len() - 1;
                        if last > 0 && tx.send(Ok(bytes.slice(..last))).await.is_err() {
                            return;
                        }
                        final_byte = Some(bytes.slice(last..));
                    } else if tx.send(Ok(bytes.clone())).await.is_err() {
                        return;
                    }
                    if received > capture.expected {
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
                                    capture.session.cache.clone(),
                                    capture.resource.clone(),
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
                    if received != capture.expected {
                        let _ = tx
                            .send(Err(std::io::Error::other("媒体响应长度不完整")))
                            .await;
                        return;
                    }
                    if storing && !pending.is_empty() {
                        storing = put(
                            capture.session.cache.clone(),
                            capture.resource.clone(),
                            block_start,
                            pending,
                        )
                        .await;
                    }
                    if storing {
                        let cache = capture.session.cache.clone();
                        let resource = capture.resource;
                        guard.finished =
                            tokio::task::spawn_blocking(move || cache.finish_resource(&resource))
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

struct RangeLease {
    cache: Arc<DiskCache>,
    ids: Vec<i64>,
}
impl Drop for RangeLease {
    fn drop(&mut self) {
        let mut state = self.cache.state.lock().unwrap_or_else(|e| e.into_inner());
        for id in &self.ids {
            self.cache.release_pin_locked(&mut state, *id);
        }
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
        for (id, name) in rows {
            self.remove_locked(&mut state, id, &name)?;
        }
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
    let (start, requested_end, partial, open_ended) = wanted_range(headers, resource.total_bytes)?;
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
        .header(super::header::ACCESS_CONTROL_ALLOW_ORIGIN, "*")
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
    if session.kind != "range_file" {
        return None;
    }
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
    stored_response(session.cache.clone(), resource, request, allow_partial_prefix).await
}

pub(super) async fn offline_playlist(
    session: Arc<CacheSession>,
    proxy: Arc<super::StreamProxy>,
    token: &str,
    url: &str,
    headers: &[(String, String)],
) -> Option<super::Response> {
    if session.kind != "vod_hls" {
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
        Ok(complete_route(&cache, &content, &root_key, "vod_hls")?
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
        .header(super::header::ACCESS_CONTROL_ALLOW_ORIGIN, "*")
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
                .header(super::header::ACCESS_CONTROL_ALLOW_ORIGIN, "*")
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
    if session.kind != "vod_hls"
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
    if let Some(resource) =
        resource.filter(|resource| resource.kind == "segment" && resource.complete)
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
            leaf_template(&session, text, &rewritten, base, &[])
        };
        let vod = "#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXTINF:6,\n#EXT-X-BITRATE:377\nseg.ts\n#EXT-X-ENDLIST\n";
        let saved = parse(vod).unwrap();
        let rendered = render_leaf(&saved, base).unwrap();
        assert!(rendered.lines().any(|line| line == "#EXT-X-BITRATE:377"));
        assert!(parse(vod.trim_end_matches("#EXT-X-ENDLIST\n")).is_none());
        for tag in [
            "#EXT-X-BYTERANGE:1024@0",
            "#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\"",
            "#EXT-X-SESSION-KEY:METHOD=AES-128,URI=\"key.bin\"",
            "#EXT-X-BITRATE:377.5",
            "#EXT-X-BITRATE-UNKNOWN:377",
        ] {
            assert!(parse(&vod.replace("seg.ts", &format!("{tag}\nseg.ts"))).is_none(), "{tag}");
        }
        drop(session);
        fs::remove_dir_all(root).unwrap();
    }
}
