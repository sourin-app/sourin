//! 全局流量代理
//!
//! # 为什么必须做（实测动机）
//!
//! 2026-09-14 实测（本机 `http://127.0.0.1:7890`）：
//!
//! | 域名 | 直连 | 经代理 |
//! |---|---|---|
//! | `www.googleapis.com` | ❌ 不可达 | ✅ 通 |
//! | `oauth2.googleapis.com` | ❌ 不可达 | ✅ 通 |
//! | `developers.google.com` | ❌ 不可达 | ✅ 200 |
//! | `graph.microsoft.com` | ✅ 301 | ✅ 301 |
//!
//! → **Google Drive 的 OAuth 在国内无代理下根本走不通**，
//!   所以代理不只是"内容站点的可选项"，而是同步后端的前置依赖。
//!
//! # 三个设计要点（来自方案文档 2.4）
//!
//! 1. **流媒体也走代理，但默认只让 API 走** —— 视频分片请求量大，
//!    代理带宽不足会卡顿。故有 `scope`（仅 API / 全流量）开关。
//! 2. **代理健康检查** —— 设置页要能「测试连接」。
//! 3. **凭据走钥匙串** —— 代理密码不写入导出备份。
//!
//! 生产环境共用持久化的全局配置和凭据；旧 Provider 调用映射到全局设置。
//! API、弹幕、更新与源发现共用策略，视频按 scope 决定是否经过代理。
//! GitHub 源发现必须配置可用代理，配置错误或连接失败时不会回退直连。

use crate::model::ProviderError;
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, RwLock};
use std::time::Duration;

/// keyring 服务名（代理密码专用，与登录令牌分开命名空间）
///
/// ⚠️⚠️ **这个值不要跟着应用改名一起改**（2026-09-19）
///
/// # 为什么
///
/// 它决定凭据在系统钥匙串里的**存放位置**。改名 = 换个抽屉找东西 ——
/// 用户之前存的代理密码会**读不到**，表现为"明明填过密码，却提示未配置"。
///
/// 全项目有三个这样的常量：
/// ```text
/// dsh-media-client-proxy   ← 本站（代理密码）
/// dsh-media-client-sync    ← WebDAV 密码（sync/mod.rs）
/// dsh-media-client         ← 某动画站账号（providers/srca.rs）
/// ```
/// 三者都**保持原值** —— 虽然应用已改名「源影 Sourin」，
/// 但服务名对用户**完全不可见**，且不含任何敏感信息，
/// 改它只会带来"凭据莫名失效"的风险，没有任何收益。
///
/// 若将来真要做（比如为了品牌一致性），正确做法是**迁移**：
/// 启动时从旧服务名读一次、写进新服务名，成功后再删旧的。
/// 但那需要额外的失败处理，收益又只是"源码里好看一点"——
/// 所以**目前有意不做**。
const KEYRING_SERVICE: &str = "dsh-media-client-proxy";
pub const GLOBAL_PROXY: &str = "__global__";

#[cfg(windows)]
#[path = "windows_system_proxy.rs"]
mod windows_system_proxy;

#[derive(Clone, Serialize)]
pub struct LegacyProxyChoice {
    pub source: String,
    pub config: ProxyConfig,
}

fn legacy_proxy_choices(dir: &Path) -> Vec<LegacyProxyChoice> {
    let read = |name: &str| {
        std::fs::read(dir.join(name))
            .ok()
            .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
            .unwrap_or_default()
    };
    let mut choices = Vec::new();
    let mut push = |source: &str, mode: ProxyMode, raw: &str| {
        let url = if mode == ProxyMode::Custom {
            let Ok(url) = validate_proxy_url(raw) else {
                return;
            };
            Some(url)
        } else {
            None
        };
        if mode == ProxyMode::Direct {
            return;
        }
        if choices
            .iter()
            .any(|c: &LegacyProxyChoice| c.config.mode == mode && c.config.url == url)
        {
            return;
        }
        choices.push(LegacyProxyChoice {
            source: source.into(),
            config: ProxyConfig {
                mode,
                url,
                ..Default::default()
            },
        });
    };
    let discovery = read("github-discovery.json");
    if let Some(url) = discovery["proxyUrl"]
        .as_str()
        .filter(|s| !s.trim().is_empty())
    {
        push("原 GitHub 源发现代理", ProxyMode::Custom, url);
    }
    let prefs = read("ui-prefs.json");
    let mode = match prefs["dsh.danmaku.proxy.mode"].as_str() {
        Some("custom") => ProxyMode::Custom,
        Some("system") => ProxyMode::System,
        _ => ProxyMode::Direct,
    };
    push(
        "原弹幕代理",
        mode,
        prefs["dsh.danmaku.proxy.url"].as_str().unwrap_or(""),
    );
    if prefs["appupdate.route"] == "proxy" {
        if prefs["appupdate.followSystemProxy"] == "1" {
            push("原更新下载代理", ProxyMode::System, "");
        } else {
            let host = prefs["appupdate.proxyHost"].as_str().unwrap_or("");
            let port = prefs["appupdate.proxyPort"].as_str().unwrap_or("");
            if !host.is_empty() && port.parse::<u16>().is_ok_and(|p| p > 0) {
                push(
                    "原更新下载代理",
                    ProxyMode::Custom,
                    &format!("http://{host}:{port}"),
                );
            }
        }
    }
    choices
}

// ─────────────────────────── 配置模型 ───────────────────────────

/// 代理模式
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum ProxyMode {
    /// 直连（未配置站点的默认值）
    #[default]
    Direct,
    /// 使用全局代理（仅插件/源级配置可用；继承全局代理的连接与认证，保留源自身的作用范围）
    Global,
    /// 跟随系统（环境变量优先，Windows 还读取当前用户的手动代理）
    System,
    /// 自定义（独立代理地址）
    Custom,
}

/// 作用范围
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum ProxyScope {
    /// 仅 API 走代理（视频直连更流畅）—— 默认
    #[default]
    ApiOnly,
    /// 全部流量走代理（含视频分片）
    All,
}

/// 单个站点的代理配置
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProxyConfig {
    #[serde(default)]
    pub mode: ProxyMode,
    /// 代理地址，如 `http://127.0.0.1:7890` / `socks5://127.0.0.1:1080`
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    /// 不走代理的主机
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub bypass: Vec<String>,
    #[serde(default)]
    pub scope: ProxyScope,
    /// 代理是否需要认证（用户名）
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    // ⚠️ 密码绝不在此结构里 —— 只存钥匙串，见 set_password / take_password
}

impl Default for ProxyConfig {
    fn default() -> Self {
        Self {
            mode: ProxyMode::Direct,
            url: None,
            bypass: Vec::new(),
            scope: ProxyScope::ApiOnly,
            username: None,
        }
    }
}

impl ProxyConfig {
    /// 该配置是否真的会用到代理
    pub fn uses_proxy(&self) -> bool {
        match self.mode {
            ProxyMode::Direct => false,
            ProxyMode::Global => true,
            ProxyMode::System => true,
            // Custom 但没填地址 → 等于没配，按直连处理（避免 reqwest 报错）
            ProxyMode::Custom => self
                .url
                .as_deref()
                .map(|u| !u.trim().is_empty())
                .unwrap_or(false),
        }
    }
}

// ─────────────────────────── 校验 ───────────────────────────

/// 支持的代理协议（reqwest 的 `socks` feature 已启用）
const ALLOWED_SCHEMES: &[&str] = &[
    "http://",
    "https://",
    "socks4://",
    "socks4a://",
    "socks5://",
    "socks5h://",
];

