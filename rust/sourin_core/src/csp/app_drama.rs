//! TVBox AppDrama facade. The registered constructor executes the public
//! dispatch, bootstrap, catalog and selected-episode protocol through one
//! proxy-aware transport. Legacy pure crypto helpers remain for compatibility.
//! Note: runtime behavior is covered through this facade, not a second registry.

#[cfg(test)]
use std::time::Duration;

use async_trait::async_trait;
use serde_json::Value;

use super::{CspDetail, CspHome, CspList, CspPlay, CspSite};

/// 浏览器 UA（取 `site` 配置下发的 txt 用；那些是 CDN 上的静态文件）
#[cfg(test)]
const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
(KHTML, like Gecko) Chrome/151.0.0.0 Safari/537.36";

/// 单次请求预算
#[cfg(test)]
const REQ_BUDGET: Duration = Duration::from_secs(20);

#[path = "app_drama_protocol.rs"]
mod protocol;

pub struct AppDrama {
    protocol: protocol::ProtocolAppDrama,
    // 仅供测试回放配置下发与域名访问，正式请求由 protocol 负责。
    #[cfg(test)]
    client: super::http_context::CspHttpContext,
}

impl AppDrama {
    pub const CLASS: &'static str = "AppDrama";

    pub fn new() -> Self {
        #[cfg(test)]
        let client = super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
            .user_agent(UA)
            .timeout(REQ_BUDGET)
            // Unbound sites remain direct; the context applies the current app policy.
            .no_proxy()
        );
        Self { protocol: protocol::ProtocolAppDrama::new(), #[cfg(test)] client }
    }

    /// ext → 本次请求所需的要素（**缺一个都如实报错，不填默认值糊过去**）
    ///
    /// 返回 `ExtCfg`；字段名全部逐字来自 DEX（见文件头"ext 键"）。
    pub fn ext_of(ext: &str) -> Result<ExtCfg, String> {
        // ⚠️ 用 `serde_json::from_str` 而不是 `tvbox::parse_loose_json`：
        //   同包其它 csp 类（app_ly/app99）都是这个写法 —— 那才是本包的既有口径。
        //   `parse_loose_json` 属 `tvbox` 模块（TVBox 配置的宽松解析），
        //   csp 类**不依赖它**（会多一条跨模块耦合，与"类不许依赖宿主细节"同向）。
        let j: Value =
            serde_json::from_str(ext.trim()).map_err(|e| format!("ext 不是合法 JSON：{e}"))?;
        let get = |k: &str| {
            j.get(k)
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_string()
        };
        let cfg = ExtCfg {
            app_name: get("appName"),
            public_key: get("publicKey"),
            data_key: get("dataKey"),
            data_iv: get("dataIv"),
            pkg: get("pkg"),
            site: get("site"),
            version: get("version"),
            decrypt: get("decrypt"),
        };
        // ★ 逐项校验：**缺哪个报哪个**（本仓纪律：不许"看起来支持"）
        for (k, v) in [
            ("publicKey", &cfg.public_key),
            ("dataKey", &cfg.data_key),
            ("site", &cfg.site),
        ] {
            if v.is_empty() {
                return Err(format!(
                    "ext 缺少 `{k}`（AppDrama 的协议必须要它；配置里删掉就没法用）"
                ));
            }
        }
        Ok(cfg)
    }
}

/// ext 里与本类协议相关的字段（全部逐字来自 DEX 的 const-string）
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ExtCfg {
    pub app_name: String,
    pub public_key: String,
    pub data_key: String,
    pub data_iv: String,
    pub pkg: String,
    pub site: String,
    pub version: String,
    /// 保留配置中的原始字符串，不在这里推断该标记控制的协议分支。
    pub decrypt: String,
}

impl Default for AppDrama {
    fn default() -> Self {
        Self::new()
    }
}

// ═══════════════════════════════════════════════════════════════════════
//  纯函数部分（可离线测 —— 不碰网络）
// ═══════════════════════════════════════════════════════════════════════

