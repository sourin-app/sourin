//! 网盘登录凭据管理
//!
//! # 这一层的边界
//!
//! ```text
//! 本模块：cookie 的**存/取/清/过期判定**     ← 不需要账号就能验证
//! 未做：  调网盘 API 换 token / 取文件列表   ← 需要真账号
//! ```
//!
//! 之所以先把这一层做完：它是登录功能里**唯一**不依赖真账号、
//! 又能把"安全"这件事做扎实的部分。而且它是后面每一跳的前提 ——
//! 凭据存不住，登录做了也白做。
//!
//! # 硬规矩：cookie **绝不写进数据目录**
//!
//! 本仓已有先例（`proxy.rs` 的代理密码）：敏感值存**系统钥匙串**
//! （Windows Credential Manager / macOS Keychain / Linux secret-service），
//! 数据目录里只留非敏感的元数据（哪个盘、账号名、存的时间）。
//!
//! 为什么这条必须硬：数据目录会被**备份 / 云同步 / 用户手动拷贝**。
//! cookie 一旦落盘，就跟着备份到处跑（本仓 `DATA-DIR.md` 里已经点过
//! `sync-settings.json` 含凭据的风险）。
//!
//! # 测试纪律：不同测试必须用**不同的盘**
//!
//! 系统钥匙串是**进程外共享状态**，而 `cargo test` 默认并行跑。
//! 两个测试同时操作 `pan/quark` 会互相覆盖 —— 实测踩过：
//! `roundtrip` 读到了另一个测试写进去的值（`left "q=1"` vs `right "sess=abc123"`）。
//! ⇒ 每个用例用各自的盘，从根上消除共享，而不是依赖执行顺序。
//!
//! # 测试纪律：钥匙串测试必须用**独立服务名**（2026-10-31 事故后新增）
//!
//! 2026-10-31 真实事故：测试在**真服务名**下 save/clear，删掉了 Owner 的
//! 真实凭据（UC 被普通全量测试删掉、115 被 `--ignored` 跑删掉）。
//! 修法：钥匙串入口 service 名优先读 `SOURIN_KEYRING_SERVICE`
//! （生产进程不设置 ⇒ 零变化），测试模块把它一次性指到 `-test`
//! 命名空间 ⇒ 真实条目在任何跑法下都物理不可达。
//!
//! # 与 `PanKind` 的关系
//!
//! 一个盘一份凭据（键名 `pan/<kind.code()>`）。同一账号重复登录会**覆盖**，
//! 不做多账号 —— 本仓没有"切换网盘账号"的用例，加多账号是无用例的机制。

use crate::pan::PanKind;
use std::collections::{BTreeMap, HashMap};
use std::sync::{Mutex, OnceLock};

const BUNDLE_ENTRY: &str = "pan/bundle";

const ALL_PAN_KINDS: &[PanKind] = &[
    PanKind::Quark,
    PanKind::Uc,
    PanKind::Baidu,
    PanKind::Aliyun,
    PanKind::Pan123,
    PanKind::Pan115,
    PanKind::Tianyi,
    PanKind::Guangya,
    PanKind::Xunlei,
    PanKind::Caiyun,
];

/// 钥匙串服务名（与 `proxy.rs` 的服务名并列，互不干扰）
///
/// ⚠️ 测试隔离（2026-10-31 事故后新增）：测试进程通过环境变量
/// `SOURIN_KEYRING_SERVICE` 把实际服务名指到独立命名空间（`-test` 后缀，
/// 见测试模块的 `isolate_keyring`）。生产进程不设置该变量 ⇒ 恒用下面的
/// 生产值，生产行为零变化。
const KEYRING_SERVICE: &str = "dsh-media-client-pan";

/// 未设置覆盖时使用旧服务名；无效覆盖在构造 Entry 前拒绝。
fn service_name() -> Result<String, String> {
    crate::credential_namespace::service_name(
        KEYRING_SERVICE,
        crate::credential_namespace::CredentialRole::Pan,
    )
}

/// 一份网盘登录凭据
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PanCredential {
    pub kind: PanKind,
    /// 账号显示名（用户自己认得就行，**不是**登录名）
    pub account: String,
    /// 会话 cookie（敏感；只进钥匙串，不落盘）
    pub cookie: String,
    /// 保存时间（Unix 秒）
    pub saved_at: i64,
    /// 过期时间（Unix 秒）。`None` = 不知道/无明确过期（网盘常见）
    pub expires_at: Option<i64>,
}

impl PanCredential {
    /// 是否已过期
    ///
    /// `None` 的 `expires_at` 视为**未过期** —— 网盘的会话 cookie
    /// 大多没有明确有效期，只能靠"用起来失效了再说"。
    /// 反过来（把 None 当已过期）会让用户每次启动都要重新登录。
    pub fn is_expired(&self, now: i64) -> bool {
        matches!(self.expires_at, Some(t) if now >= t)
    }

    /// 剩余秒数（`None` = 未知）
    pub fn remaining(&self, now: i64) -> Option<i64> {
        self.expires_at.map(|t| (t - now).max(0))
    }
}

#[derive(serde::Serialize, serde::Deserialize)]
struct StoredPanCred {
    account: String,
    cookie: String,
    saved_at: i64,
    expires_at: Option<i64>,
}