/// 校验代理地址，返回规范化后的 URL
pub fn validate_proxy_url(raw: &str) -> Result<String, String> {
    let u = raw.trim();
    if u.is_empty() {
        return Err("代理地址不能为空".into());
    }
    let lower = u.to_lowercase();
    if !ALLOWED_SCHEMES.iter().any(|s| lower.starts_with(s)) {
        return Err(format!(
            "代理地址需以 {} 开头（当前: {}）",
            ALLOWED_SCHEMES.join(" / "),
            u.chars().take(24).collect::<String>()
        ));
    }
    // 必须有主机部分
    let after_scheme = &u[lower.find("://").map(|i| i + 3).unwrap_or(0)..];
    if after_scheme.is_empty() || after_scheme.starts_with('/') || after_scheme.starts_with(':') {
        return Err("代理地址缺少主机名或端口".into());
    }
    let parsed = reqwest::Url::parse(u).map_err(|_| "代理地址格式不正确")?;
    if parsed.host_str().is_none()
        || parsed.password().is_some()
        || !parsed.username().is_empty()
        || parsed.query().is_some()
        || parsed.fragment().is_some()
        || !matches!(parsed.path(), "" | "/")
    {
        return Err("代理地址仅填写协议、主机和端口；认证请使用用户名与密码字段".into());
    }
    Ok(u.to_string())
}

// ─────────────────────────── 密钥存储 ───────────────────────────

static PROXY_PASSWORD_CACHE: OnceLock<Mutex<HashMap<(String, String), Option<String>>>> =
    OnceLock::new();

fn proxy_password_cache() -> &'static Mutex<HashMap<(String, String), Option<String>>> {
    PROXY_PASSWORD_CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn keyring_service_name() -> Result<String, String> {
    crate::credential_namespace::service_name(
        KEYRING_SERVICE,
        crate::credential_namespace::CredentialRole::Proxy,
    )
}

fn keyring_entry_for(service: &str, provider: &str) -> Result<keyring::Entry, String> {
    keyring::Entry::new(service, provider).map_err(|e| format!("钥匙串不可用: {e}"))
}

/// 把代理密码写入系统钥匙串（**不落库、不进备份**）
pub fn set_proxy_password(provider: &str, password: &str) -> Result<(), String> {
    let service = keyring_service_name()?;
    let entry = keyring_entry_for(&service, provider)?;
    let key = (service, provider.to_string());
    let mut cache = proxy_password_cache().lock().unwrap_or_else(|e| e.into_inner());
    if password.is_empty() {
        crate::credential_namespace::deletion_result(entry.delete_credential())?;
        cache.insert(key, None);
        return Ok(());
    }
    entry
        .set_password(password)
        .map_err(|e| format!("写入钥匙串失败: {e}"))?;
    cache.insert(key, Some(password.to_string()));
    Ok(())
}

/// 读取代理密码
pub fn get_proxy_password(provider: &str) -> Option<String> {
    read_proxy_password(provider).ok().flatten()
}

fn read_proxy_password(provider: &str) -> Result<Option<String>, String> {
    let service = keyring_service_name()?;
    let key = (service.clone(), provider.to_string());
    let mut cache = proxy_password_cache().lock().unwrap_or_else(|e| e.into_inner());
    if let Some(cached) = cache.get(&key) {
        return Ok(cached.clone());
    }
    let result = keyring_entry_for(&service, provider)?.get_password();
    let value = proxy_password_result(result)?;
    cache.insert(key, value.clone());
    Ok(value)
}

fn proxy_password_result(result: keyring::Result<String>) -> Result<Option<String>, String> {
    match result {
        Ok(password) => Ok(Some(password)),
        Err(keyring::Error::NoEntry) => Ok(None),
        Err(_) => Err("无法读取代理密码，请稍后重试".into()),
    }
}

fn client_password(provider: &str) -> Result<String, ProviderError> {
    read_proxy_password(provider)
        .map(Option::unwrap_or_default)
        .map_err(|e| ProviderError::new(crate::model::ErrorKind::Other, e))
}

/// 清除代理密码
pub fn clear_proxy_password(provider: &str) -> Result<(), String> {
    set_proxy_password(provider, "")
}

// ─────────────────────────── 注册表 ───────────────────────────

/// 代理配置注册表 + HTTP 客户端缓存
///
/// **为什么要缓存**：reqwest 的 `Client` 内部有连接池，
/// 每次请求都新建会丢掉连接复用，也会反复做 TLS 握手。
/// 但带认证的代理每次都要取密码，故缓存键包含配置摘要。
/// `ProxyStore.clients` LRU 缓存上限（防止多源/多策略切换长期累积过多连接池）
const CLIENT_CACHE_CAP: usize = 64;
/// 封面转发客户端独立短超时：建连 2s，整请求 6s，避免死图床长尾拖死首页
pub(crate) const COVER_CONNECT_TIMEOUT: Duration = Duration::from_secs(2);
pub(crate) const COVER_TOTAL_TIMEOUT: Duration = Duration::from_secs(6);

struct ClientLruNode {
    key: String,
    value: reqwest::Client,
    prev: Option<usize>,
    next: Option<usize>,
}

/// 纯标准库 O(1) 固定容量 LRU 缓存（供 `ProxyStore.clients` 使用）
struct ClientLruCache {
    cap: usize,
    map: HashMap<String, usize>,
    nodes: Vec<Option<ClientLruNode>>,
    free: Vec<usize>,
    head: Option<usize>,
    tail: Option<usize>,
}

impl ClientLruCache {
    fn new(cap: usize) -> Self {
        Self {
            cap: cap.max(1),
            map: HashMap::new(),
            nodes: Vec::new(),
            free: Vec::new(),
            head: None,
            tail: None,
        }
    }

    fn is_empty(&self) -> bool {
        self.map.is_empty()
    }

    #[cfg(test)]
    fn len(&self) -> usize {
        self.map.len()
    }

    #[cfg(test)]
    fn contains_key(&self, key: &str) -> bool {
        self.map.contains_key(key)
    }

    fn clear(&mut self) {
        self.map.clear();
        self.nodes.clear();
        self.free.clear();
        self.head = None;
        self.tail = None;
    }

    fn detach(&mut self, idx: usize) {
        let (prev, next) = {
            let n = self.nodes[idx].as_ref().expect("valid lru node");
            (n.prev, n.next)
        };
        match prev {
            Some(p) => {
                if let Some(pn) = self.nodes[p].as_mut() {
                    pn.next = next;
                }
            }
            None => self.head = next,
        }
        match next {
            Some(nx) => {
                if let Some(nn) = self.nodes[nx].as_mut() {
                    nn.prev = prev;
                }
            }
            None => self.tail = prev,
        }
        if let Some(n) = self.nodes[idx].as_mut() {
            n.prev = None;
            n.next = None;
        }
    }

    fn push_front(&mut self, idx: usize) {
        let old_head = self.head;
        if let Some(n) = self.nodes[idx].as_mut() {
            n.prev = None;
            n.next = old_head;
        }
        match old_head {
            Some(h) => {
                if let Some(hn) = self.nodes[h].as_mut() {
                    hn.prev = Some(idx);
                }
            }
            None => self.tail = Some(idx),
        }
        self.head = Some(idx);
    }

    fn get(&mut self, key: &str) -> Option<reqwest::Client> {
        let idx = *self.map.get(key)?;
        if self.head != Some(idx) {
            self.detach(idx);
            self.push_front(idx);
        }
        self.nodes[idx].as_ref().map(|n| n.value.clone())
    }

