//! AppLY 专辑模板：ext 为 HTTP(S) 基址或含 url/host/base 的 JSON 配置。
//! 相对封面按 coverBase（也可用 picPrefix）解析，未指定时使用站点基址。

use async_trait::async_trait;
use reqwest::Url;
use serde_json::{json, Value};

use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

const P_HOME: &str = "/API_ROP/page/setinf/get";
const P_LIST: &str = "/API_ROP/search/album/list";
const P_DETAIL: &str = "/API_ROP/album/res/list";
const P_PLAY: &str = "/API_ROP/play/get/playurl";

/// 两个 JSON App 模板使用相同的本地地址校验；不会把 ext 作为远程配置下载。
pub(super) struct AppEndpoints {
    pub(super) api: Url,
    pub(super) covers: Url,
}

impl AppEndpoints {
    pub(super) fn parse(ext: &str) -> Result<Self, String> {
        const INVALID: &str = "App 模板待配置：请在 ext 中提供有效的 HTTP(S) 站点地址";
        let ext = ext.trim();
        let config: Value = if ext.starts_with('{') {
            serde_json::from_str(ext).map_err(|_| INVALID)?
        } else {
            Value::String(ext.to_owned())
        };
        let raw = config.as_str().or_else(|| {
            ["url", "host", "base", "baseUrl", "api"]
                .iter().find_map(|key| config.get(*key)).and_then(Value::as_str)
        });
        let api = raw.and_then(Self::directory).ok_or(INVALID)?;
        let covers = match config.get("coverBase").or_else(|| config.get("picPrefix")) {
            Some(value) => value.as_str().and_then(Self::directory).ok_or(INVALID)?,
            None => api.clone(),
        };
        Ok(Self { api, covers })
    }

    fn directory(raw: &str) -> Option<Url> {
        let raw = raw.trim();
        let (scheme, rest) = raw.split_once("://")?;
        let authority = rest.split('/').next()?;
        // Url::parse 会修复缺失的斜杠、折叠反斜杠，不能将错误配置改写为另一个主机。
        if !matches!(scheme.to_ascii_lowercase().as_str(), "http" | "https")
            || authority.is_empty() || authority.contains('@') || raw.contains(['\\', '?', '#'])
            || raw.chars().any(|c| c.is_control() || c.is_whitespace()) {
            return None;
        }
        let url = Url::parse(&format!("{}/", raw.trim_end_matches('/'))).ok()?;
        url.host_str()?;
        Some(url)
    }

    pub(super) fn resource(base: &Url, value: Option<&str>) -> Option<String> {
        let raw = value?.trim();
        if raw.is_empty() { return None; }
        let url = base.join(raw).ok()?;
        if !matches!(url.scheme(), "http" | "https") || url.host_str().is_none()
            || !url.username().is_empty() || url.password().is_some() {
            return None;
        }
        Some(url.to_string())
    }
}

/// 分类参数始终是数组，空分类表示不限定。
pub fn sect_json(tid: &str) -> Value {
    if tid.trim().is_empty() {
        json!([])
    } else {
        json!([tid.trim()])
    }
}

pub fn ensure_ok<'a>(v: &'a Value, what: &str) -> Result<&'a Value, String> {
    match v.get("code").and_then(|c| c.as_i64()) {
        Some(10000000) => Ok(v),
        Some(c) => Err(format!(
            "上游 {what} 返回 code={c}（text={}）",
            v.get("text").and_then(|t| t.as_str()).unwrap_or("")
        )),
        None => Err(format!(
            "上游 {what} 响应里没有 code 字段（可能被拦或改协议了）"
        )),
    }
}