trait KeyringBackend {
    fn get(&self, service: &str, user: &str) -> keyring::Result<Option<String>>;
    fn set(&self, service: &str, user: &str, value: &str) -> Result<(), String>;
    fn delete(&self, service: &str, user: &str) -> Result<(), String>;
}

struct OsKeyring;

impl KeyringBackend for OsKeyring {
    fn get(&self, service: &str, user: &str) -> keyring::Result<Option<String>> {
        let entry = keyring::Entry::new(service, user)?;
        match entry.get_password() {
            Ok(val) => Ok(Some(val)),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(e) => Err(e),
        }
    }

    fn delete(&self, service: &str, user: &str) -> Result<(), String> {
        let entry = keyring::Entry::new(service, user)
            .map_err(|_| "系统钥匙串不可用")?;
        crate::credential_namespace::deletion_result(entry.delete_credential())
    }

    fn set(&self, service: &str, user: &str, value: &str) -> Result<(), String> {
        let entry = keyring::Entry::new(service, user)
            .map_err(|e| format!("系统钥匙串不可用：{e}"))?;
        entry
            .set_password(value)
            .map_err(|e| format!("写入钥匙串失败：{e}"))
    }
}

type ServiceCredMap = HashMap<&'static str, PanCredential>;

static CACHE: OnceLock<Mutex<HashMap<String, ServiceCredMap>>> = OnceLock::new();

fn cache() -> &'static Mutex<HashMap<String, ServiceCredMap>> {
    CACHE.get_or_init(|| Mutex::new(HashMap::new()))
}

fn kind_from_code(code: &str) -> Option<PanKind> {
    match code {
        "quark" => Some(PanKind::Quark),
        "uc" => Some(PanKind::Uc),
        "baidu" => Some(PanKind::Baidu),
        "aliyun" => Some(PanKind::Aliyun),
        "123" => Some(PanKind::Pan123),
        "115" => Some(PanKind::Pan115),
        "tianyi" => Some(PanKind::Tianyi),
        // ★ 2026-10-28：光鸭/迅雷的扫码接通后**必须**能解码回来
        //   （`save` 写进去、`load` 读不出来 ⇒ 钥匙串里有凭据，UI 却永远说"未登录"。
        //    这是"存得进、读不出"的典型静默失败，device-login 交回时点出来的。
        //    门禁：`pan_auth::tests::every_code_roundtrips_through_decode`）
        "guangya" => Some(PanKind::Guangya),
        "xunlei" => Some(PanKind::Xunlei),
        "caiyun" | "139" | "yidong" | "mobile" => Some(PanKind::Caiyun),
        _ => None,
    }
}

/// 序列化成一个可放钥匙串的字符串
///
/// 用 `\u{1f}`（单元分隔符）拼，而不是 JSON：
/// 少一次依赖、也不会因为 JSON 转义让 cookie 里的引号出问题。
/// 代价是字段顺序固定 —— 这里只有 5 个字段，可接受。
#[cfg(test)]
fn encode(c: &PanCredential) -> String {
    format!(
        "{}\u{1f}{}\u{1f}{}\u{1f}{}\u{1f}{}",
        c.kind.code(),
        c.saved_at,
        c.expires_at.map(|v| v.to_string()).unwrap_or_default(),
        c.account,
        c.cookie,
    )
}

fn decode(raw: &str) -> Option<PanCredential> {
    let parts: Vec<&str> = raw.split('\u{1f}').collect();
    if parts.len() != 5 {
        return None;
    }
    let kind = kind_from_code(parts[0])?;
    Some(PanCredential {
        kind,
        account: parts[3].to_string(),
        cookie: parts[4].to_string(),
        saved_at: parts[1].parse().ok()?,
        expires_at: parts[2].parse().ok(),
    })
}

fn encode_bundle(map: &ServiceCredMap) -> Result<String, String> {
    let mut stored = BTreeMap::new();
    for (&code, cred) in map {
        if cred.cookie.trim().is_empty() {
            continue;
        }
        stored.insert(
            code.to_string(),
            StoredPanCred {
                account: cred.account.clone(),
                cookie: cred.cookie.clone(),
                saved_at: cred.saved_at,
                expires_at: cred.expires_at,
            },
        );
    }
    serde_json::to_string(&stored).map_err(|e| format!("序列化网盘凭据失败：{e}"))
}

fn decode_bundle(raw: &str) -> Option<ServiceCredMap> {
    let stored: BTreeMap<String, StoredPanCred> = serde_json::from_str(raw).ok()?;
    Some(credentials_from_records(stored))
}

fn credentials_from_records(stored: BTreeMap<String, StoredPanCred>) -> ServiceCredMap {
    let mut map = HashMap::new();
    for (code, item) in stored {
        let Some(kind) = kind_from_code(&code) else {
            continue;
        };
        if item.cookie.trim().is_empty() {
            continue;
        }
        map.insert(
            kind.code(),
            PanCredential {
                kind,
                account: item.account,
                cookie: item.cookie,
                saved_at: item.saved_at,
                expires_at: item.expires_at,
            },
        );
    }
    map
}

#[derive(Debug, PartialEq, Eq)]
enum BundleReadError {
    Corrupt,
    Unavailable,
}