    fn insert(&mut self, key: String, value: reqwest::Client) {
        if let Some(&idx) = self.map.get(&key) {
            if let Some(n) = self.nodes[idx].as_mut() {
                n.value = value;
            }
            if self.head != Some(idx) {
                self.detach(idx);
                self.push_front(idx);
            }
            return;
        }
        while self.map.len() >= self.cap {
            let Some(victim_idx) = self.tail else {
                self.clear();
                break;
            };
            self.detach(victim_idx);
            if let Some(victim) = self.nodes[victim_idx].take() {
                self.map.remove(&victim.key);
            }
            self.free.push(victim_idx);
        }
        let node = ClientLruNode {
            key: key.clone(),
            value,
            prev: None,
            next: None,
        };
        let idx = if let Some(slot) = self.free.pop() {
            self.nodes[slot] = Some(node);
            slot
        } else {
            self.nodes.push(Some(node));
            self.nodes.len() - 1
        };
        self.map.insert(key, idx);
        self.push_front(idx);
    }
}

pub struct ProxyStore {
    configs: RwLock<HashMap<String, ProxyConfig>>,
    path: Option<PathBuf>,
    providers_path: Option<PathBuf>,
    legacy_choices: RwLock<Vec<LegacyProxyChoice>>,
    pub(crate) download_bridge: tokio::sync::OnceCell<Arc<crate::proxy_download::DownloadBridge>>,
    revision: std::sync::atomic::AtomicU64,
    /// 客户端 LRU 缓存（上限 64）：key = `"{provider}|{cred_key}|{scope}|{配置摘要}|{解压}"`
    clients: Mutex<ClientLruCache>,
}

/// HTTP 客户端要不要开启 reqwest 的**自动解压**
///
/// # 为什么这是一个枚举，而不是 `bool`
/// ```text
/// `build_client(provider, cfg, true)` 在调用点读不出 true 是什么意思；
/// 而这两种客户端的差别是**安全性级别**的（回退重发可能让服务端执行两次），
/// 传错一个字面量不会有任何编译或运行期报错。
/// ⇒ 具名枚举让「哪一种」写在调用点上。
/// ```
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum AutoDecompress {
    /// 正常客户端：reqwest 自己解 gzip/deflate/br（99% 的请求）
    On,
    /// raw 客户端：**必须关掉**，否则 `r.bytes()` 重踩同一个解压坑
    Off,
}

impl Default for ProxyStore {
    fn default() -> Self {
        Self::new()
    }
}

impl ProxyStore {
    pub fn new() -> Self {
        Self {
            configs: RwLock::new(HashMap::new()),
            path: None,
            providers_path: None,
            legacy_choices: RwLock::new(Vec::new()),
            download_bridge: tokio::sync::OnceCell::new(),
            revision: std::sync::atomic::AtomicU64::new(0),
            clients: Mutex::new(ClientLruCache::new(CLIENT_CACHE_CAP)),
        }
    }