/// 首页分类：`sects[]` → `{code,name}`；**0 条 ⇒ Err**
pub fn cats_of(v: &Value) -> Result<Vec<CspCategory>, String> {
    ensure_ok(v, "首页")?;
    let arr = v
        .get("sects")
        .and_then(|s| s.as_array())
        .ok_or_else(|| "上游首页响应里没有 sects（键名可能变了）".to_string())?;
    let out: Vec<CspCategory> = arr
        .iter()
        .filter_map(|o| {
            let id = o.get("code").and_then(|c| c.as_str())?.to_string();
            let name = o.get("name").and_then(|c| c.as_str())?.to_string();
            if id.is_empty() || name.is_empty() {
                return None;
            }
            Some(CspCategory { id, name })
        })
        .collect();
    if out.is_empty() {
        return Err(format!(
            "上游首页 sects 解析出 0 个分类（sects 有 {} 项）",
            arr.len()
        ));
    }
    Ok(out)
}

/// 列表：`pb.dataList[]` → 条目；**0 条 ⇒ Err**
pub fn items_of(v: &Value, what: &str, covers: &Url) -> Result<Vec<CspItem>, String> {
    ensure_ok(v, what)?;
    let pb = v
        .get("pb")
        .ok_or_else(|| format!("上游 {what} 响应里没有 pb（键名可能变了）"))?;
    let arr = pb
        .get("dataList")
        .and_then(|x| x.as_array())
        .ok_or_else(|| format!("上游 {what} 的 pb 里没有 dataList"))?;
    let out: Vec<CspItem> = arr
        .iter()
        .filter_map(|o| {
            let id = o.get("code").and_then(|c| c.as_str())?.to_string();
            let title = o.get("name").and_then(|c| c.as_str())?.to_string();
            if id.is_empty() || title.is_empty() {
                return None;
            }
            Some(CspItem {
                id,
                title,
                cover: AppEndpoints::resource(covers, o.get("img").and_then(|x| x.as_str())),
                subtitle: o
                    .get("publishTime")
                    .and_then(|x| x.as_str())
                    .filter(|s| !s.is_empty())
                    .map(String::from),
            })
        })
        .collect();
    if out.is_empty() {
        return Err(format!(
            "上游 {what} 的 pb.dataList 解析出 0 条（dataList 有 {} 项）",
            arr.len()
        ));
    }
    Ok(out)
}

/// 总页数（`pb.totalPage`）—— 只在确实是个正数时才给
pub fn page_count_of(v: &Value) -> Option<u32> {
    v.get("pb")
        .and_then(|p| p.get("totalPage"))
        .and_then(|x| x.as_i64())
        .filter(|n| *n > 0)
        .map(|n| n as u32)
}