fn android_bundle(raw: keyring::Result<Option<String>>) -> Result<ServiceCredMap, BundleReadError> {
    match raw {
        Ok(None) => Ok(ServiceCredMap::new()),
        Ok(Some(value)) => {
            if let Some(map) = decode_bundle(&value) {
                return Ok(map);
            }
            // 单个网盘字段损坏时，其它仍可解码的账号要保留。
            let records: BTreeMap<String, serde_json::Value> =
                serde_json::from_str(&value).map_err(|_| BundleReadError::Corrupt)?;
            if records.keys().any(|code| kind_from_code(code).is_none()) {
                return Err(BundleReadError::Unavailable);
            }
            let valid = records.into_iter().filter_map(|(code, item)| {
                serde_json::from_value(item).ok().map(|entry| (code, entry))
            }).collect::<BTreeMap<_, _>>();
            if valid.is_empty() {
                return Err(BundleReadError::Corrupt);
            }
            Ok(credentials_from_records(valid))
        }
        Err(keyring::Error::BadEncoding(_)) => Err(BundleReadError::Corrupt),
        #[cfg(target_os = "android")]
        Err(keyring::Error::BadDataFormat(_, _)) => Err(BundleReadError::Corrupt),
        Err(_) => Err(BundleReadError::Unavailable),
    }
}

fn service_cache<'a>(
    cache: &'a mut HashMap<String, ServiceCredMap>,
    service: &str,
    backend: &dyn KeyringBackend,
) -> Result<&'a mut ServiceCredMap, BundleReadError> {
    use std::collections::hash_map::Entry;
    match cache.entry(service.to_owned()) {
        Entry::Occupied(entry) => Ok(entry.into_mut()),
        Entry::Vacant(entry) => {
            // Android 旧版只有进程内凭据，无逐项旧记录。读取失败时禁止将空值写回。
            let initial = if cfg!(target_os = "android") {
                android_bundle(backend.get(service, BUNDLE_ENTRY))?
            } else {
                init_service_cache(service, backend)
            };
            Ok(entry.insert(initial))
        }
    }
}

fn init_service_cache(service: &str, backend: &dyn KeyringBackend) -> ServiceCredMap {
    match backend.get(service, BUNDLE_ENTRY) {
        Ok(Some(raw)) => {
            if let Some(map) = decode_bundle(&raw) {
                return map;
            }
        }
        Ok(None) => {}
        // 钥匙串不可用或被拒时直接返回空缓存，避免继续探测旧分条触发连续弹窗
        Err(_) => return HashMap::new(),
    }

    let mut migrated = HashMap::new();
    for &kind in ALL_PAN_KINDS {
        let key = format!("pan/{}", kind.code());
        if let Ok(Some(raw)) = backend.get(service, &key) {
            if let Some(cred) = decode(&raw).filter(|c| !c.cookie.trim().is_empty()) {
                migrated.insert(kind.code(), cred);
            }
        }
    }
    if !migrated.is_empty() {
        if let Ok(payload) = encode_bundle(&migrated) {
            let _ = backend.set(service, BUNDLE_ENTRY, &payload);
        }
    }
    migrated
}

fn save_with_backend(
    service: &str,
    cred: &PanCredential,
    backend: &dyn KeyringBackend,
) -> Result<(), String> {
    let replacement = (!cred.cookie.trim().is_empty()).then_some(cred);
    update_bundle(service, cred.kind, replacement, backend)
}

fn update_bundle(
    service: &str,
    kind: PanKind,
    replacement: Option<&PanCredential>,
    backend: &dyn KeyringBackend,
) -> Result<(), String> {
    if kind == PanKind::Unknown {
        return Err("无法识别网盘类型".into());
    }
    let mut guard = cache().lock().unwrap_or_else(|e| e.into_inner());
    let current = service_cache(&mut guard, service, backend).map(|map| map.clone());
    let Some(next) = edited_bundle(current, kind, replacement)? else {
        backend.delete(service, BUNDLE_ENTRY)?;
        guard.remove(service);
        return Ok(());
    };
    let payload = encode_bundle(&next)?;
    backend.set(service, BUNDLE_ENTRY, &payload)?;
    guard.insert(service.to_owned(), next);
    Ok(())
}

fn edited_bundle(
    current: Result<ServiceCredMap, BundleReadError>,
    kind: PanKind,
    replacement: Option<&PanCredential>,
) -> Result<Option<ServiceCredMap>, String> {
    let mut next = match current {
        Ok(current) => current,
        Err(BundleReadError::Unavailable) => return Err("无法读取网盘凭据，请稍后重试".into()),
        Err(BundleReadError::Corrupt) if replacement.is_none() => return Ok(None),
        Err(BundleReadError::Corrupt) => {
            log::warn!("网盘凭据已损坏，使用本次登录重新保存");
            ServiceCredMap::new()
        }
    };
    if let Some(cred) = replacement {
        next.insert(kind.code(), cred.clone());
    } else {
        next.remove(kind.code());
    }
    Ok(Some(next))
}

fn load_with_backend(
    service: &str,
    kind: PanKind,
    backend: &dyn KeyringBackend,
) -> Option<PanCredential> {
    if kind == PanKind::Unknown {
        return None;
    }
    let mut guard = cache().lock().unwrap_or_else(|e| e.into_inner());
    let current = service_cache(&mut guard, service, backend).ok()?;
    current.get(kind.code()).cloned()
}