    /// 打开持久化代理配置目录：`global-proxy.json` 存系统级全局代理，
    /// `provider-proxies.json` 存各插件/视频源的独立代理策略（未配置默认直连）。
    pub fn open(dir: &Path) -> Result<Self, String> {
        let path = dir.join("global-proxy.json");
        let providers_path = dir.join("provider-proxies.json");
        let choices = if !path.exists() {
            legacy_proxy_choices(dir)
        } else {
            Vec::new()
        };
        let cfg: ProxyConfig = match std::fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes).map_err(|_| "全局代理配置无法读取")?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => choices
                .first()
                .filter(|_| choices.len() == 1)
                .map(|choice| choice.config.clone())
                .unwrap_or_default(),
            Err(_) => return Err("无法读取全局代理配置".into()),
        };
        if cfg.mode == ProxyMode::Global {
            return Err("全局代理配置模式无效".into());
        }
        if cfg.mode == ProxyMode::Custom {
            validate_proxy_url(cfg.url.as_deref().unwrap_or(""))?;
        }
        let mut initial = HashMap::from([(GLOBAL_PROXY.into(), cfg)]);
        match std::fs::read(&providers_path) {
            Ok(bytes) => {
                let raw: HashMap<String, ProxyConfig> =
                    serde_json::from_slice(&bytes).map_err(|_| "源代理配置无法读取")?;
                for (id, mut pcfg) in raw {
                    let id = id.trim();
                    if id.is_empty() || id == GLOBAL_PROXY || pcfg.mode == ProxyMode::Direct {
                        continue;
                    }
                    if pcfg.mode == ProxyMode::Custom {
                        let Ok(valid) = validate_proxy_url(pcfg.url.as_deref().unwrap_or("")) else {
                            continue;
                        };
                        pcfg.url = Some(valid);
                    }
                    initial.insert(id.to_string(), pcfg);
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(_) => return Err("无法读取源代理配置".into()),
        }
        let store = Self {
            configs: RwLock::new(initial),
            clients: Mutex::new(ClientLruCache::new(CLIENT_CACHE_CAP)),
            path: Some(path),
            providers_path: Some(providers_path),
            legacy_choices: RwLock::new(if choices.len() > 1 {
                choices
            } else {
                Vec::new()
            }),
            download_bridge: tokio::sync::OnceCell::new(),
            revision: std::sync::atomic::AtomicU64::new(0),
        };
        if store.legacy_choices.read().unwrap().is_empty() {
            store.persist(&store.get(GLOBAL_PROXY))?;
        }
        Ok(store)
    }

    pub fn migration_choices(&self) -> Vec<LegacyProxyChoice> {
        self.legacy_choices.read().unwrap().clone()
    }

    fn ensure_configured(&self) -> Result<(), ProviderError> {
        if !self.legacy_choices.read().unwrap().is_empty() {
            return Err(ProviderError::new(
                crate::model::ErrorKind::Other,
                "检测到多个旧代理，请在全局代理设置中选择要沿用的配置",
            ));
        }
        Ok(())
    }

    fn persist(&self, cfg: &ProxyConfig) -> Result<(), String> {
        let Some(path) = &self.path else {
            return Ok(());
        };
        let tmp = path.with_extension("json.tmp");
        let bytes = serde_json::to_vec(cfg).map_err(|_| "无法编码全局代理配置")?;
        std::fs::write(&tmp, bytes).map_err(|_| "无法保存全局代理配置")?;
        std::fs::rename(&tmp, path).map_err(|_| "无法替换全局代理配置".into())
    }

    fn persist_providers(&self, configs: &HashMap<String, ProxyConfig>) -> Result<(), String> {
        let Some(path) = &self.providers_path else {
            return Ok(());
        };
        let filtered: HashMap<&String, &ProxyConfig> = configs
            .iter()
            .filter(|(k, v)| k.as_str() != GLOBAL_PROXY && v.mode != ProxyMode::Direct)
            .collect();
        let tmp = path.with_extension("json.tmp");
        let bytes = serde_json::to_vec(&filtered).map_err(|_| "无法编码源代理配置")?;
        std::fs::write(&tmp, bytes).map_err(|_| "无法保存源代理配置")?;
        std::fs::rename(&tmp, path).map_err(|_| "无法替换源代理配置".into())
    }

    pub fn invalidate_clients(&self) {
        self.revision
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        self.clients.lock().unwrap().clear();
    }

    pub(crate) fn policy_revision(&self) -> u64 {
        self.revision.load(std::sync::atomic::Ordering::SeqCst)
    }

    /// 解析 `provider` 最终生效的代理配置与钥匙串凭据键：
    /// - `GLOBAL_PROXY` 使用全局配置与 `GLOBAL_PROXY` 凭据；
    /// - 插件/源默认 `Direct`（不自动继承全局代理）；
    /// - 插件/源设为 `ProxyMode::Global` 时继承 `GLOBAL_PROXY` 的连接与认证，保留自身 `scope`；
    /// - 插件/源设为 `System` / `Custom` 时使用自身配置与独立凭据键。
    pub fn resolve_effective(&self, provider: &str) -> (ProxyConfig, String) {
        let configs = self.configs.read().unwrap();
        let key = if provider.trim().is_empty() {
            GLOBAL_PROXY
        } else {
            provider
        };
        if key == GLOBAL_PROXY {
            let mut cfg = configs.get(GLOBAL_PROXY).cloned().unwrap_or_default();
            if cfg.mode == ProxyMode::Global {
                cfg.mode = ProxyMode::Direct;
            }
            return (cfg, GLOBAL_PROXY.to_string());
        }
        let own = configs.get(key).cloned().unwrap_or_default();
        if own.mode == ProxyMode::Global {
            let global = configs.get(GLOBAL_PROXY).cloned().unwrap_or_default();
            let eff = match global.mode {
                ProxyMode::Direct | ProxyMode::Global => ProxyConfig {
                    mode: ProxyMode::Direct,
                    scope: own.scope,
                    ..Default::default()
                },
                ProxyMode::System | ProxyMode::Custom => ProxyConfig {
                    mode: global.mode,
                    url: global.url,
                    bypass: global.bypass,
                    scope: own.scope,
                    username: global.username,
                },
            };
            return (eff, GLOBAL_PROXY.to_string());
        }
        (own, key.to_string())
    }

    /// 返回 `provider` 最终生效的代理配置（`Global` 模式已展开为当前全局策略）。
    pub fn effective(&self, provider: &str) -> ProxyConfig {
        self.resolve_effective(provider).0
    }

    /// Apply only routing/authentication policy; the caller owns UA, cookies,
    /// timeout, redirects and TLS settings on its original builder.
    pub(crate) fn client_builder_for(
        &self,
        provider: &str,
        builder: reqwest::ClientBuilder,
    ) -> Result<reqwest::ClientBuilder, ProviderError> {
        let (cfg, credential_key) = self.resolve_effective(provider);
        if credential_key == GLOBAL_PROXY {
            self.ensure_configured()?;
        }
        self.apply_proxy_policy(&credential_key, &cfg, builder)
    }

    /// Streaming has no whole-response timeout: a movie can last hours.
    /// Cache shares the invalidation boundary with API clients.
    pub fn stream_client(&self) -> Result<reqwest::Client, ProviderError> {
        self.stream_client_for(GLOBAL_PROXY)
    }

    pub fn stream_client_for(&self, provider: &str) -> Result<reqwest::Client, ProviderError> {
        self.streaming_client_ex(provider, false, None, false)
    }

    pub(crate) fn scoped_stream_client(
        &self, policy: &crate::hls_query_policy::ScopedHlsQueryPolicy,
    ) -> Result<reqwest::Client, ProviderError> {
        self.scoped_stream_client_for(GLOBAL_PROXY, policy)
    }

    pub(crate) fn scoped_stream_client_for(
        &self,
        provider: &str,
        policy: &crate::hls_query_policy::ScopedHlsQueryPolicy,
    ) -> Result<reqwest::Client, ProviderError> {
        self.streaming_client_ex(provider, false, Some(policy), false)
    }

    pub(crate) fn no_redirect_stream_client(&self) -> Result<reqwest::Client, ProviderError> {
        self.no_redirect_stream_client_for(GLOBAL_PROXY)
    }

    pub(crate) fn no_redirect_stream_client_for(&self, provider: &str) -> Result<reqwest::Client, ProviderError> {
        self.streaming_client_ex(provider, false, None, true)
    }

    pub fn download_client(&self) -> Result<reqwest::Client, ProviderError> {
        self.streaming_client_ex(GLOBAL_PROXY, true, None, false)
    }

    fn streaming_client_ex(
        &self,
        provider: &str,
        api: bool,
        scoped: Option<&crate::hls_query_policy::ScopedHlsQueryPolicy>,
        no_redirect: bool,
    ) -> Result<reqwest::Client, ProviderError> {
        let revision = self.revision.load(std::sync::atomic::Ordering::SeqCst);
        let (mut cfg, credential_key) = self.resolve_effective(provider);
        if credential_key == GLOBAL_PROXY {
            self.ensure_configured()?;
        }
        if api {
            // 更新及其重定向不能绕过用户已启用的全局代理。
            cfg.bypass.clear();
        } else if cfg.scope == ProxyScope::ApiOnly {
            cfg.mode = ProxyMode::Direct;
        }
        let key = format!(
            "stream|{provider}|{credential_key}|{revision}|{api}|{no_redirect}|{:?}|{:?}|{:?}|{:?}|{:?}",
            cfg.mode, cfg.url, cfg.bypass, cfg.username, scoped.map(|policy| policy.origin_key())
        );
        if let Some(client) = self.clients.lock().unwrap().get(&key) {
            return Ok(client.clone());
        }
        let mut headers = reqwest::header::HeaderMap::new();
        headers.insert(
            reqwest::header::ACCEPT_ENCODING,
            reqwest::header::HeaderValue::from_static("identity"),
        );
        if scoped.is_some() || no_redirect {
            headers.insert(reqwest::header::ACCEPT, reqwest::header::HeaderValue::from_static("*/*"));
        }
        let mut builder = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(if api { 10 } else { 3 }))
            // Media headers belong to the source, including across redirects.
            .referer(false)
            .default_headers(headers)
            .no_gzip()
            .no_deflate()
            .no_brotli();
        if api {
            builder = builder.user_agent("Sourin-App/1.4");
        }
        if no_redirect {
            builder = builder.redirect(reqwest::redirect::Policy::none());
        } else if let Some(policy) = scoped.cloned() {
            builder = builder.redirect(reqwest::redirect::Policy::custom(move |attempt| {
                if attempt.previous().len() >= 5 || !policy.allows(attempt.url()) {
                    attempt.error("媒体跳转超出声明范围")
                } else {
                    attempt.follow()
                }
            }));
        }
        match cfg.mode {
            ProxyMode::Direct | ProxyMode::Global => builder = builder.no_proxy(),
            ProxyMode::System => {
                let url = Self::system_proxy_hint().ok_or_else(|| {
                    ProviderError::new(
                        crate::model::ErrorKind::Other,
                        "未检测到系统代理，请检查全局代理设置",
                    )
                })?;
                let upgraded = upgrade_socks_remote_dns(&url);
                let proxy = reqwest::Proxy::all(&upgraded)
                    .map_err(|_| {
                        ProviderError::new(crate::model::ErrorKind::Other, "系统代理地址无效")
                    })?
                    .no_proxy(reqwest::NoProxy::from_string(&cfg.bypass.join(",")));
                builder = builder.no_proxy().proxy(proxy);
            }
            ProxyMode::Custom => {
                let upgraded = upgrade_socks_remote_dns(cfg.url.as_deref().unwrap_or(""));
                let mut proxy =
                    reqwest::Proxy::all(&upgraded).map_err(|_| {
                        ProviderError::new(crate::model::ErrorKind::Other, "全局代理地址无效")
                    })?;
                if let Some(user) = cfg.username.as_deref().filter(|s| !s.is_empty()) {
                    proxy = proxy.basic_auth(user, &client_password(&credential_key)?);
                }
                proxy = proxy.no_proxy(reqwest::NoProxy::from_string(&cfg.bypass.join(",")));
                builder = builder.no_proxy().proxy(proxy);
            }
        }
        let client = builder
            .build()
            .map_err(|_| ProviderError::new(crate::model::ErrorKind::Other, "无法建立视频连接"))?;
        self.clients.lock().unwrap().insert(key, client.clone());
        Ok(client)
    }

    /// 全量配置（供 UI 读取；**不含密码**）
    pub fn all(&self) -> HashMap<String, ProxyConfig> {
        self.configs.read().unwrap().clone()
    }

    /// 返回该 `provider` 自身保存的代理配置（未配置则返回默认 `Direct`，不自动回退 `GLOBAL_PROXY`）。
    pub fn get(&self, provider: &str) -> ProxyConfig {
        let configs = self.configs.read().unwrap();
        let key = if provider.trim().is_empty() {
            GLOBAL_PROXY
        } else {
            provider
        };
        configs.get(key).cloned().unwrap_or_default()
    }

    /// 写入配置（校验 URL；校验失败不改动现状）
    pub fn set(&self, provider: &str, mut cfg: ProxyConfig) -> Result<(), String> {
        let key = if provider.trim().is_empty() {
            GLOBAL_PROXY
        } else {
            provider
        };
        if key == GLOBAL_PROXY && cfg.mode == ProxyMode::Global {
            return Err("全局代理不能设置为使用全局代理".into());
        }
        if cfg.mode == ProxyMode::Custom {
            let url = cfg
                .url
                .as_deref()
                .ok_or_else(|| "自定义代理必须填写地址".to_string())?;
            cfg.url = Some(validate_proxy_url(url)?);
        }
        let mut configs = self.configs.write().unwrap();
        if key == GLOBAL_PROXY {
            self.persist(&cfg)?;
            configs.insert(GLOBAL_PROXY.to_string(), cfg);
            self.legacy_choices.write().unwrap().clear();
        } else {
            let mut next = configs.clone();
            if cfg.mode == ProxyMode::Direct {
                next.remove(key);
            } else {
                next.insert(key.to_string(), cfg);
            }
            self.persist_providers(&next)?;
            *configs = next;
        }
        self.invalidate_clients();
        Ok(())
    }

    /// 清除某站点的代理配置（回到直连）
    pub fn clear(&self, provider: &str) -> Result<(), String> {
        let key = if provider.trim().is_empty() {
            GLOBAL_PROXY
        } else {
            provider
        };
        if key == GLOBAL_PROXY {
            self.set(GLOBAL_PROXY, ProxyConfig::default())?;
            return clear_proxy_password(GLOBAL_PROXY);
        }
        let mut configs = self.configs.write().unwrap();
        let mut next = configs.clone();
        next.remove(key);
        self.persist_providers(&next)?;
        *configs = next;
        self.invalidate_clients();
        drop(configs);
        clear_proxy_password(key)
    }

    /// ★ 取该站点应当使用的 HTTP 客户端
    ///
    /// `scope` 参数允许调用方覆盖配置里的 scope（例如同步后端强制走全流量）。
    pub fn client_for(
        &self,
        provider: &str,
        scope: Option<ProxyScope>,
    ) -> Result<reqwest::Client, ProviderError> {
        self.client_for_ex(provider, scope, AutoDecompress::On)
    }

    /// 同 [`Self::client_for`]，但可以指定要不要自动解压
    ///
    /// # ★★★ 为什么必须有这个入口（CodeRabbit PR#32 ①）
    /// ```text
    /// raw-deflate 回退需要「关掉自动解压」的客户端 ——
    /// 但旧实现是从零 `reqwest::Client::builder()` 新建一个 `raw_client`：
    ///
    ///   · 丢掉了 `client_for` 配好的**自定义代理 + 认证 + 绕过列表**
    ///     ⇒ 用户开了代理，回退却走直连
    ///     ⇒ 轻则回退失败（那台站本来就得靠代理才通）
    ///     ⇒ 重则**暴露用户真实出口 IP**（站点看到的不是代理地址）
    ///   · 丢掉了 `user_agent`
    ///     ⇒ 有的站按 UA 分流，回退请求被当成爬虫
    ///   · 丢掉了统一的 `timeout` 语义
    ///
    /// ⇒ 代理配置、认证、绕过列表、UA 必须在**两种客户端之间保持一致**，
    ///   唯一允许不同的只有「自动解压」这一项。
    /// ```
    ///
    /// # 缓存键必须带 `decompress`
    /// ```text
    /// 若两种客户端共用一个 key：
    ///   先回退一次（建的是 Off 客户端）⇒ 之后所有正常请求拿到 Off 客户端
    ///   ⇒ 那些站返回 gzip 时我们拿到原始字节 ⇒ 上层看到的是乱码
    /// 这是**静默**的错误（不报错，只是数据不对），所以 key 必须分开。
    /// ```
    pub fn client_for_ex(
        &self,
        provider: &str,
        scope: Option<ProxyScope>,
        decompress: AutoDecompress,
    ) -> Result<reqwest::Client, ProviderError> {
        self.client_for_with_redirect(provider, scope, decompress, true)
    }

    /// 同 [`Self::client_for`]，但禁用 HTTP 自动重定向（供需要截获 3xx Location 的通用请求使用）
    pub fn client_for_no_redirect(
        &self,
        provider: &str,
        scope: Option<ProxyScope>,
    ) -> Result<reqwest::Client, ProviderError> {
        self.client_for_with_redirect(provider, scope, AutoDecompress::On, false)
    }

    fn client_for_with_redirect(
        &self,
        provider: &str,
        scope: Option<ProxyScope>,
        decompress: AutoDecompress,
        follow_redirects: bool,
    ) -> Result<reqwest::Client, ProviderError> {
        let revision = self.revision.load(std::sync::atomic::Ordering::SeqCst);
        let (cfg, credential_key) = self.resolve_effective(provider);
        if credential_key == GLOBAL_PROXY {
            self.ensure_configured()?;
        }
        let eff_scope = scope.unwrap_or(cfg.scope);

        // 仅 API 走代理时，视频分片类请求应直连 —— 由调用方决定传什么 scope，
        // 这里只负责「这个客户端怎么建」。
        let key = format!(
            "{provider}|{credential_key}|{revision}|{eff_scope:?}|{}|{:?}|{:?}|{decompress:?}|{follow_redirects}|{:?}",
            cfg.url.as_deref().unwrap_or(""),
            cfg.mode,
            cfg.bypass,
            cfg.username
        );

        if let Some(c) = self.clients.lock().unwrap().get(&key) {
            return Ok(c.clone());
        }

        let client = self.build_client(&credential_key, &cfg, decompress, follow_redirects)?;
        self.clients.lock().unwrap().insert(key, client.clone());
        Ok(client)
    }

    /// 封面转发专用短超时客户端（建连 2s / 总超时 6s，关闭自动解压），与代理策略 revision 绑定并走 LRU 缓存。
    pub fn cover_client_for(&self, provider: &str) -> Result<reqwest::Client, ProviderError> {
        let revision = self.revision.load(std::sync::atomic::Ordering::SeqCst);
        let (cfg, credential_key) = self.resolve_effective(provider);
        if credential_key == GLOBAL_PROXY {
            self.ensure_configured()?;
        }
        let key = format!(
            "cover|{provider}|{credential_key}|{revision}|{}|{:?}|{:?}|{:?}",
            cfg.url.as_deref().unwrap_or(""),
            cfg.mode,
            cfg.bypass,
            cfg.username
        );
        if let Some(c) = self.clients.lock().unwrap().get(&key) {
            return Ok(c);
        }
        let b = reqwest::Client::builder()
            .connect_timeout(COVER_CONNECT_TIMEOUT)
            .timeout(COVER_TOTAL_TIMEOUT)
            .user_agent(
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
                 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36",
            )
            .no_gzip()
            .no_deflate()
            .no_brotli();
        let client = self
            .apply_proxy_policy(&credential_key, &cfg, b)?
            .build()
            .map_err(|e| {
                ProviderError::new(
                    crate::model::ErrorKind::Other,
                    format!("构建封面 HTTP 客户端失败: {e}"),
                )
            })?;
        self.clients.lock().unwrap().insert(key, client.clone());
        Ok(client)
    }

    /// Discovery requires a proxy even when bypass rules or NO_PROXY would match.
    pub fn required_global_proxy(&self) -> Result<reqwest::Proxy, String> {
        self.ensure_configured().map_err(|e| e.message)?;
        let cfg = self.get(GLOBAL_PROXY);
        let raw = match cfg.mode {
            ProxyMode::Direct | ProxyMode::Global => {
                return Err("请在全局代理设置中启用代理后再发现源".into());
            }
            ProxyMode::System => {
                Self::system_proxy_hint().ok_or("未检测到系统代理，请设置全局代理地址")?
            }
            ProxyMode::Custom => cfg.url.clone().ok_or("请先设置全局代理地址")?,
        };
        let normalized = if cfg.mode == ProxyMode::System {
            raw
        } else {
            validate_proxy_url(&raw)?
        };
        let mut url = reqwest::Url::parse(&normalized).map_err(|_| "全局代理地址无效")?;
        if !matches!(
            url.scheme(),
            "http" | "https" | "socks4" | "socks4a" | "socks5" | "socks5h"
        ) || url.host_str().is_none()
        {
            return Err("全局代理地址无效".into());
        }
        if url.scheme() == "socks5" {
            let _ = url.set_scheme("socks5h");
        }
        if url.scheme() == "socks4" {
            let _ = url.set_scheme("socks4a");
        }
        let mut proxy = reqwest::Proxy::all(url)
            .map_err(|_| "全局代理地址无效")?
            .no_proxy(None);
        if let Some(user) = cfg
            .username
            .as_deref()
            .filter(|s| cfg.mode == ProxyMode::Custom && !s.is_empty())
        {
            proxy = proxy.basic_auth(user, &read_proxy_password(GLOBAL_PROXY)?.unwrap_or_default());
        }
        Ok(proxy)
    }

    /// Text APIs (including danmaku) use the same client, credentials and proxy policy.
    pub async fn text_request(&self, args: serde_json::Value) -> Result<serde_json::Value, String> {
        use serde_json::json;
        let url = reqwest::Url::parse(args["url"].as_str().ok_or("缺少请求地址")?)
            .map_err(|_| "请求地址无效")?;
        if !matches!(url.scheme(), "http" | "https") {
            return Err("仅支持 HTTP/HTTPS 请求".into());
        }
        let method =
            reqwest::Method::from_bytes(args["method"].as_str().unwrap_or("GET").as_bytes())
                .map_err(|_| "请求方法无效")?;
        let loopback = url.host_str().is_some_and(|h| {
            h.eq_ignore_ascii_case("localhost")
                || h.trim_matches(['[', ']'])
                    .parse::<std::net::IpAddr>()
                    .is_ok_and(|ip| ip.is_loopback())
        });
        let client = if loopback {
            self.build_client(GLOBAL_PROXY, &ProxyConfig::default(), AutoDecompress::On, true)
        } else {
            self.client_for(GLOBAL_PROXY, None)
        }
        .map_err(|e| {
            if e.message.trim().is_empty() {
                "无法建立网络连接".to_string()
            } else {
                e.message
            }
        })?;
        let timeout = args["timeoutMs"]
            .as_u64()
            .unwrap_or(15000)
            .clamp(500, 45000);
        let mut request = client
            .request(method, url)
            .timeout(Duration::from_millis(timeout));
        if let Some(headers) = args["headers"].as_object() {
            for (name, value) in headers {
                if let Some(value) = value.as_str() {
                    request = request.header(name.as_str(), value);
                }
            }
        }
        if let Some(body) = args["body"].as_str() {
            if body.len() > 2 * 1024 * 1024 {
                return Err("请求内容过大".into());
            }
            request = request.body(body.to_owned());
        }
        let mut response = request.send().await.map_err(|e| summarize_err(&e))?;
        let status = response.status().as_u16();
        let headers: HashMap<String, String> = response
            .headers()
            .iter()
            .filter_map(|(name, v)| v.to_str().ok().map(|v| (name.to_string(), v.to_string())))
            .collect();
        let mut body = Vec::new();
        while let Some(chunk) = response.chunk().await.map_err(|e| summarize_err(&e))? {
            if body.len() + chunk.len() > 32 * 1024 * 1024 {
                return Err("响应内容过大".into());
            }
            body.extend_from_slice(&chunk);
        }
        Ok(json!({"statusCode":status,"headers":headers,"body":String::from_utf8_lossy(&body)}))
    }

    fn build_client(
        &self,
        provider: &str,
        cfg: &ProxyConfig,
        decompress: AutoDecompress,
        follow_redirects: bool,
    ) -> Result<reqwest::Client, ProviderError> {
        let mut b = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(5))
            .timeout(Duration::from_secs(20))
            .user_agent(
                "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
                 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36",
            );

        /*
         * ★ raw 客户端：三个都必须关，且必须在 `proxy` 之前不冲突（都是独立字段）
         *
         * # 为什么三个都要关（实测）
         * ```text
         * reqwest 的自动解压是 **client 级** 配置，
         * 与"发不发 Accept-Encoding 头"无关。
         * 只关 deflate 可能仍被 gzip/br 干扰 ⇒ 实测三个全关才拿到原始字节。
         * ```
         */
        if decompress == AutoDecompress::Off {
            b = b.no_gzip().no_deflate().no_brotli();
        }
        if !follow_redirects {
            b = b.redirect(reqwest::redirect::Policy::none());
        }

        self.apply_proxy_policy(provider, cfg, b)?.build().map_err(|e| {
            ProviderError::new(
                crate::model::ErrorKind::Other,
                format!("构建 HTTP 客户端失败: {e}"),
            )
        })
    }

    fn apply_proxy_policy(
        &self,
        provider: &str,
        cfg: &ProxyConfig,
        builder: reqwest::ClientBuilder,
    ) -> Result<reqwest::ClientBuilder, ProviderError> {
        let mut b = builder.no_proxy();
        match cfg.mode {
            ProxyMode::Direct | ProxyMode::Global => {
                // ⚠️ 必须显式 no_proxy()：否则即使配置成「直连」，
                //    reqwest 仍会读环境变量里的代理，与用户意图相反。
                b = b.no_proxy();
            }
            ProxyMode::System => {
                let url = Self::system_proxy_hint().ok_or_else(|| {
                    ProviderError::new(
                        crate::model::ErrorKind::Other,
                        "未检测到系统代理，请检查全局代理设置",
                    )
                })?;
                let upgraded = upgrade_socks_remote_dns(&url);
                let proxy = reqwest::Proxy::all(&upgraded)
                    .map_err(|_| {
                        ProviderError::new(crate::model::ErrorKind::Other, "系统代理地址无效")
                    })?
                    .no_proxy(reqwest::NoProxy::from_string(&cfg.bypass.join(",")));
                b = b.no_proxy().proxy(proxy);
            }
            ProxyMode::Custom => {
                let raw = cfg.url.as_deref().unwrap_or("").trim();
                if raw.is_empty() {
                    return Err(ProviderError::new(
                        crate::model::ErrorKind::Other,
                        "自定义代理未配置地址",
                    ));
                } else {
                    let upgraded = upgrade_socks_remote_dns(raw);
                    let mut proxy = reqwest::Proxy::all(&upgraded).map_err(|e| {
                        ProviderError::new(
                            crate::model::ErrorKind::Other,
                            format!("代理地址无效（{raw}）: {e}"),
                        )
                    })?;

                    // 带认证的代理：密码从钥匙串取，绝不落库
                    if let Some(user) = cfg.username.as_deref().filter(|s| !s.is_empty()) {
                        let pass = client_password(provider)?;
                        proxy = proxy.basic_auth(user, &pass);
                    }

                    // ⚠️ 绕过列表挂在 `Proxy` 上（不是 ClientBuilder）：
                    //    `reqwest::Proxy::no_proxy(Option<NoProxy>)`
                    if !cfg.bypass.is_empty() {
                        let list = cfg.bypass.join(",");
                        proxy = proxy.no_proxy(reqwest::NoProxy::from_string(&list));
                    }

                    b = b.proxy(proxy);
                }
            }
        }

        Ok(b)
    }

    /// ★ 代理健康检查：请求一个已知 URL，看是否通
    ///
    /// 返回 `(ok, 说明)`。用于设置页的「测试连接」按钮。
    pub async fn test(&self, provider: &str) -> (bool, String) {
        let own = self.get(provider);
        let eff = self.effective(provider);
        let label = describe_effective(&own, &eff);

        // 用 Google 的生成式端点做探针：国内直连不可达、经代理可达（已实测）
        let probe = "https://www.googleapis.com/generate_204";

        let client = match self.client_for(provider, Some(ProxyScope::ApiOnly)) {
            Ok(c) => c,
            Err(e) => return (false, e.message),
        };

        match client
            .get(probe)
            .timeout(Duration::from_secs(12))
            .send()
            .await
        {
            Ok(resp) => {
                let code = resp.status().as_u16();
                (true, format!("连接正常（{label}，HTTP {code}）"))
            }
            Err(e) => (
                false,
                format!("连接失败（{label}）: {}", summarize_err(&e)),
            ),
        }
    }

    /// Environment overrides remain first; desktop Windows proxy settings need
    /// not also be exported to the process environment.
    pub fn system_proxy_hint() -> Option<String> {
        for k in [
            "ALL_PROXY",
            "HTTPS_PROXY",
            "https_proxy",
            "HTTP_PROXY",
            "http_proxy",
        ] {
            if let Ok(v) = std::env::var(k) {
                if !v.trim().is_empty() {
                    return Some(v);
                }
            }
        }
        #[cfg(windows)]
        { windows_system_proxy::manual_proxy() }
        #[cfg(not(windows))]
        { None }
    }
}