/// 详情：`album` + `pb.dataList[]`（每项是一"集"，code 是取流要用的 resCode）
pub fn detail_of(v: &Value, id: &str, covers: &Url) -> Result<CspDetail, String> {
    ensure_ok(v, "详情")?;
    let album = v
        .get("album")
        .ok_or_else(|| "上游详情响应里没有 album".to_string())?;
    let title = album
        .get("name")
        .and_then(|x| x.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(id)
        .to_string();
    let arr = v
        .get("pb")
        .and_then(|p| p.get("dataList"))
        .and_then(|x| x.as_array())
        .ok_or_else(|| "上游详情的 pb 里没有 dataList（剧集列表）".to_string())?;
    let mut eps: Vec<CspEpisode> = Vec::new();
    for (i, o) in arr.iter().enumerate() {
        let Some(code) = o.get("code").and_then(|c| c.as_str()).filter(|s| !s.is_empty()) else {
            continue;
        };
        let name = o
            .get("name")
            .and_then(|c| c.as_str())
            .filter(|s| !s.is_empty())
            .map(String::from)
            .unwrap_or_else(|| format!("第{}集", i + 1));
        eps.push(CspEpisode {
            id: code.to_string(),
            title: name,
            flag: "在线播放".to_string(),
        });
    }
    if eps.is_empty() {
        return Err(format!(
            "上游详情 {id} 的 pb.dataList 解析出 0 集（有 {} 项）",
            arr.len()
        ));
    }
    Ok(CspDetail {
        id: id.to_string(),
        title,
        cover: AppEndpoints::resource(covers, album.get("img").and_then(|x| x.as_str())),
        description: album
            .get("des")
            .or_else(|| album.get("description"))
            .and_then(|x| x.as_str())
            .filter(|s| !s.is_empty())
            .map(String::from),
        episodes: eps,
    })
}

/// 取流：`playres.playurl`；空 ⇒ Err
pub fn play_url_of(v: &Value) -> Result<String, String> {
    ensure_ok(v, "取流")?;
    v.get("playres")
        .and_then(|p| p.get("playurl"))
        .and_then(|x| x.as_str())
        .filter(|s| !s.is_empty())
        .map(String::from)
        .ok_or_else(|| "上游取流响应里没有 playres.playurl（该集可能无源）".to_string())
}

pub struct AppLY {
    client: super::http_context::CspHttpContext,
}

impl AppLY {
    pub const CLASS: &'static str = "AppLY";

    pub fn new() -> Self {
        let client = super::http_context::CspHttpContext::new(|| {
            reqwest::Client::builder()
                // Ignore environment proxies; CspHttpContext applies app policy.
                .no_proxy()
                .timeout(std::time::Duration::from_secs(20))
        });
        Self { client }
    }

    async fn post_json(&self, base: &Url, path: &str, body: &Value) -> Result<Value, String> {
        let url = base.join(path.trim_start_matches('/')).map_err(|_| "AppLY 请求路径无效")?;
        self.client.check_url(url.as_str())?;
        let resp = self
            .client
            .client()?
            .post(url.as_str())
            .header(reqwest::header::CONTENT_TYPE, "application/json;charset=utf-8")
            .header(reqwest::header::USER_AGENT, "okhttp/3.9.1")
            .header(reqwest::header::ACCEPT, "*/*")
            .body(body.to_string())
            .send()
            .await
            .map_err(|e| format!("请求上游失败：{}", e.without_url()))?;
        let status = resp.status();
        let text = resp
            .text()
            .await
            .map_err(|e| format!("读取上游响应失败：{}", e.without_url()))?;
        if !status.is_success() {
            let head = text.chars().take(120).collect::<String>();
            return Err(format!("上游返回 HTTP {status}：{head}"));
        }
        serde_json::from_str(&text).map_err(|e| {
            format!(
                "上游响应不是合法 JSON：{e}；前 120 字：{}",
                text.chars().take(120).collect::<String>()
            )
        })
    }
}

impl Default for AppLY {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl CspSite for AppLY {
    fn set_http_context(&self, proxy: std::sync::Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(proxy, provider);
    }

    fn class(&self) -> &'static str {
        Self::CLASS
    }

    fn needs_ext(&self) -> bool { true }

    fn validate_config(&self, ext: &str) -> Result<(), String> {
        AppEndpoints::parse(ext).map(|_| ())
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let cfg = AppEndpoints::parse(ext)?;
        let v = self.post_json(&cfg.api, P_HOME, &json!({"leastNum": "0"})).await?;
        Ok(CspHome { categories: cats_of(&v)?, items: Vec::new() })
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let cfg = AppEndpoints::parse(ext)?;
        let sect = sect_from_ext(ext).unwrap_or_else(|| tid.to_string());
        let body = json!({
            "cur": page.to_string(),
            "pageSize": "20",
            "sect": sect_json(&sect),
        });
        let v = self.post_json(&cfg.api, P_LIST, &body).await?;
        Ok(CspList {
            items: items_of(&v, "分类列表", &cfg.covers)?,
            page,
            page_count: page_count_of(&v),
            total: v
                .get("pb")
                .and_then(|p| p.get("totalCount"))
                .and_then(|x| x.as_u64()),
        })
    }

    async fn search(&self, _kw: &str, _page: u32, ext: &str) -> Result<CspList, String> {
        self.validate_config(ext)?;
        Err("AppLY 不支持搜索".to_string())
    }

    fn supports_search(&self) -> bool {
        false
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        let cfg = AppEndpoints::parse(ext)?;
        let body = json!({
            "albumCode": id,
            "cur": "1",
            "pageSize": "2147483647",
            "selectFlag": "0",
        });
        let v = self.post_json(&cfg.api, P_DETAIL, &body).await?;
        detail_of(&v, id, &cfg.covers)
    }

    async fn play(&self, _flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        let cfg = AppEndpoints::parse(ext)?;
        let v = self.post_json(&cfg.api, P_PLAY, &json!({"resCode": id})).await?;
        let url = AppEndpoints::resource(&cfg.api, Some(&play_url_of(&v)?))
            .ok_or("AppLY 播放地址无效")?;
        Ok(vec![CspPlay {
            url,
            headers: vec![("User-Agent".to_string(), "okhttp/3.9.1".to_string())],
            label: Some("在线播放".to_string()),
        }])
    }
}

/// 读取配置中可选的分类筛选，不能代替站点地址。
pub fn sect_from_ext(ext: &str) -> Option<String> {
    let t = ext.trim();
    if t.is_empty() {
        return None;
    }
    for seg in t.split(['&', '?', '{', '}', '"', ',']) {
        if let Some(rest) = seg.trim().strip_prefix("sect=") {
            let v = rest.trim();
            if !v.is_empty() && v != "[]" && !v.starts_with('%') {
                return Some(v.to_string());
            }
        }
    }
    None
}

crate::csp::register_site!(AppLY);

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    /// ★★ 成功码是 `10000000`（**不是** 200）—— 拿 200 判成功会全盘失灵
    ///
    /// 注入：把 `ensure_ok` 里的 `Some(10000000)` 改成 `Some(200)` ⇒ 本条立刻红。
    fn success_code_is_ten_million_not_two_hundred() {
        let ok: Value = serde_json::from_str(
            r#"{"code":10000000,"text":"成功","sects":[{"code":"zaobang","name":"枣梆"}]}"#,
        )
        .unwrap();
        ensure_ok(&ok, "首页").expect("★ 10000000 才是成功码");

        let http_ok: Value = serde_json::from_str(r#"{"code":200}"#).unwrap();
        assert!(ensure_ok(&http_ok, "首页").is_err(), "★ code:200 不是本站的成功码");

        // 实测的两条真实失败
        let bad_hdr: Value = serde_json::from_str(
            r#"{"streamNo":null,"code":10000008,"text":"请求被拒绝，非法头信息"}"#,
        )
        .unwrap();
        let e = ensure_ok(&bad_hdr, "首页").expect_err("★ 非法头必须 Err");
        assert!(e.contains("10000008"), "{e}");
        assert!(e.contains("非法头信息"), "要把上游 text 带出来：{e}");

        let unknown: Value =
            serde_json::from_str(r#"{"streamNo":"x","code":10000010,"text":"未知错误"}"#).unwrap();
        assert!(ensure_ok(&unknown, "详情").is_err(), "★ 10000010 也必须 Err");

        let no_code: Value = serde_json::from_str(r#"{"ok":true}"#).unwrap();
        let e2 = ensure_ok(&no_code, "首页").expect_err("★ 缺 code 必须 Err");
        assert!(e2.contains("没有 code"), "{e2}");
    }

    #[test]
    /// ★★ `sect` **必须是 JSON 数组**（实测：给字符串 ⇒ 上游 HTTP 400）
    ///
    /// 注入：把 `sect_json` 改成恒 `json!("")` ⇒ 本条红。
    fn sect_must_be_a_json_array() {
        assert_eq!(sect_json(""), json!([]), "★ 空 tid ⇒ 空数组（不是空串）");
        assert_eq!(sect_json("zaobang"), json!(["zaobang"]));
        assert_eq!(sect_json("  yuju  "), json!(["yuju"]), "要去空白");
        // 判据：它**不是**字符串
        assert!(!sect_json("zaobang").is_string(), "★ 不能是字符串（上游会 400）");
        assert!(sect_json("").is_array());
    }

    #[test]
    /// ★★ 反空真：分类/条目/剧集/取流 任一解析出 0 条 ⇒ **必须 Err**
    ///
    /// 注入：删掉任意一个 `is_empty()` 分支的 Err ⇒ 对应断言红。
    fn empty_parses_are_errors() {
        let covers = Url::parse("http://127.0.0.1/images/").unwrap();
        // 分类：sects 缺失 / 空 / 项缺字段
        let no_sects: Value = serde_json::from_str(r#"{"code":10000000}"#).unwrap();
        assert!(cats_of(&no_sects).is_err());
        let empty: Value = serde_json::from_str(r#"{"code":10000000,"sects":[]}"#).unwrap();
        let e = cats_of(&empty).expect_err("★ 0 分类必须 Err");
        assert!(e.contains("0 个分类"), "{e}");
        let junk: Value =
            serde_json::from_str(r#"{"code":10000000,"sects":[{"foo":1}]}"#).unwrap();
        assert!(cats_of(&junk).is_err(), "★ 取不出 code/name 也必须 Err");

        // 条目
        let no_pb: Value = serde_json::from_str(r#"{"code":10000000}"#).unwrap();
        let e2 = items_of(&no_pb, "分类列表", &covers).expect_err("★ 没有 pb 必须 Err");
        assert!(e2.contains("pb"), "{e2}");
        let empty_pb: Value =
            serde_json::from_str(r#"{"code":10000000,"pb":{"dataList":[]}}"#).unwrap();
        assert!(items_of(&empty_pb, "分类列表", &covers).is_err(), "★ 0 条必须 Err");

        // 剧集
        let no_ep: Value = serde_json::from_str(
            r#"{"code":10000000,"album":{"name":"x"},"pb":{"dataList":[]}}"#,
        )
        .unwrap();
        let e3 = detail_of(&no_ep, "1", &covers).expect_err("★ 0 集必须 Err");
        assert!(e3.contains("0 集"), "{e3}");

        // 取流
        let no_url: Value =
            serde_json::from_str(r#"{"code":10000000,"playres":{"playurl":""}}"#).unwrap();
        let e4 = play_url_of(&no_url).expect_err("★ 空 url 必须 Err");
        assert!(e4.contains("playurl"), "{e4}");
    }

    #[test]
    fn configured_covers_follow_url_semantics() {
        let cfg = AppEndpoints::parse(r#"{"host":"http://127.0.0.1/api","picPrefix":"https://127.0.0.1/images"}"#).unwrap();
        let pic = |img| AppEndpoints::resource(&cfg.covers, img);
        assert_eq!(pic(Some("http://127.0.0.1/b.jpg")).as_deref(), Some("http://127.0.0.1/b.jpg"));
        assert_eq!(pic(Some("rel/b.jpg")).as_deref(), Some("https://127.0.0.1/images/rel/b.jpg"));
        assert_eq!(pic(Some("/b.jpg")).as_deref(), Some("https://127.0.0.1/b.jpg"));
        assert_eq!(pic(Some("file:///b.jpg")), None);
        assert_eq!(pic(Some("")), None);
        assert_eq!(pic(None), None);
    }

    #[tokio::test]
    async fn search_is_unsupported() {
        let site = AppLY::new();
        assert!(!site.supports_search());
        let error = site.search("搜索", 1, "http://127.0.0.1").await.unwrap_err();
        assert!(error.contains("不支持搜索"));
    }

    #[test]
    /// ext 里的 `sect=` 能被取到（Pan 基类同构），取不到就 None
    fn sect_from_ext_reads_bare_key() {
        assert_eq!(sect_from_ext("").as_deref(), None);
        assert_eq!(sect_from_ext("sect=zaobang").as_deref(), Some("zaobang"));
        assert_eq!(
            sect_from_ext(r#"{"q":"a=1&sect=yuju&b=2"}"#).as_deref(),
            Some("yuju"),
            "要从字符串或对象文本里都抠得出来"
        );
        assert_eq!(sect_from_ext("sect=[]").as_deref(), None, "空数组视作没给");
    }
}

#[cfg(test)]
#[path = "app_ly_proxy_tests.rs"]
mod proxy_tests;