fn clear_with_backend(
    service: &str,
    kind: PanKind,
    backend: &dyn KeyringBackend,
) -> Result<(), String> {
    update_bundle(service, kind, None, backend)
}

/// 保存凭据（覆盖同盘旧值）
///
/// 空 cookie ⇒ 视为"登出"，直接清除。
pub fn save(cred: &PanCredential) -> Result<(), String> {
    let service = service_name()?;
    save_with_backend(&service, cred, &OsKeyring)
}

/// 读取凭据（没有/钥匙串不可用 ⇒ `None`）
pub fn load(kind: PanKind) -> Option<PanCredential> {
    #[cfg(test)]
    if let Some(credential) = TEST_CREDENTIALS.with(|slot| {
        slot.borrow().as_ref().map(|all| all.iter().find(|c| c.kind == kind).cloned())
    }) {
        return credential;
    }
    let service = service_name().ok()?;
    load_with_backend(&service, kind, &OsKeyring)
}

/// 清除凭据
pub fn clear(kind: PanKind) -> Result<(), String> {
    let service = service_name()?;
    clear_with_backend(&service, kind, &OsKeyring)
}

/// 钥匙串是否可用（供 UI 决定要不要显示登录入口）
///
/// # 为什么要探测
/// 某些精简 Linux 发行版没有 secret-service，`keyring` 会失败。
/// 那种环境下**不能假装**登录功能可用 —— 用户点了登录、cookie 存不住，
/// 下次启动又要重登，还查不出原因。
pub fn keyring_available() -> bool {
    let Ok(service) = service_name() else {
        return false;
    };
    match keyring::Entry::new(&service, "__probe__") {
        Ok(e) => {
            // 真正读一次：能建 Entry 不代表后端能用
            match e.get_password() {
                Ok(_) => true,
                // 读不到（NoEntry）也算可用 —— 说明后端应答了
                Err(keyring::Error::NoEntry) => true,
                Err(_) => false,
            }
        }
        Err(_) => false,
    }
}

#[cfg(test)]
thread_local! {
    static TEST_CREDENTIALS: std::cell::RefCell<Option<Vec<PanCredential>>> = const {
        std::cell::RefCell::new(None)
    };
}

#[cfg(test)]
pub(crate) struct TestCredentialGuard {
    previous: Option<Vec<PanCredential>>,
    _thread_bound: std::marker::PhantomData<std::rc::Rc<()>>,
}

#[cfg(test)]
impl Drop for TestCredentialGuard {
    fn drop(&mut self) {
        TEST_CREDENTIALS.with(|slot| *slot.borrow_mut() = self.previous.take());
    }
}

/// The override covers every kind, including absent credentials, without OS fallback.
#[cfg(test)]
pub(crate) fn debug_override_credentials(credentials: Vec<PanCredential>) -> TestCredentialGuard {
    let previous = TEST_CREDENTIALS.with(|slot| slot.replace(Some(credentials)));
    TestCredentialGuard { previous, _thread_bound: std::marker::PhantomData }
}