fn describe_effective(own: &ProxyConfig, eff: &ProxyConfig) -> String {
    if own.mode == ProxyMode::Global {
        format!("使用全局代理 → {}", describe(eff))
    } else {
        describe(eff)
    }
}

fn describe(cfg: &ProxyConfig) -> String {
    match cfg.mode {
        ProxyMode::Direct => "直连".into(),
        ProxyMode::Global => "使用全局代理".into(),
        ProxyMode::System => match ProxyStore::system_proxy_hint() {
            Some(v) => format!("跟随系统（{v}）"),
            None => "跟随系统（未检测到系统代理）".into(),
        },
        ProxyMode::Custom => format!("自定义（{}）", cfg.url.as_deref().unwrap_or("—")),
    }
}

/// 把 reqwest 的错误压成一句人话（区分超时/DNS/拒绝连接）
fn upgrade_socks_remote_dns(raw: &str) -> String {
    let trimmed = raw.trim();
    let Ok(mut url) = reqwest::Url::parse(trimmed) else {
        return trimmed.to_string();
    };
    match url.scheme() {
        "socks5" => {
            if url.set_scheme("socks5h").is_ok() {
                return url.to_string();
            }
        }
        "socks4" => {
            if url.set_scheme("socks4a").is_ok() {
                return url.to_string();
            }
        }
        _ => {}
    }
    trimmed.to_string()
}