/// 配置下发响应 → API 域。脱敏回放：`{"domain":"https://api.invalid","enabled":true}`。
///
/// # ★ `enabled` 为 false 时必须**如实报**，不许当"没内容"
/// ```text
/// 上游用它表达"这个站当前停用"。若把它当"空列表"，用户会以为"源没资源"，
/// 而真相是"上游自己关了" —— 那是把上游状态说成我们的解析结果（本项目最忌讳的形态）。
/// ```
pub fn parse_domain_dispatch(body: &str) -> Result<String, String> {
    let j: Value = serde_json::from_str(body.trim())
        .map_err(|e| format!("配置下发地址返回的不是合法 JSON（{e}）：{}", head(body)))?;
    let enabled = j.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true);
    let domain = j
        .get("domain")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    if domain.is_empty() {
        return Err(format!(
            "配置下发地址里没有 `domain` 字段（上游可能改了格式）：{}",
            head(body)
        ));
    }
    if !enabled {
        return Err(format!("上游把该站标为 enabled=false（站点自己停用）：{domain}"));
    }
    Ok(domain)
}

fn head(s: &str) -> String {
    let t: String = s.chars().take(120).collect();
    t.replace('\n', " ")
}

/// 仅对 ext URL 的非 ASCII 字节做百分号编码，保留路径、查询和片段分隔符。
pub fn encode_ext_url(url: &str) -> String {
    let mut out = String::with_capacity(url.len() + 16);
    for b in url.as_bytes() {
        // 保留/安全字符：原样（含 RFC3986 的 unreserved + gen-delims/sub-delims）
        let keep = b.is_ascii_alphanumeric()
            || matches!(
                *b,
                b'-' | b'_' | b'.' | b'~' | b'/' | b':' | b'?' | b'&' | b'=' | b'#' | b'%' | b'+' | b'@' | b'$' | b',' | b';' | b'!' | b'*' | b'\'' | b'(' | b')'
            );
        if keep {
            out.push(*b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

/// 按配置字符串的原始字节读取 dataKey，不对外观类似 Base64 的值进行二次解码。
pub fn data_key_raw(s: &str) -> Result<Vec<u8>, String> {
    let t = s.trim();
    if t.is_empty() {
        return Err("ext 的 dataKey 是空串".to_string());
    }
    let b = t.as_bytes().to_vec();
    // 给"不是 32 字节"的情况一个**明确**的话（而不是默默用长度不对的密钥，
    // 那会在解密阶段报出莫名其妙的 padding 错，把排查方向带偏）
    if !matches!(b.len(), 16 | 24 | 32) {
        return Err(format!(
            "ext 的 dataKey 形态不符：原串 {} 字符（{} 字节），不是 16/24/32 的 AES 密钥长度，\
也不是 base64（base64 解出来也不是合法长度）",
            t.chars().count(),
            b.len()
        ));
    }
    Ok(b)
}

/// 按十六进制读取 dataIv，兼容首位 O/o 与数字 0 混用的配置。
pub fn data_iv(s: &str) -> Result<Vec<u8>, String> {
    let t = s.trim();
    if t.is_empty() {
        return Err("ext 的 dataIv 是空串".to_string());
    }
    // ① 原样试（若上游给的是标准 hex）
    if let Ok(b) = hex_decode(t) {
        return Ok(b);
    }
    // ② 仅在首位兼容 O/o → 0。
    let mut fixed = t.to_string();
    if let Some(first) = fixed.chars().next() {
        if first == 'O' || first == 'o' {
            fixed.replace_range(0..1, "0");
            if let Ok(b) = hex_decode(&fixed) {
                return Ok(b);
            }
        }
    }
    Err(format!(
        "ext 的 dataIv 形态不符：{t}（既不是合法 hex，也不是「首位 O/o 当 0」可修的形态）"
    ))
}

/// 最小 hex 解码（不引依赖；只接受偶数长度 + 全 hex 字符）
fn hex_decode(s: &str) -> Result<Vec<u8>, String> {
    let b = s.as_bytes();
    if b.len() % 2 != 0 {
        return Err("奇数长度".to_string());
    }
    let mut out = Vec::with_capacity(b.len() / 2);
    let mut i = 0;
    while i < b.len() {
        let hi = hex_val(b[i]).ok_or_else(|| format!("非 hex 字符 '{}'", b[i] as char))?;
        let lo = hex_val(b[i + 1]).ok_or_else(|| format!("非 hex 字符 '{}'", b[i + 1] as char))?;
        out.push((hi << 4) | lo);
        i += 2;
    }
    Ok(out)
}

fn hex_val(c: u8) -> Option<u8> {
    match c {
        b'0'..=b'9' => Some(c - b'0'),
        b'a'..=b'f' => Some(c - b'a' + 10),
        b'A'..=b'F' => Some(c - b'A' + 10),
        _ => None,
    }
}

// 兼容旧版离线辅助函数；正式协议由 protocol 模块处理。

/// AES-256-**ECB**/PKCS7 加密（上游请求方向）
pub fn aes256_ecb_encrypt(key: &[u8], plain: &[u8]) -> Result<Vec<u8>, String> {
    use aes::cipher::{BlockEncrypt, KeyInit};
    if key.len() != 32 {
        return Err(format!(
            "AES-256 需要 32 字节密钥，给了 {} 字节",
            key.len()
        ));
    }
    let cipher = <aes::Aes256 as KeyInit>::new_from_slice(key)
        .map_err(|e| format!("构造 AES-256 失败：{e}"))?;
    let padded = pkcs7_pad(plain)?;
    let mut out = Vec::with_capacity(padded.len());
    for chunk in padded.chunks(16) {
        // chunks() 保证 16 的整数倍（pkcs7_pad 已补齐），这里直接拷进 Block
        let mut block = aes::cipher::Block::<aes::Aes256>::clone_from_slice(chunk);
        cipher.encrypt_block(&mut block);
        out.extend_from_slice(&block);
    }
    Ok(out)
}

/// AES-256-**ECB**/PKCS7 解密（上游响应方向）
pub fn aes256_ecb_decrypt(key: &[u8], cipher_text: &[u8]) -> Result<Vec<u8>, String> {
    use aes::cipher::{BlockDecrypt, KeyInit};
    if key.len() != 32 {
        return Err(format!(
            "AES-256 需要 32 字节密钥，给了 {} 字节",
            key.len()
        ));
    }
    if cipher_text.is_empty() || cipher_text.len() % 16 != 0 {
        return Err(format!(
            "密文长度必须是 16 的正整数倍（给了 {} 字节）—— 不是 AES 分组密文",
            cipher_text.len()
        ));
    }
    let cipher = <aes::Aes256 as KeyInit>::new_from_slice(key)
        .map_err(|e| format!("构造 AES-256 失败：{e}"))?;
    let mut out = Vec::with_capacity(cipher_text.len());
    for chunk in cipher_text.chunks(16) {
        let mut block = aes::cipher::Block::<aes::Aes256>::clone_from_slice(chunk);
        cipher.decrypt_block(&mut block);
        out.extend_from_slice(&block);
    }
    // 去 PKCS7 填充；填充不合法 ⇒ **如实报**（通常是密钥不对 —— 别掩盖成"空内容"）
    pkcs7_unpad(&out)
}

/// PKCS7 填充（分组 16）
fn pkcs7_pad(data: &[u8]) -> Result<Vec<u8>, String> {
    let mut out = data.to_vec();
    let pad = 16 - (data.len() % 16);
    // pad ∈ 1..=16（正好整块时补满 16）
    out.extend(std::iter::repeat(pad as u8).take(pad));
    Ok(out)
}

/// 去 PKCS7 填充；**不合法时如实报"密钥可能不对"**
///
/// ⚠️ 这一条很重要：密钥错时解出的填充几乎必然不合法。
///    若这里"悄悄返回空"或"忽略填充"，用户会看到"这个源没内容"，
///    而真相是"我们密钥错了" —— 那是本项目最忌讳的形态。
fn pkcs7_unpad(data: &[u8]) -> Result<Vec<u8>, String> {
    let Some(&last) = data.last() else {
        return Err("解密结果为空".to_string());
    };
    let pad = last as usize;
    if pad == 0 || pad > 16 || pad > data.len() {
        return Err(format!(
            "PKCS7 填充不合法（末字节 {pad}）⇒ 多半是「密钥不对」，不是上游没内容"
        ));
    }
    let cut = data.len() - pad;
    if data[cut..].iter().any(|&b| b as usize != pad) {
        return Err(format!(
            "PKCS7 填充字节不一致（应为 {pad}）⇒ 多半是「密钥不对」，不是上游没内容"
        ));
    }
    Ok(data[..cut].to_vec())
}

// ═══════════════════════════════════════════════════════════════════════
//  CspSite 实现
// ═══════════════════════════════════════════════════════════════════════

#[async_trait]
impl CspSite for AppDrama {
    fn class(&self) -> &'static str { Self::CLASS }
    fn set_http_context(&self, proxy: std::sync::Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.protocol.set_http_context(proxy.clone(), provider);
        #[cfg(test)]
        self.client.set_proxy(proxy, provider);
    }
    fn accepts_selected_episode_id(&self, id: &str) -> bool {
        self.protocol.accepts_selected_episode_id(id)
    }
    fn supports_search(&self) -> bool { self.protocol.supports_search() }
    fn needs_ext(&self) -> bool { self.protocol.needs_ext() }
    async fn home(&self, ext: &str) -> Result<CspHome, String> { self.protocol.home(ext).await }
    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        self.protocol.list(tid, page, ext).await
    }
    async fn search(&self, keyword: &str, page: u32, ext: &str) -> Result<CspList, String> {
        self.protocol.search(keyword, page, ext).await
    }
    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> { self.protocol.detail(id, ext).await }
    async fn play(&self, flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        self.protocol.play(flag, id, ext).await
    }
}

#[cfg(test)]
impl AppDrama {
    /// 仅回放本地配置下发及第二跳的 HTTP 状态。
    async fn get_text(&self, url: &str) -> Result<String, String> {
        let resp = self
            .client
            .client()?
            .get(url)
            .send()
            .await
            .map_err(|e| format!("请求失败（{url}）：{e}"))?;
        let status = resp.status();
        if !status.is_success() {
            return Err(format!("站点返回 HTTP {status}（{url}）"));
        }
        resp.text()
            .await
            .map_err(|e| format!("读取响应失败（{url}）：{e}"))
    }
}

// ═══════════════════════════════════════════════════════════════════════
//  ★ 本仓**无等价位**的上游行为（登记，不许静默丢掉）
// ═══════════════════════════════════════════════════════════════════════
//
// DEX 里 AppDrama 重写了 Spider 的 **全部 11 个标准 API**，其中三条在本仓**没有等价位**：
//
// ```text
// · `mProxy(Map) -> Object[]`        ⇒ 本批**明确不做**（Lead 裁定）。
//   上游语义：让类**自己接管某条流的本地代理响应**（返回本地代理端点的响应）。
//   为什么本仓不做：那是**宿主职责**（本仓有 `streamproxy`），
//   且与我们刚下的"类不许依赖宿主细节（crate::streamproxy/proxy）"**直接冲突**。
//   ⇒ 登记为**已知缺口**（不是"忘了"，是"有意不做，理由在此"）。
//
// · `loadPic(Map) -> Object[]`       ⇒ 本仓**不补契约位**（Lead 裁定）。
//   上游语义：让类**自己接管图片请求**（防盗链 Referer / 带 cookie 取图）。
//   本仓的等价位：**声明式** —— 把该站取图需要的头写进该源的 `cover_headers`，
//   由宿主 `home.rs` 的 `proxy_covers` **统一代取**。
//   ★ 这比"类自己接管"更好：类不该碰宿主代理细节（正是 Owner 要避免的耦合）。
//   ⚠️ 若某站取图**不只是固定头**（需要签名 / 多跳）⇒ **报 Lead**，不自己造。
//
// · `initApi(SpiderApi)`              ⇒ 本仓等价位 = **`ext` 机制**（`home(ext)/list(ext)`），不补。
//
// · `isVideoFormat(String) -> bool`  /  `manualVideoCheck() -> bool`
//   ⇒ 本仓**没有**对应行为位（播放器侧的格式判定/手工校验不在 `CspSite` 契约里）。
//     ⇒ 按 Lead 裁定："没有就**如实写未实现**，别自己造" ⇒ **登记在此，未实现**。
// ```
//
// # 为什么这些必须写在这里（而不是"反正用不到就不提"）
// ```text
// 本仓最忌讳"看起来支持"。上游有的行为我方没有 ⇒ 必须**留下痕迹**，
// 否则下一个人会以为"这个类已经全量对齐上游了"。
// ```

crate::csp::register_site!(AppDrama);

#[cfg(test)]
#[path = "app_drama_proxy_tests.rs"]
mod proxy_tests;

#[cfg(test)]
mod tests {
    use super::*;

    // 脱敏回放：只使用合成配置、保留域名和本机临时端口。
    const SAMPLE_A: &str = "QUFBQUFBQUFBQUFBQUFBQUFBQUFBQQ==";
    const SAMPLE_B: &str = "QkJCQkJCQkJCQkJCQkJCQkJCQkJCQg==";
    const SAMPLE_C: &str = "Q0NDQ0NDQ0NDQ0NDQ0NDQ0NDQ0NDQw==";

    #[test]
    fn ext_parses_synthetic_subscription() {
        let ext = serde_json::json!({
            "appName": "回放应用", "publicKey": "fixture-public", "dataKey": SAMPLE_A,
            "dataIv": "0123456789abcdef0123456789abcdef", "pkg": "invalid.fixture.drama", "host": "",
            "site": "https://dispatch.invalid/drama.json", "version": "1.0.0", "decrypt": "0"
        });
        let c = AppDrama::ext_of(&ext.to_string()).expect("合成配置应能解析");
        assert_eq!(c.app_name, "回放应用");
        assert_eq!(c.pkg, "invalid.fixture.drama");
        assert_eq!(c.decrypt, "0");
        assert_eq!(c.site, "https://dispatch.invalid/drama.json");
    }

    #[test]
    fn ext_missing_key_names_the_missing_one() {
        // ★ 缺哪个报哪个（不许笼统"ext 不合法"）
        let err = AppDrama::ext_of(r#"{"appName":"x","dataKey":"k","site":"s"}"#).unwrap_err();
        assert!(err.contains("publicKey"), "必须点名缺的是 publicKey：{err}");
        let err2 = AppDrama::ext_of(r#"{"publicKey":"p","dataKey":"k"}"#).unwrap_err();
        assert!(err2.contains("site"), "必须点名缺的是 site：{err2}");
    }

    #[test]
    fn domain_dispatch_parses_synthetic_bodies() {
        let body = r#"{
  "domain": "https://api.invalid",
  "enabled": true
}"#;
        assert_eq!(parse_domain_dispatch(body).unwrap(), "https://api.invalid");
        assert_eq!(
            parse_domain_dispatch(r#"{"domain":"https://backup.invalid","enabled":true}"#).unwrap(),
            "https://backup.invalid"
        );
    }

    #[test]
    fn domain_dispatch_disabled_is_reported_not_empty() {
        // ★ `enabled:false` 必须**如实报"上游停用"**，不许当"空列表"（那会把上游状态说成我们的解析结果）
        let err = parse_domain_dispatch(r#"{"domain":"https://disabled.invalid","enabled":false}"#)
            .unwrap_err();
        assert!(err.contains("enabled=false"), "要点名是上游停用：{err}");
        assert!(err.contains("停用"), "要说清是站点自己关了：{err}");
    }

    #[test]
    fn domain_dispatch_without_domain_reports_reason() {
        let err = parse_domain_dispatch(r#"{"enabled":true}"#).unwrap_err();
        assert!(err.contains("domain"), "缺 domain 要报明确原因：{err}");
    }

    // ── dataKey / dataIv：两条都由**判别实验**得出，不是猜 ──────────

    #[test]
    fn data_key_is_32_chars_as_bytes_not_base64() {
        // ★ 反空真：先证明这个串**确实存在且是 32 字符**
        let raw = SAMPLE_A;
        assert_eq!(raw.chars().count(), 32, "前置：合成样本的 dataKey 是 32 字符");

        let k = data_key_raw(raw).expect("32 字符应当可用");
        assert_eq!(k.len(), 32, "⇒ 32 字节 = AES-256");
        assert_eq!(k.as_slice(), raw.as_bytes());

        // ★ 反证：base64 读法**不成立**（解出 22 字节，不是合法 AES 长度）
        //   —— 这条把"为什么不用 base64"钉成可验证的事实，而不是注释里的说法
        let b64_len = base64_decode_len_rough(raw);
        assert_eq!(b64_len, 22, "前置：base64 解出来是 22 字节");
        assert!(
            !matches!(b64_len, 16 | 24 | 32),
            "★ 22 不是任何合法 AES 密钥长度 ⇒ base64 读法自证不成立（这就是选 32 字节原样的依据）"
        );
    }

    /// 只算 base64 解码后的长度（够用即可 —— 用于上面那条"排除 base64 读法"的断言）
    fn base64_decode_len_rough(s: &str) -> usize {
        let t = s.trim_end_matches('=');
        t.len() * 3 / 4
    }

    #[test]
    fn data_key_rejects_non_aes_length() {
        // ★ 长度不对时给**明确**的话（不许默默用错长度密钥 ⇒ 会在解密阶段报 padding 错，带偏排查方向）
        let err = data_key_raw("short").unwrap_err();
        assert!(err.contains("不是 16/24/32"), "要点明长度不符：{err}");
        assert!(err.contains("形态不符"), "要说这是**形态**问题：{err}");
    }

    #[test]
    fn data_iv_accepts_letter_o_as_zero() {
        // 只有首字符使用字母 O，其他位置均为标准十六进制。
        let raw = "O123456789abcdef0123456789abcdef";
        assert_eq!(raw.chars().count(), 32);

        let bad: Vec<usize> = raw
            .char_indices()
            .filter(|(_, c)| !c.is_ascii_hexdigit())
            .map(|(i, _)| i)
            .collect();
        assert_eq!(bad, vec![0], "★ 前置：**只有第 0 位**不是 hex 字符（这是判别的关键）");

        let iv = data_iv(raw).expect("首位 O 当 0 应能解出来");
        assert_eq!(iv.len(), 16, "★ 16 字节 = 正好 AES 块长（这是'读法对'的证据）");
        assert_eq!(iv[0], 0x01);
    }

    #[test]
    fn data_iv_plain_hex_still_works() {
        // 不能为了容错把**标准 hex** 弄坏（上游将来换成规范值也必须能读）
        let iv = data_iv("0123456789abcdef0123456789abcdef").expect("标准 hex 必须可用");
        assert_eq!(iv.len(), 16);
        assert_eq!(iv[0], 0x01);
    }

    #[test]
    fn data_iv_rejects_garbage_without_blaming_upstream() {
        let err = data_iv("zzzz").unwrap_err();
        assert!(err.contains("形态不符"), "要说形态不符：{err}");
        // ★ 不许把自己的读法问题说成"上游数据有问题"（本批已栽过好几次）
        assert!(
            !err.contains("上游数据"),
            "★ 不许把'我方读法'说成'上游数据有问题'：{err}"
        );
    }

    // ── ext URL 编码（Lead 裁定 (a)：本文件内部实现）────────────────

    #[test]
    fn ext_url_encodes_chinese_path() {
        let raw = "https://config.invalid/rules/示例配置.json";
        let enc = encode_ext_url(raw);
        // 前置：原文**确实含非 ASCII**（否则本测试是在验一个不需要编码的串）
        assert!(
            raw.bytes().any(|b| b >= 0x80),
            "前置：这条 URL 必须含非 ASCII 字节"
        );
        assert!(
            !enc.bytes().any(|b| b >= 0x80),
            "★ 编码后必须**全 ASCII**（否则还是会 404）：{enc}"
        );
        assert!(
            enc.contains("%E7%A4%BA%E4%BE%8B%E9%85%8D%E7%BD%AE"),
            "中文必须被逐字节 %XX 编码：{enc}"
        );
    }

    #[test]
    fn ext_url_keeps_structure_intact() {
        // ★ 反证：不能把 scheme/host/query 的分隔符也编掉（那就直接坏了）
        let enc = encode_ext_url("https://config.invalid/x?k=v&p=1#f");
        assert!(enc.starts_with("https://"), "scheme 不许被破坏：{enc}");
        assert!(enc.contains("config.invalid/x"), "host/path 的 ASCII 部分原样：{enc}");
        assert!(enc.contains("?k=v&p=1#f"), "query/fragment 的分隔符原样：{enc}");
    }

    #[test]
    fn ext_url_ascii_url_is_unchanged() {
        // ★ 对**本来就没问题**的 URL 不许改动（否则是引入回归）
        let u = "https://config.invalid/plain/rules.json";
        assert_eq!(encode_ext_url(u), u);
    }

    // ── 卡点必须**如实报**（Lead 交付目标的那一条）──────────────────

    #[tokio::test]
    async fn malformed_configuration_and_unsigned_selection_fail_without_empty_success() {
        let site = AppDrama::new();
        for result in [
            site.home("{}").await.map(|_| ()),
            site.list("cat", 1, "{}").await.map(|_| ()),
            site.search("query", 1, "{}").await.map(|_| ()),
            site.detail("41", "{}").await.map(|_| ()),
        ] {
            let error = result.expect_err("invalid configuration cannot become empty content");
            assert!(error.starts_with("parse:"), "{error}");
            assert!(!error.contains("尚未打通"));
        }
        let error = site.play("", "unissued-recipe", "{}").await.unwrap_err();
        assert!(error.starts_with("unsupported:"));
    }

    #[test]
    fn implemented_search_and_required_configuration_match_default_protocol() {
        let site = AppDrama::new();
        assert!(site.supports_search());
        assert!(site.needs_ext());
        assert!(site.accepts_selected_episode_id("app-drama:v2|issued-opaque-token"));
        assert!(!site.accepts_selected_episode_id("41"));
    }

    #[test]
    fn class_name_matches_api_literal() {
        // 注册键必须与配置里 `api` 的后半段**逐字**一致（大小写敏感）
        assert_eq!(AppDrama::CLASS, "AppDrama");
    }

    #[test]
    fn decrypt_flag_is_parsed_and_known_unused() {
        // ★ 这条守"**不静默丢字段**"：decrypt 被解析出来（值逐字保留），
        //   但本卡**没有用它** —— 用一个断言把这个事实钉住，
        //   免得下一个人以为"它已经接上了"。
        let zero = AppDrama::ext_of(
            r#"{"publicKey":"p","dataKey":"fixture-a","site":"https://dispatch.invalid/a","decrypt":"0"}"#,
        )
        .unwrap();
        assert_eq!(zero.decrypt, "0", "逐字保留（含字符串形态，不是 bool）");
        let one = AppDrama::ext_of(
            r#"{"publicKey":"p","dataKey":"fixture-b","site":"https://dispatch.invalid/b","decrypt":"1"}"#,
        )
        .unwrap();
        assert_eq!(one.decrypt, "1");
        // 两份配置必须原样保留各自的字符串标记。
        assert_ne!(zero.decrypt, one.decrypt, "前置：0 与 1 必须不同");
        // ⚠️ 本卡**未使用**它（见 ExtCfg::decrypt 的注释）。这条断言不检查"用了没有"
        //   ——那是编译期事实（当前全仓无其它读取点），写成运行时断言会是恒真。
        //   这里只钉"解析正确"，把"未使用"写在字段注释里留痕。
    }

    // ── AES-256-ECB（★ 本段**不需要 RSA** ⇒ 是**可离线验证的真实现**）────

    #[test]
    fn aes_ecb_roundtrip_is_self_consistent() {
        // ★ 这是本卡最强的"真验证"：加解密**互逆**，完全离线可钉
        //   （不依赖"端点通了"——那是端到端，这里验的是**原语正确性**）
        let key = data_key_raw(SAMPLE_A).unwrap();
        assert_eq!(key.len(), 32, "前置：AES-256 密钥必须 32 字节");

        for plain in [
            &b""[..],
            b"a",
            b"exactly16bytes!!",           // 正好一块
            b"a longer payload that spans several AES blocks",
        ] {
            let ct = aes256_ecb_encrypt(&key, plain).expect("加密必须成功");
            assert_eq!(ct.len() % 16, 0, "密文必须是 16 的整数倍");
            assert!(ct.len() > plain.len(), "PKCS7 总会补至少 1 字节");
            let back = aes256_ecb_decrypt(&key, &ct).expect("解密必须成功");
            assert_eq!(back, plain.to_vec(), "★ 加解密必须互逆（原语正确性的硬证据）");
        }
    }

    #[test]
    fn aes_ecb_matches_known_vector() {
        // ★ 反空真 + **外部标准向量**：用 NIST AES-256 已知答案（KAT）钉住实现
        //   ---- AES-256, key=0x00*32, plaintext=0x00*16, ECB 模式 ----
        //   FIPS-197 / NIST SP800-38A 的标准答案：
        let key = [0u8; 32];
        let pt = [0u8; 16];
        let ct = aes256_ecb_encrypt(&key, &pt).expect("加密");
        // 注意：ECB 无填充时不会补；这里明文正好一块 ⇒ PKCS7 会**补满 16 字节**，
        // 所以密文是 2 块。取**第一块**与 NIST 向量比（第一块就是纯 ECB(零块)）。
        let first_block = &ct[..16];
        let want = [
            0xdc, 0x95, 0xc0, 0x78, 0xa2, 0x40, 0x89, 0x89, 0xad, 0x48, 0xa2, 0x14, 0x92, 0x84,
            0x20, 0x87,
        ];
        assert_eq!(
            first_block,
            &want,
            "★ 第一块必须等于 NIST AES-256 零块 KAT（这是**外部标准**，不是我自证的）"
        );
    }

    #[test]
    fn aes_rejects_wrong_key_length() {
        let err = aes256_ecb_encrypt(&[0u8; 16], b"x").unwrap_err();
        assert!(err.contains("32"), "AES-256 要 32 字节：{err}");
        let err2 = aes256_ecb_decrypt(&[0u8; 8], &[0u8; 16]).unwrap_err();
        assert!(err2.contains("32"), "{err2}");
    }

    #[test]
    fn aes_decrypt_rejects_non_block_ciphertext() {
        let key = [0u8; 32];
        let err = aes256_ecb_decrypt(&key, &[0u8; 15]).unwrap_err();
        assert!(err.contains("16"), "密文长度必须是 16 的倍数：{err}");
        assert!(err.contains("不是 AES 分组密文"), "要点明这不是分组密文：{err}");
    }

    #[test]
    fn aes_wrong_key_reports_key_problem_not_empty() {
        // ★★ 关键纪律：**密钥错**时解出的填充几乎必然不合法。
        //   若这里"悄悄返回空"，用户会看到"这个源没内容"，而真相是"我们密钥错了"。
        let right = data_key_raw(SAMPLE_A).unwrap();
        let wrong = data_key_raw(SAMPLE_B).unwrap();
        // 前置：两把钥匙**确实不同**（否则这条测不出东西）
        assert_ne!(right, wrong, "前置：两把不同源的 dataKey 必须不同");

        let ct = aes256_ecb_encrypt(&right, b"some upstream json payload").unwrap();
        match aes256_ecb_decrypt(&wrong, &ct) {
            // 极小概率填充恰好合法（16 字节块随机通过率 ~1/256 的上界）——
            // 那时**必须**是"内容乱码"而不是"干净原文"，下面 assert 会抓到
            Ok(v) => assert_ne!(v, b"some upstream json payload".to_vec(), "★ 错钥匙不许解出正确原文"),
            Err(e) => {
                assert!(
                    e.contains("密钥不对"),
                    "★ 错钥匙的报错必须**指向密钥**，不许含糊：{e}"
                );
                assert!(
                    !e.contains("上游") || e.contains("不是上游没内容"),
                    "★ 不许把'我们密钥错'说成'上游没内容'：{e}"
                );
            }
        }
    }

    #[test]
    fn aes_keys_from_distinct_fixtures_differ() {
        let a = data_key_raw(SAMPLE_A).unwrap();
        let b = data_key_raw(SAMPLE_B).unwrap();
        let c = data_key_raw(SAMPLE_C).unwrap();
        assert_eq!((a.len(), b.len(), c.len()), (32, 32, 32));
        assert_ne!(a, b);
        assert_ne!(b, c);
        assert_ne!(a, c);
    }

    #[tokio::test]
    async fn domain_dispatch_replays_both_hops_and_upstream_failure() {
        use axum::{http::StatusCode, routing::get, Router};

        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let mut app = Router::new()
            .route("/first", get(|| async { "first" }))
            .route("/second", get(|| async { "second" }))
            .route("/unavailable", get(|| async { StatusCode::BAD_GATEWAY }));
        let targets = ["first", "second", "unavailable"];
        for target in targets {
            let body = serde_json::json!({"domain": format!("{base}/{target}"), "enabled": true});
            app = app.route(&format!("/dispatch/{target}"), get(move || async move { body.to_string() }));
        }
        let server = tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let site = AppDrama::new();
        for target in targets {
            let url = encode_ext_url(&format!("{base}/dispatch/{target}"));
            let body = site.get_text(&url).await.unwrap();
            let domain = parse_domain_dispatch(&body).unwrap();
            assert_eq!(domain, format!("{base}/{target}"));
            let response = site.get_text(&encode_ext_url(&domain)).await;
            if target == "unavailable" {
                assert!(response.unwrap_err().contains("HTTP 502"));
            } else {
                assert_eq!(response.unwrap(), target);
            }
        }
        server.abort();
    }
}

#[cfg(test)]
#[path = "app_drama_protocol_behavior_tests.rs"]
mod protocol_behavior_tests;

#[cfg(test)]
#[path = "app_drama_empty_page_tests.rs"]
mod empty_page_tests;