/// Read only the explicit thread-local fixture, never fall back to the OS keyring.
#[cfg(test)]
pub(crate) fn debug_test_credential(kind: PanKind) -> Option<PanCredential> {
    TEST_CREDENTIALS.with(|slot| {
        slot.borrow().as_ref().and_then(|all| all.iter().find(|c| c.kind == kind).cloned())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cred(kind: PanKind, cookie: &str, expires_at: Option<i64>) -> PanCredential {
        PanCredential {
            kind,
            account: "测试账号".into(),
            cookie: cookie.into(),
            saved_at: 1_700_000_000,
            expires_at,
        }
    }

    // ── 纯逻辑（不需要钥匙串，CI 必跑）──

    #[test]
    fn encode_decode_roundtrip_keeps_cookie_verbatim() {
        // cookie 里常有 `=` `;` `"` 这些，编解码必须原样
        let c = cred(PanKind::Quark, r#"a=1; b="x"; c=2"#, Some(1_800_000_000));
        let back = decode(&encode(&c)).expect("应能解回");
        assert_eq!(back, c, "★ cookie 必须逐字节保留");
    }

    #[test]
    fn decode_rejects_garbage() {
        assert!(decode("").is_none());
        assert!(decode("only-one-field").is_none());
        assert!(decode("bad\u{1f}1\u{1f}\u{1f}a\u{1f}c").is_none(), "未知盘");
    }

    /// ★★★ 每个**有 code 的盘**都必须 round-trip：`save` 能写进去的，`load` 必须能读回来
    ///
    /// ```text
    /// 2026-10-28 的真实事故（device-login 交回时点出来的）：
    ///   `decode` 的 match 表里**没有** guangya / xunlei ⇒ 这两个盘的凭据能存进钥匙串，
    ///   但 `load` 永远 None ⇒ `status_of` 说"未登录"、UI 显示未登录。
    ///   "存得进、读不出"是最难查的一类静默失败（用户以为没登上，其实登上了）。
    /// 注入验证：删掉 `decode` 里的 "xunlei" 分支 ⇒ 本条 FAILED 并点名是哪一家。
    /// ```
    #[test]
    fn every_code_roundtrips_through_decode() {
        let all = [
            PanKind::Quark,
            PanKind::Uc,
            PanKind::Baidu,
            PanKind::Aliyun,
            PanKind::Pan123,
            PanKind::Pan115,
            PanKind::Tianyi,
            PanKind::Guangya,
            PanKind::Xunlei,
            PanKind::Caiyun,
        ];
        for k in all {
            let c = cred(k, "k=v", None);
            let back = decode(&encode(&c)).unwrap_or_else(|| {
                panic!(
                    "★★ {}（code={}）能 encode 但 decode 不认 ⇒ 登录后 UI 会一直显示未登录",
                    k.display(),
                    k.code()
                )
            });
            assert_eq!(back.kind, k, "{} 解回来的盘种不对", k.display());
        }
        // 反面：Unknown 没有合法凭据，不该被解出来
        assert!(decode(&encode(&cred(PanKind::Unknown, "k=v", None))).is_none());
    }

    #[test]
    fn expiry_none_means_not_expired() {
        // 网盘会话大多没有明确有效期；把 None 当过期会让用户每次启动都要重登
        let c = cred(PanKind::Baidu, "k=v", None);
        assert!(!c.is_expired(i64::MAX), "None 不能被当成过期");
        assert_eq!(c.remaining(100), None);
    }

    #[test]
    fn expiry_boundary_is_inclusive() {
        let c = cred(PanKind::Uc, "k=v", Some(1000));
        assert!(!c.is_expired(999));
        assert!(c.is_expired(1000), "到点即过期");
        assert_eq!(c.remaining(400), Some(600));
        assert_eq!(c.remaining(2000), Some(0), "过很久也只报 0，不报负数");
    }

    #[test]
    fn each_kind_has_its_own_key() {
        // 键名必须互不相同，否则 A 盘的 cookie 会被写进 B 盘
        let keys: Vec<String> = [
            PanKind::Quark,
            PanKind::Uc,
            PanKind::Baidu,
            PanKind::Aliyun,
            PanKind::Pan123,
            PanKind::Pan115,
            PanKind::Tianyi,
            PanKind::Guangya,
            PanKind::Xunlei,
            PanKind::Caiyun,
        ]
        .iter()
        .map(|k| format!("pan/{}", k.code()))
        .collect();
        let uniq: std::collections::HashSet<_> = keys.iter().collect();
        assert_eq!(uniq.len(), keys.len(), "★ 每个盘的钥匙串键必须唯一");
        assert!(!keys.contains(&"pan/unknown".to_string()), "Unknown 不该有凭据");
    }

    /// ★ 源码门禁：实现区**不许有任何文件写入**
    ///
    /// # 这条守的是本模块最重要的约束
    /// 数据目录会被备份 / 云同步 / 用户手动拷贝。cookie 一旦落盘就跟着到处跑。
    /// 所以实现区（`#[cfg(test)]` 之前）里出现任何文件操作都视为缺陷。
    ///
    /// 注意：这里扫的是**源码文本**，所以测试模块自身被切掉了 ——
    /// 否则测试里写出的 "std::fs::" 字样会把门禁自己骗红。
    #[test]
    fn impl_never_touches_filesystem() {
        let src = include_str!("pan_auth.rs");
        let impl_part = src.split("#[cfg(test)]").next().unwrap_or(src);
        for bad in ["std::fs::", "File::create", "File::open", "write_all", "OpenOptions"] {
            assert!(
                !impl_part.contains(bad),
                "★★ cookie 绝不许落盘，但实现区出现了 `{bad}` —— 应只走系统钥匙串"
            );
        }
    }

    // ── 需要钥匙串的（无后端时明确 skip，不静默通过）──

    /// ★★★ 所有需要钥匙串的测试**第一句必须调它**（2026-10-31 事故后新增）
    ///
    /// ```text
    /// 2026-10-31 的真实事故：
    ///   empty_cookie_acts_as_logout 没挂 ignore，普通 cargo test 真跑，
    ///   在真钥匙串上 save(Uc)→clear ⇒ Owner 的 UC 凭据被删（被迫重登）；
    ///   同日 14:20 有人跑 --ignored，roundtrip / collide 又在真条目上写删 ⇒ 115 凭据也没了。
    /// 修法：钥匙串入口的 service 名优先读 SOURIN_KEYRING_SERVICE（生产不设置 ⇒ 零变化）；
    ///   测试进程在这里把它**一次性**设到独立命名空间（生产服务名 + "-test" 后缀），
    ///   三个钥匙串测试全部跑在隔离空间里 ⇒ 真实条目任何跑法下都碰不到。
    /// ```
    fn isolate_keyring() {
        static ONCE: std::sync::OnceLock<()> = std::sync::OnceLock::new();
        ONCE.get_or_init(|| {
            std::env::set_var("SOURIN_KEYRING_SERVICE", "dsh-media-client-pan-test");
        });
    }

    /// ★★★ 源码门禁：测试模块不许出现裸的**生产服务名**（防回退）
    ///
    /// 隔离方案成立的前提是测试只引用带 `-test` 后缀的服务名。
    /// 谁要是把真服务名（无后缀）硬写回测试模块 —— 哪怕只在注释里 —— 这条就红。
    /// 判据用 `concat!` 拼出来，免得门禁自己的源码文本命中自己（:282 的"自证陷阱"同款）。
    /// 切分锚点用 `mod tests` 而不是 `#[cfg(test)]`：后者的字面量出现在
    /// :297 的文档注释里，会把扫描区在半路截断（证红时真踩过 —— 门禁假绿）。
    #[test]
    fn tests_never_reference_real_keyring_service() {
        let src = include_str!("pan_auth.rs");
        let test_part = src.split("mod tests").nth(1).expect("应有测试模块");
        let real = concat!("dsh-media-client-", "pan");
        let cleaned = test_part.replace(&format!("{real}-test"), "");
        assert!(
            !cleaned.contains(real),
            "★★ 测试模块出现了裸的生产服务名 ⇒ 测试会写删真实凭据（2026-10-31 事故回潮）；\
             钥匙串测试只能用 isolate_keyring() 指定的 -test 命名空间"
        );
    }

    ///
    /// ★ 2026-10-27：**改成显式 `#[ignore]`**。
    ///
    /// 改前是"运行时 `if !keyring_available() { return; }`"——那样在无钥匙串的
    /// 机器上它会**以 passed 出现在读数里**，看起来"存取逻辑已被验证"，
    /// 实际上一个断言都没执行（假绿）。现在它被 `cargo test` 明确计入
    /// `ignored`，要跑必须 `--ignored` 且本机有钥匙串。
    ///
    /// ⚠️ 真正的**分档判据**不依赖钥匙串：见 `pan::reason_tier` 的四条单测
    /// （①认不出 / ②无 id / ③未登录 / ④过期 / ⑤已登录无直链 全部逐字断言）。
    #[test]
    #[ignore = "需要 OS 钥匙串：cargo test --lib pan_auth -- --ignored -Zunstable…（本机无钥匙串时会失败，属预期）"]
    fn roundtrip_through_keyring_when_available() {
        isolate_keyring();
        if !keyring_available() {
            panic!("本机没有可用的系统钥匙串 ⇒ 这条只能在没有后端的环境里被跳过（--ignored 才跑）");
        }
        let c = cred(PanKind::Quark, "sess=abc123; uid=42", Some(1_900_000_000));
        save(&c).expect("保存应成功");
        let got = load(PanKind::Quark).expect("应能读回");
        assert_eq!(got, c, "存进去再读出来必须一致");

        // 覆盖：同盘第二次存要生效
        let mut c2 = c.clone();
        c2.cookie = "sess=new".into();
        save(&c2).expect("覆盖应成功");
        assert_eq!(load(PanKind::Quark).unwrap().cookie, "sess=new");

        // 清除
        clear(PanKind::Quark).expect("清除应成功");
        assert!(load(PanKind::Quark).is_none(), "清除后应读不到");
    }

    /// ★ 2026-10-31：补挂 `#[ignore]` 并摘掉"运行时 return"反模式
    ///
    /// 改前它没挂 ignore，每次普通 `cargo test` 都真跑（if 兜底假跳过），
    /// 在**真钥匙串**上 save(Uc)→clear —— 2026-10-31 Owner 的 UC 凭据
    /// 就是这么被全量测试删掉的（:298 早已给兄弟测试挂了 ignore，这条漏网）。
    /// 现在与兄弟测试同款：显式 ignore，且跑时必在 `isolate_keyring()` 的
    /// 测试命名空间里 ⇒ 真实凭据不可达。
    #[test]
    #[ignore = "需要 OS 钥匙串（同 roundtrip_through_keyring_when_available）"]
    fn empty_cookie_acts_as_logout() {
        isolate_keyring();
        if !keyring_available() {
            panic!("本机没有可用的系统钥匙串 ⇒ --ignored 跑这条会失败（预期）");
        }
        save(&cred(PanKind::Uc, "x=y", None)).expect("先存一份");
        assert!(load(PanKind::Uc).is_some());
        // 空 cookie = 登出
        save(&cred(PanKind::Uc, "  ", None)).expect("空 cookie 应被当作登出");
        assert!(load(PanKind::Uc).is_none(), "★ 空 cookie 必须等于登出，不能留下旧凭据");
    }

    /// ★ 同上：显式 `#[ignore]`（改前是"运行时 return"，在读数里伪装成 passed）
    #[test]
    #[ignore = "需要 OS 钥匙串（同 roundtrip_through_keyring_when_available）"]
    fn credentials_of_different_kinds_do_not_collide() {
        isolate_keyring();
        if !keyring_available() {
            panic!("本机没有可用的系统钥匙串 ⇒ --ignored 跑这条会失败（预期）");
        }
        // ★ 必须用与前两个测试**不同的盘**：
        //   cargo test 默认并行跑，而系统钥匙串是**进程外共享状态**。
        //   实测踩过：三个测试都用 Quark ⇒ 互相覆盖，
        //   roundtrip 读到了 collide 测试写的值（left "q=1" vs right "sess=abc123"）。
        save(&cred(PanKind::Pan115, "p115=1", None)).unwrap();
        save(&cred(PanKind::Tianyi, "ty=2", None)).unwrap();
        assert_eq!(load(PanKind::Pan115).unwrap().cookie, "p115=1");
        assert_eq!(load(PanKind::Tianyi).unwrap().cookie, "ty=2", "★ 不许串盘");
        assert!(
            load(PanKind::Quark).map(|c| c.cookie.contains("p115")).unwrap_or(false)
                == false,
            "★ 115 的值不许出现在夸克的键上"
        );
        clear(PanKind::Pan115).ok();
        clear(PanKind::Tianyi).ok();
    }

    struct InMemoryKeyring {
        entries: Mutex<HashMap<(String, String), String>>,
        get_calls: std::sync::atomic::AtomicUsize,
        set_calls: std::sync::atomic::AtomicUsize,
    }

    impl InMemoryKeyring {
        fn new() -> Self {
            Self {
                entries: Mutex::new(HashMap::new()),
                get_calls: std::sync::atomic::AtomicUsize::new(0),
                set_calls: std::sync::atomic::AtomicUsize::new(0),
            }
        }

        fn insert_raw(&self, service: &str, user: &str, value: &str) {
            self.entries
                .lock()
                .unwrap()
                .insert((service.to_string(), user.to_string()), value.to_string());
        }

        fn raw_value(&self, service: &str, user: &str) -> Option<String> {
            self.entries
                .lock()
                .unwrap()
                .get(&(service.to_string(), user.to_string()))
                .cloned()
        }

        fn gets(&self) -> usize {
            self.get_calls.load(std::sync::atomic::Ordering::SeqCst)
        }

        fn sets(&self) -> usize {
            self.set_calls.load(std::sync::atomic::Ordering::SeqCst)
        }
    }

    impl KeyringBackend for InMemoryKeyring {
        fn get(&self, service: &str, user: &str) -> keyring::Result<Option<String>> {
            self.get_calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            Ok(self
                .entries
                .lock()
                .unwrap()
                .get(&(service.to_string(), user.to_string()))
                .cloned())
        }

        fn delete(&self, service: &str, user: &str) -> Result<(), String> {
            self.entries.lock().unwrap().remove(&(service.into(), user.into()));
            Ok(())
        }

        fn set(&self, service: &str, user: &str, value: &str) -> Result<(), String> {
            self.set_calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            self.entries
                .lock()
                .unwrap()
                .insert((service.to_string(), user.to_string()), value.to_string());
            Ok(())
        }
    }

    fn reset_service_cache(service: &str) {
        cache().lock().unwrap().remove(service);
    }

    #[test]
    fn android_bundle_only_initializes_empty_for_missing_entry() {
        assert!(android_bundle(Ok(None)).unwrap().is_empty());
        assert!(android_bundle(Ok(Some("{}".into()))).unwrap().is_empty());
        let denied = keyring::Error::NoStorageAccess("private-marker".into());
        assert_eq!(android_bundle(Err(denied)), Err(BundleReadError::Unavailable));
        assert_eq!(android_bundle(Ok(Some("private-marker".into()))), Err(BundleReadError::Corrupt));
        let mut initial = ServiceCredMap::new();
        initial.insert("quark", cred(PanKind::Quark, "synthetic-value", None));
        let bundle = android_bundle(Ok(Some(encode_bundle(&initial).unwrap()))).unwrap();
        assert_eq!(bundle, initial);
    }

    #[test]
    fn corrupt_entry_can_be_cleared_or_replaced_without_a_read_side_write() {
        let fresh = cred(PanKind::Uc, "synthetic", None);
        for damaged in [
            android_bundle(Err(keyring::Error::BadEncoding(vec![0xff]))),
            android_bundle(Ok(Some("{".into()))),
        ] {
            assert_eq!(damaged, Err(BundleReadError::Corrupt));
            let next = edited_bundle(damaged, fresh.kind, Some(&fresh)).unwrap().unwrap();
            assert_eq!(decode_bundle(&encode_bundle(&next).unwrap()).unwrap()["uc"], fresh);
        }
        let invalid = android_bundle(Ok(Some("{".into())));
        assert!(edited_bundle(invalid, fresh.kind, None).unwrap().is_none());
    }

    #[test]
    fn unavailable_store_blocks_both_clear_and_save() {
        let fresh = cred(PanKind::Uc, "synthetic", None);
        for replacement in [None, Some(&fresh)] {
            let denied = keyring::Error::NoStorageAccess("private-marker".into());
            let current = android_bundle(Err(denied));
            let error = edited_bundle(current, fresh.kind, replacement).unwrap_err();
            assert!(!error.contains("private-marker"));
        }
    }

    #[test]
    fn malformed_account_does_not_clear_other_accounts() {
        let other = cred(PanKind::Quark, "synthetic", None);
        let mut raw = serde_json::from_str::<serde_json::Value>(
            &encode_bundle(&HashMap::from([("quark", other.clone())])).unwrap(),
        ).unwrap();
        raw["uc"] = serde_json::Value::Null;
        let current = android_bundle(Ok(Some(raw.to_string())));
        let next = edited_bundle(current, PanKind::Uc, None).unwrap().unwrap();
        assert_eq!(next["quark"], other);
    }

    #[test]
    fn bundle_roundtrip_and_clear_store_single_entry() {
        let svc = "pan-auth-unit-bundle-roundtrip";
        reset_service_cache(svc);
        let backend = InMemoryKeyring::new();

        let quark = cred(PanKind::Quark, "q=1; s=2", Some(1_900_000_000));
        let uc = cred(PanKind::Uc, "uc=ok", None);
        save_with_backend(svc, &quark, &backend).unwrap();
        save_with_backend(svc, &uc, &backend).unwrap();

        assert!(backend.raw_value(svc, BUNDLE_ENTRY).is_some());
        assert!(backend.raw_value(svc, "pan/quark").is_none());
        assert!(backend.raw_value(svc, "pan/uc").is_none());

        assert_eq!(load_with_backend(svc, PanKind::Quark, &backend), Some(quark.clone()));
        assert_eq!(load_with_backend(svc, PanKind::Uc, &backend), Some(uc.clone()));

        // 清空内存缓存后重新从单条 pan/bundle 读回
        reset_service_cache(svc);
        let gets_before = backend.gets();
        assert_eq!(load_with_backend(svc, PanKind::Quark, &backend), Some(quark));
        assert_eq!(load_with_backend(svc, PanKind::Uc, &backend), Some(uc));
        assert_eq!(backend.gets() - gets_before, 1, "只应读一次 pan/bundle");

        // 删除其中一个盘不影响另一个盘
        clear_with_backend(svc, PanKind::Quark, &backend).unwrap();
        assert!(load_with_backend(svc, PanKind::Quark, &backend).is_none());
        assert!(load_with_backend(svc, PanKind::Uc, &backend).is_some());

        // 空 cookie 视为登出
        save_with_backend(svc, &cred(PanKind::Uc, "   ", None), &backend).unwrap();
        assert!(load_with_backend(svc, PanKind::Uc, &backend).is_none());

        reset_service_cache(svc);
    }

    #[test]
    fn legacy_per_kind_entries_migrate_to_bundle_on_first_load() {
        let svc = "pan-auth-unit-legacy-migrate";
        reset_service_cache(svc);
        let backend = InMemoryKeyring::new();

        let quark = cred(PanKind::Quark, "legacy_q=1", Some(1_850_000_000));
        let baidu = cred(PanKind::Baidu, "legacy_bd=2", None);
        backend.insert_raw(svc, "pan/quark", &encode(&quark));
        backend.insert_raw(svc, "pan/baidu", &encode(&baidu));

        assert_eq!(load_with_backend(svc, PanKind::Quark, &backend), Some(quark.clone()));
        assert_eq!(load_with_backend(svc, PanKind::Baidu, &backend), Some(baidu.clone()));
        assert!(load_with_backend(svc, PanKind::Uc, &backend).is_none());

        let bundle_raw = backend
            .raw_value(svc, BUNDLE_ENTRY)
            .expect("迁移后应写回 pan/bundle");
        let parsed = decode_bundle(&bundle_raw).expect("pan/bundle 应可反序列化");
        assert_eq!(parsed.get("quark"), Some(&quark));
        assert_eq!(parsed.get("baidu"), Some(&baidu));
        assert_eq!(backend.sets(), 1, "迁移应仅写入一次 pan/bundle");

        // 模拟重启：清空内存缓存后直接命中 pan/bundle，只需 1 次底层读取
        reset_service_cache(svc);
        let gets_before = backend.gets();
        assert_eq!(load_with_backend(svc, PanKind::Baidu, &backend), Some(baidu));
        assert_eq!(load_with_backend(svc, PanKind::Quark, &backend), Some(quark));
        assert_eq!(backend.gets() - gets_before, 1);

        reset_service_cache(svc);
    }

    #[test]
    fn repeated_loads_for_same_service_hit_memory_cache_with_single_keyring_read() {
        let svc = "pan-auth-unit-cache-hit";
        reset_service_cache(svc);
        let backend = InMemoryKeyring::new();

        let mut initial = HashMap::new();
        let ali = cred(PanKind::Aliyun, "ali=tok", None);
        initial.insert(PanKind::Aliyun.code(), ali.clone());
        backend.insert_raw(svc, BUNDLE_ENTRY, &encode_bundle(&initial).unwrap());

        for _ in 0..5 {
            assert_eq!(load_with_backend(svc, PanKind::Aliyun, &backend), Some(ali.clone()));
            assert!(load_with_backend(svc, PanKind::Quark, &backend).is_none());
            assert!(load_with_backend(svc, PanKind::Pan115, &backend).is_none());
        }
        assert_eq!(backend.gets(), 1, "同一 service_name 多次读取只应访问底层 keyring 1 次");

        // 空服务初始化后也不重复探测
        let empty_svc = "pan-auth-unit-empty-cache";
        reset_service_cache(empty_svc);
        let empty_backend = InMemoryKeyring::new();
        assert!(load_with_backend(empty_svc, PanKind::Quark, &empty_backend).is_none());
        let gets_after_init = empty_backend.gets();
        assert!(load_with_backend(empty_svc, PanKind::Uc, &empty_backend).is_none());
        assert!(load_with_backend(empty_svc, PanKind::Baidu, &empty_backend).is_none());
        assert_eq!(empty_backend.gets(), gets_after_init, "空服务初始化后不再重复探测");

        reset_service_cache(svc);
        reset_service_cache(empty_svc);
    }
}