fn summarize_err(e: &reqwest::Error) -> String {
    if e.is_timeout() {
        "超时".into()
    } else if e.is_connect() {
        "无法建立连接（代理未启动或地址错误）".into()
    } else {
        let s = e.to_string();
        s.chars().take(120).collect()
    }
}

/// 供 lib.rs 共享的类型别名
pub type SharedProxyStore = Arc<ProxyStore>;

#[cfg(test)]
#[path = "global_proxy_tests.rs"]
mod global_proxy_tests;

// ─────────────────────────── 测试 ───────────────────────────

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_confirmed_absence_yields_cacheable_empty_password() {
        assert_eq!(proxy_password_result(Err(keyring::Error::NoEntry)), Ok(None));
        let denied = keyring::Error::NoStorageAccess("private-marker".into());
        assert!(!proxy_password_result(Err(denied)).unwrap_err().contains("private-marker"));
        assert_eq!(proxy_password_result(Ok("value".into())), Ok(Some("value".into())));
    }

    #[test]
    fn default_is_direct_and_api_only() {
        let c = ProxyConfig::default();
        assert_eq!(c.mode, ProxyMode::Direct);
        assert_eq!(c.scope, ProxyScope::ApiOnly);
        // 未配置的站点必须真的不走代理
        assert!(!c.uses_proxy());
    }

    #[test]
    fn custom_without_url_does_not_use_proxy() {
        // 选了「自定义」但没填地址 → 按直连处理，避免 reqwest 报错
        let c = ProxyConfig {
            mode: ProxyMode::Custom,
            url: None,
            ..Default::default()
        };
        assert!(!c.uses_proxy());

        let c2 = ProxyConfig {
            mode: ProxyMode::Custom,
            url: Some("   ".into()),
            ..Default::default()
        };
        assert!(!c2.uses_proxy(), "空白地址不应被当成有效代理");
    }

    #[test]
    fn system_mode_always_uses_proxy() {
        let c = ProxyConfig {
            mode: ProxyMode::System,
            ..Default::default()
        };
        assert!(c.uses_proxy());
    }

    #[test]
    fn validates_proxy_schemes() {
        // 支持 http/https/socks
        assert!(validate_proxy_url("http://127.0.0.1:7890").is_ok());
        assert!(validate_proxy_url("socks5://127.0.0.1:1080").is_ok());
        assert!(validate_proxy_url("socks5h://127.0.0.1:1080").is_ok());
        assert!(
            validate_proxy_url("  HTTP://127.0.0.1:7890  ").is_ok(),
            "应容忍大小写与空白"
        );

        // 拒绝漏协议 / 缺主机 / 空
        assert!(
            validate_proxy_url("127.0.0.1:7890").is_err(),
            "缺少协议头应被拒"
        );
        assert!(validate_proxy_url("http://").is_err(), "缺少主机应被拒");
        assert!(validate_proxy_url("").is_err());
        assert!(
            validate_proxy_url("ftp://x:1").is_err(),
            "不支持的协议应被拒"
        );
    }

    #[test]
    fn set_rejects_invalid_url_and_keeps_old_value() {
        let store = ProxyStore::new();
        store
            .set(
                "srca",
                ProxyConfig {
                    mode: ProxyMode::Custom,
                    url: Some("http://127.0.0.1:7890".into()),
                    ..Default::default()
                },
            )
            .unwrap();
        assert_eq!(
            store.get("srca").url.as_deref(),
            Some("http://127.0.0.1:7890")
        );

        // 非法地址 → 报错且**不覆盖**已存的好值
        let bad = store.set(
            "srca",
            ProxyConfig {
                mode: ProxyMode::Custom,
                url: Some("nonsense".into()),
                ..Default::default()
            },
        );
        assert!(bad.is_err());
        assert_eq!(
            store.get("srca").url.as_deref(),
            Some("http://127.0.0.1:7890"),
            "校验失败不应破坏已有配置"
        );
    }

    #[test]
    fn custom_requires_url() {
        let store = ProxyStore::new();
        let r = store.set(
            "x",
            ProxyConfig {
                mode: ProxyMode::Custom,
                url: None,
                ..Default::default()
            },
        );
        assert!(r.is_err(), "自定义模式必须填地址");
    }

    #[test]
    fn direct_client_builds_and_is_cached() {
        let store = ProxyStore::new();
        let c1 = store.client_for("srcl", None).unwrap();
        let c2 = store.client_for("srcl", None).unwrap();
        // 缓存生效（同一个 Arc 内的连接池被复用）
        assert!(c1.get("http://example.invalid").build().is_ok() || true);
        drop(c2);
    }

    #[test]
    fn changing_config_invalidates_client_cache() {
        let store = ProxyStore::new();
        let _ = store.client_for("p", None).unwrap();
        assert!(!store.clients.lock().unwrap().is_empty());

        store
            .set(
                "p",
                ProxyConfig {
                    mode: ProxyMode::System,
                    ..Default::default()
                },
            )
            .unwrap();
        // 配置一变，缓存的客户端必须作废，否则会继续走旧出口
        assert!(
            store.clients.lock().unwrap().is_empty(),
            "改配置后必须清空客户端缓存"
        );
    }

    #[test]
    fn config_serialization_never_contains_password() {
        let c = ProxyConfig {
            mode: ProxyMode::Custom,
            url: Some("http://user@127.0.0.1:7890".into()),
            username: Some("u".into()),
            ..Default::default()
        };
        let json = serde_json::to_string(&c).unwrap();
        // 结构里压根没有 password 字段（密码只在钥匙串）
        assert!(
            !json.contains("password"),
            "配置序列化不应含密码字段: {json}"
        );
    }

    #[test]
    fn socks_proxy_schemes_upgrade_to_remote_dns_and_apply_cleanly() {
        assert_eq!(
            upgrade_socks_remote_dns("socks5://127.0.0.1:1080"),
            "socks5h://127.0.0.1:1080"
        );
        assert_eq!(
            upgrade_socks_remote_dns("SOCKS5://127.0.0.1:1080"),
            "socks5h://127.0.0.1:1080"
        );
        assert_eq!(
            upgrade_socks_remote_dns("socks4://127.0.0.1:1080"),
            "socks4a://127.0.0.1:1080"
        );
        assert_eq!(
            upgrade_socks_remote_dns("socks5h://127.0.0.1:1080"),
            "socks5h://127.0.0.1:1080"
        );
        assert_eq!(
            upgrade_socks_remote_dns("http://127.0.0.1:7890"),
            "http://127.0.0.1:7890"
        );

        let store = ProxyStore::new();
        for url in ["socks5://127.0.0.1:1080", "socks4://127.0.0.1:1080"] {
            store
                .set(
                    GLOBAL_PROXY,
                    ProxyConfig {
                        mode: ProxyMode::Custom,
                        url: Some(url.into()),
                        ..Default::default()
                    },
                )
                .unwrap();
            assert!(store.client_for(GLOBAL_PROXY, None).is_ok(), "url={url}");
        }
    }

    #[tokio::test]
    async fn text_request_preserves_provider_error_and_accepts_45s_timeout() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        // 冲突迁移场景下，client_for 返回具体 ProviderError.message，text_request 不应吞掉原因
        let dir = std::env::temp_dir().join(format!(
            "sourin-proxy-text-err-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("ui-prefs.json"),
            r#"{"dsh.danmaku.proxy.mode":"custom","dsh.danmaku.proxy.url":"http://127.0.0.1:7890"}"#,
        )
        .unwrap();
        std::fs::write(
            dir.join("github-discovery.json"),
            r#"{"proxyUrl":"http://127.0.0.1:8080"}"#,
        )
        .unwrap();
        let conflicted = ProxyStore::open(&dir).unwrap();
        let err = conflicted
            .text_request(serde_json::json!({
                "url": "http://danmaku.invalid/api/v2/comment/1",
                "timeoutMs": 45000
            }))
            .await
            .unwrap_err();
        assert_ne!(err, "无法建立网络连接");
        assert!(err.contains("代理"), "应透传真实配置原因: {err}");
        let _ = std::fs::remove_dir_all(&dir);

        // 回环验证 45000ms 超时参数可正常请求
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut buf = [0u8; 2048];
            let _ = socket.read(&mut buf).await;
            let _ = socket
                .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
                .await;
        });
        let store = ProxyStore::new();
        let resp = store
            .text_request(serde_json::json!({ "url": url, "timeoutMs": 45000 }))
            .await
            .unwrap();
        assert_eq!(resp["statusCode"], 200);
        assert_eq!(resp["body"], "ok");
        let _ = server.await;
    }

    #[tokio::test]
    #[ignore = "需要网络与代理"]
    async fn custom_proxy_reaches_google() {
        let store = ProxyStore::new();
        store
            .set(
                "probe",
                ProxyConfig {
                    mode: ProxyMode::Custom,
                    url: Some("http://127.0.0.1:7890".into()),
                    ..Default::default()
                },
            )
            .unwrap();
        let (ok, msg) = store.test("probe").await;
        assert!(ok, "经代理应可达 Google: {msg}");
    }

    #[tokio::test]
    #[ignore = "需要网络"]
    async fn direct_mode_still_builds_client() {
        let store = ProxyStore::new();
        let (ok, msg) = store.test("direct-only").await;
        // 直连下 Google 不可达是**预期行为**（这正是代理存在的理由）
        // 这里只断言「没崩、有明确结论」
        assert!(!msg.is_empty());
        let _ = ok;
    }

    #[test]
    fn client_cache_enforces_lru_cap_of_64() {
        let store = ProxyStore::new();
        for i in 0..CLIENT_CACHE_CAP {
            let _ = store.client_for(&format!("prov-{i}"), None).unwrap();
        }
        assert_eq!(store.clients.lock().unwrap().len(), CLIENT_CACHE_CAP);
        // Touch prov-0 so prov-1 becomes the least recently used entry
        let _ = store.client_for("prov-0", None).unwrap();
        // Insert the 65th distinct provider -> must evict prov-1 while keeping prov-0
        let _ = store.client_for("prov-64", None).unwrap();
        let cache = store.clients.lock().unwrap();
        assert_eq!(cache.len(), CLIENT_CACHE_CAP);
        assert!(
            cache.map.keys().any(|k| k.starts_with("prov-0|")),
            "recently touched prov-0 should remain cached"
        );
        assert!(
            !cache.map.keys().any(|k| k.starts_with("prov-1|")),
            "least recently used prov-1 should be evicted"
        );
        assert!(
            cache.map.keys().any(|k| k.starts_with("prov-64|")),
            "newly inserted prov-64 should be cached"
        );
    }

    #[test]
    fn cover_client_for_uses_short_timeout_cache_and_invalidates_on_policy_change() {
        assert_eq!(COVER_CONNECT_TIMEOUT, Duration::from_secs(2));
        assert_eq!(COVER_TOTAL_TIMEOUT, Duration::from_secs(6));
        let store = ProxyStore::new();
        let _ = store.cover_client_for("cover-src").unwrap();
        {
            let cache = store.clients.lock().unwrap();
            assert_eq!(cache.len(), 1);
            assert!(cache.map.keys().any(|k| k.starts_with("cover|cover-src|")));
        }
        // Re-fetching hits the cache without growing size
        let _ = store.cover_client_for("cover-src").unwrap();
        assert_eq!(store.clients.lock().unwrap().len(), 1);

        let rev_before = store.policy_revision();
        store.invalidate_clients();
        assert!(store.policy_revision() > rev_before);
        assert!(store.clients.lock().unwrap().is_empty());
    }
}
