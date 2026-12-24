//! AppYQK 频道模板：ext 为 HTTP(S) 基址或含 url/host/base 的 JSON 配置。
//! 仅发送业务参数；站点来源与播放引用地址由配置的 API 地址确定。

use async_trait::async_trait;
use reqwest::Url;
use serde_json::{json, Value};
use std::time::Duration;

use super::app_ly::AppEndpoints;
use super::shared::{pick_arr, pick_id_str, pick_str, upstream_err};
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

const UA: &str = "Dart/3.1 (dart:io)";
pub const COVER_HEADERS: &[(&str, &str)] = &[];
const TIMEOUT: Duration = Duration::from_secs(20);
const RETRIES: usize = 3;
const SEARCH_NEXT_COUNT: u32 = 15;

pub struct AppYQK {
    client: super::http_context::CspHttpContext,
}

impl AppYQK {
    pub const CLASS: &'static str = "AppYQK";

    pub fn new() -> Self {
        let client = super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
            .user_agent(UA)
            .timeout(TIMEOUT)
            // Unbound sites remain direct; the context applies the current app policy.
            .no_proxy()
        );
        Self { client }
    }

    async fn post(&self, base: &Url, path: &str, body: &Value) -> Result<Value, String> {
        let url = base.join(path.trim_start_matches('/')).map_err(|_| "AppYQK 请求路径无效")?;
        self.client.check_url(url.as_str())?;
        let origin = base.origin().ascii_serialization();
        let payload = body.to_string();
        // 只重试传输层错误；HTTP、响应解析或业务失败均由调用方处理。
        let mut last_err = String::new();
        for attempt in 1..=RETRIES {
            let sent = self
                .client
                .client()?
                .post(url.as_str())
                .header(reqwest::header::CONTENT_TYPE, "application/json")
                .header(reqwest::header::ORIGIN, &origin)
                .header(reqwest::header::REFERER, format!("{origin}/"))
                .body(payload.clone())
                .send()
                .await;
            match sent {
                Ok(resp) => {
                    let status = resp.status();
                    let text = resp
                        .text()
                        .await
                        .map_err(|e| format!("读取 {path} 响应失败：{}", e.without_url()))?;
                    if !status.is_success() {
                        return Err(format!("{path} 返回 HTTP {status}：{}", head(&text)));
                    }
                    let v: Value = crate::tvbox::parse_loose_json(&text)
                        .map_err(|e| format!("{path} 不是 JSON：{e}（前 120 字：{}）", head(&text)))?;
                    return Ok(v);
                }
                Err(e) => {
                    last_err = format!("请求 {path} 失败（第 {attempt}/{RETRIES} 次）：{}", e.without_url());
                    if attempt < RETRIES {
                        // 上游 TLS 抖动：隔一下再来
                        tokio::time::sleep(Duration::from_millis(400 * attempt as u64)).await;
                    }
                }
            }
        }
        Err(last_err)
    }

    /// 上游 `result` 必须是 true；否则把上游 `msg` **原样**带出来
    fn ensure_ok(prefix: &str, v: &Value) -> Result<(), String> {
        match v.get("result").and_then(|r| r.as_bool()) {
            Some(true) => Ok(()),
            Some(false) => Err(upstream_err(prefix, v)),
            None => Err(format!("{prefix}：上游没给 result 字段（形状变了）")),
        }
    }

    fn item_of(v: &Value, covers: &Url) -> Option<CspItem> {
        let id = pick_id_str(v, &["vodId"])?;
        let title = pick_str(v, &["vodName"]).unwrap_or("").trim().to_string();
        if title.is_empty() {
            return None; // 没有名字的条目对 UI 没意义，跳过而不是显示空行
        }
        Some(CspItem {
            id,
            title,
            cover: AppEndpoints::resource(covers, pick_str(v, &["coverImg"])),
            subtitle: pick_str(v, &["remark"])
                .filter(|s| !s.trim().is_empty())
                .map(|s| s.to_string()),
        })
    }
}

impl Default for AppYQK {
    fn default() -> Self {
        Self::new()
    }
}

/// 取响应文本的前 N 字（用于错误文案，避免把整个 HTML 塞进错误）
fn head(s: &str) -> String {
    s.chars().take(160).collect::<String>().replace('\n', " ")
}

#[async_trait]
impl CspSite for AppYQK {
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
        let v = self.post(&cfg.api, "/v2/api/home/header", &json!({})).await?;
        Self::ensure_ok("首页失败", &v)?;
        let categories: Vec<CspCategory> = pick_arr(&v, &["data", "channeList"])
            .into_iter().flatten().filter_map(|c| {
                let id = pick_id_str(c, &["channelId"])?;
                let name = pick_str(c, &["channelName"])?.trim().to_string();
                (!id.is_empty() && !name.is_empty()).then_some(CspCategory { id, name })
            }).collect();
        let first = categories.first().ok_or("首页没有可用分类")?;
        // 推荐内容可缺省，但不能用固定频道替代上游分类。
        let items = match self.list(&first.id, 1, ext).await {
            Ok(list) => list.items.into_iter().take(20).collect(),
            Err(_) => Vec::new(),
        };
        Ok(CspHome { categories, items })
    }

    /// 频道接口只提供一页，按 topic 顺序展开条目。
    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let cfg = AppEndpoints::parse(ext)?;
        if page > 1 {
            return Ok(CspList {
                items: Vec::new(),
                page,
                page_count: Some(1),
                total: None,
            });
        }
        let v = self.post(&cfg.api, "/v2/api/channel/topicListView", &json!({"channelId": tid})).await?;
        Self::ensure_ok("列表失败", &v)?;

        let mut items: Vec<CspItem> = Vec::new();
        for topic in pick_arr(&v, &["data", "topicList"]).map(|a| a.as_slice()).unwrap_or(&[]) {
            for vod in pick_arr(topic, &["vodList"]).map(|a| a.as_slice()).unwrap_or(&[]) {
                if let Some(it) = Self::item_of(vod, &cfg.covers) {
                    items.push(it);
                }
            }
        }
        if items.is_empty() {
            return Err(format!(
                "分类 {tid} 没解析出条目（上游 topicList/vodList 为空或形状变了）"
            ));
        }
        let total = items.len() as u64;
        Ok(CspList {
            items,
            page: 1,
            page_count: Some(1),
            total: Some(total),
        })
    }

    /// 每个 player 对应一条线路；剧集 ID 同时保留条目和分集标识。
    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        let cfg = AppEndpoints::parse(ext)?;
        let vod_id = parse_vod_id(id).ok_or_else(|| format!("条目 id 不是 vodId 形态：{id}"))?;
        let v = self.post(&cfg.api, "/v2/api/vodInfo/index", &json!({"vodId": vod_id})).await?;
        Self::ensure_ok("详情失败", &v)?;
        let d = v
            .get("data")
            .ok_or_else(|| "详情响应没有 data".to_string())?;

        let title = pick_str(d, &["vodName"]).unwrap_or("").trim().to_string();
        let mut episodes: Vec<CspEpisode> = Vec::new();
        for p in pick_arr(d, &["playerList"]).map(|a| a.as_slice()).unwrap_or(&[]) {
            let flag = pick_str(p, &["playerName"]).unwrap_or("").trim().to_string();
            for e in pick_arr(p, &["epList"]).map(|a| a.as_slice()).unwrap_or(&[]) {
                let ep_id = pick_id_str(e, &["epId"]).unwrap_or_default();
                if ep_id.is_empty() {
                    continue;
                }
                let ep_name = pick_str(e, &["epName"]).unwrap_or("").trim().to_string();
                episodes.push(CspEpisode {
                    id: format!("{vod_id}|{ep_id}|2"),
                    title: if ep_name.is_empty() {
                        ep_id.clone()
                    } else {
                        ep_name
                    },
                    flag: if flag.is_empty() {
                        "默认".to_string()
                    } else {
                        flag.clone()
                    },
                });
            }
        }
        if episodes.is_empty() {
            return Err(format!(
                "「{title}」没有可播剧集（playerList/epList 为空 —— 上游对该条可能已下架）"
            ));
        }
        Ok(CspDetail {
            id: vod_id,
            title: if title.is_empty() { id.to_string() } else { title },
            cover: AppEndpoints::resource(&cfg.covers, pick_str(d, &["coverImg"])),
            description: {
                let intro = pick_str(d, &["intro"]).unwrap_or("").trim();
                let remark = pick_str(d, &["updateRemark"]).unwrap_or("").trim();
                let joined = match (intro.is_empty(), remark.is_empty()) {
                    (true, true) => String::new(),
                    (false, true) => intro.to_string(),
                    (true, false) => remark.to_string(),
                    (false, false) => format!("{intro}\n{remark}"),
                };
                if joined.is_empty() {
                    None
                } else {
                    Some(joined)
                }
            },
            episodes,
        })
    }

    /// 上游使用游标而非页码，模板仅请求首批搜索结果。
    async fn search(&self, kw: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let cfg = AppEndpoints::parse(ext)?;
        let kw = kw.trim();
        if kw.is_empty() {
            return Err("搜索关键词为空".to_string());
        }
        if page > 1 {
            return Ok(CspList {
                items: Vec::new(),
                page,
                page_count: Some(1),
                total: None,
            });
        }
        let body = json!({"keyword": kw, "nextCount": SEARCH_NEXT_COUNT.to_string()});
        let v = self.post(&cfg.api, "/v1/api/search/search", &body).await?;
        Self::ensure_ok("搜索失败", &v)?;

        let items: Vec<CspItem> = pick_arr(&v, &["data", "items"])
            .map(|a| a.as_slice())
            .unwrap_or(&[])
            .iter()
            .filter_map(|item| Self::item_of(item, &cfg.covers))
            .collect();
        // ★ 搜索 0 条是**正常结果**（不是故障）⇒ 返回空页，不 Err
        let total = items.len() as u64;
        Ok(CspList {
            items,
            page: 1,
            page_count: Some(1),
            total: Some(total),
        })
    }

    fn supports_search(&self) -> bool {
        true
    }

    fn supports_configured_search(&self, ext: &str) -> bool {
        self.validate_config(ext).is_ok()
    }

    /// 只请求上游明确标记为可播的分辨率。
    async fn play(&self, flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        let cfg = AppEndpoints::parse(ext)?;
        let parts: Vec<&str> = id.split('|').collect();
        if parts.len() < 2 {
            return Err(format!("剧集 id 形态不对（应为 vodId|epId|…）：{id}"));
        }
        let vod_id = parts[0].trim().to_string();
        let ep_id = parts[1].trim().to_string();
        if vod_id.is_empty() || ep_id.is_empty() {
            return Err(format!("剧集 id 缺 vodId 或 epId：{id}"));
        }

        let rv = self.post(&cfg.api, "/v2/api/vodInfo/epDetail", &json!({"vodEpId": ep_id})).await?;
        Self::ensure_ok("分辨率档查询失败", &rv)?;
        let resolution = pick_resolution(&rv).ok_or("没有可播的分辨率档")?;
        let body = json!({"vodId": vod_id, "epId": ep_id, "vodResolution": resolution.to_string()});
        let v = self.post(&cfg.api, "/v2/api/vodInfo/playUrl", &body).await?;
        Self::ensure_ok("取流失败", &v)?;
        let url = AppEndpoints::resource(&cfg.api, pick_str(&v, &["data", "playUrl"]))
            .ok_or("取流响应缺少有效的 data.playUrl")?;
        Ok(vec![CspPlay {
            url,
            headers: vec![
                ("Referer".to_string(), format!("{}/", cfg.api.origin().ascii_serialization())),
                ("User-Agent".to_string(), UA.to_string()),
            ],
            label: Some(if flag.trim().is_empty() {
                "在线播放".to_string()
            } else {
                flag.trim().to_string()
            }),
        }])
    }
}

/// 接受裸条目 ID 或剧集复合 ID。
pub fn parse_vod_id(id: &str) -> Option<String> {
    let s = id.split('|').next()?.trim();
    if s.is_empty() || !s.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') {
        return None;
    }
    Some(s.to_string())
}

/// 优先选择上游推荐的可播档，其次选择第一个可播档。
pub fn pick_resolution(v: &Value) -> Option<i64> {
    let arr = pick_arr(v, &["data"]).map(|a| a.as_slice())?;
    let mut first_playable: Option<i64> = None;
    for e in arr {
        let can = e.get("canPlay").and_then(|c| c.as_bool()).unwrap_or(false);
        if !can {
            continue;
        }
        let res = e
            .get("vodResolution")
            .and_then(|r| r.as_i64())
            .or_else(|| e.get("vodResolution").and_then(|r| r.as_str()).and_then(|s| s.parse().ok()));
        let Some(res) = res else { continue };
        if e.get("defaultSelect").and_then(|d| d.as_bool()).unwrap_or(false) {
            return Some(res); // ① 上游推荐档，直接返回
        }
        if first_playable.is_none() {
            first_playable = Some(res); // ② 记着，继续找有没有 defaultSelect
        }
    }
    first_playable
}

crate::csp::register_site!(AppYQK);

#[cfg(test)]
#[path = "app_yqk_proxy_tests.rs"]
mod proxy_tests;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn class_is_registered_under_exact_name() {
        assert_eq!(AppYQK::CLASS, "AppYQK");
        assert_eq!(AppYQK::new().class(), "AppYQK");
    }

    // ── id 解析 ────────────────────────────────────────────────────────
    #[test]
    fn parse_vod_id_handles_both_shapes() {
        // 列表给裸 vodId；详情给的剧集 id 是复合形态 —— 两条路都要能进 detail/play
        assert_eq!(parse_vod_id("71").as_deref(), Some("71"));
        assert_eq!(parse_vod_id("71|3|2").as_deref(), Some("71"));
        assert_eq!(parse_vod_id(" 71 | 1 ").as_deref(), Some("71"));
        // 反面：空 / 非 id 形态 ⇒ None（不许把垃圾当 id 发出去）
        assert_eq!(parse_vod_id(""), None);
        assert_eq!(parse_vod_id("|1"), None);
        assert_eq!(parse_vod_id("a/b"), None);
    }

    #[test]
    fn pick_resolution_skips_the_non_playable_first_entry() {
        let v = json!({"result": true, "data": [
            {"vodResolution": 3, "showName": "超清", "iconRemark": "APP独享",
             "canPlay": false, "defaultSelect": false},
            {"vodResolution": 2, "showName": "标清", "iconRemark": "",
             "canPlay": true, "defaultSelect": true}
        ]});
        // 取第一个元素 ⇒ 会拿 3（不可播）⇒ playUrl 必失败。必须拿到 2。
        assert_eq!(pick_resolution(&v), Some(2),
            "★ 必须跳过 canPlay=false 的档（第一个是「APP独享」超清，取它必失败）");
    }

    #[test]
    fn pick_resolution_prefers_default_select_over_first_playable() {
        // 两档都可播，但 defaultSelect 在**后面** ⇒ 必须选它
        let v = json!({"data": [
            {"vodResolution": 1, "canPlay": true, "defaultSelect": false},
            {"vodResolution": 2, "canPlay": true, "defaultSelect": true}
        ]});
        assert_eq!(pick_resolution(&v), Some(2), "优先上游推荐的 defaultSelect 档");
        // 没有 defaultSelect ⇒ 退到第一个可播档
        let v2 = json!({"data": [
            {"vodResolution": 3, "canPlay": false},
            {"vodResolution": 1, "canPlay": true},
            {"vodResolution": 2, "canPlay": true}
        ]});
        assert_eq!(pick_resolution(&v2), Some(1), "无推荐档时取第一个**可播**档");
        // 全不可播 ⇒ None
        let v3 = json!({"data": [{"vodResolution": 3, "canPlay": false}]});
        assert_eq!(pick_resolution(&v3), None);
        // 形状不对 ⇒ None，不 panic
        assert_eq!(pick_resolution(&json!({"data": {}})), None);
        assert_eq!(pick_resolution(&json!({})), None);
        // vodResolution 是**字符串**也要认（上游偶发）
        let v4 = json!({"data": [{"vodResolution": "2", "canPlay": true}]});
        assert_eq!(pick_resolution(&v4), Some(2));
    }

    #[test]
    fn item_of_maps_fields() {
        let covers = Url::parse("http://127.0.0.1/images/").unwrap();
        let v = json!({"vodId": 71, "vodName": "测试条目", "coverImg": "cover.jpeg", "remark": "已完结"});
        let it = AppYQK::item_of(&v, &covers).expect("应能映射");
        assert_eq!(it.id, "71");
        assert_eq!(it.title, "测试条目");
        assert_eq!(it.cover.as_deref(), Some("http://127.0.0.1/images/cover.jpeg"));
        assert_eq!(it.subtitle.as_deref(), Some("已完结"));
    }

    #[test]
    fn item_of_skips_entries_without_a_name() {
        let covers = Url::parse("http://127.0.0.1/").unwrap();
        let item = |v: Value| AppYQK::item_of(&v, &covers);
        assert!(item(json!({"vodId": 1})).is_none());
        assert!(item(json!({"vodId": 1, "vodName": "  "})).is_none());
        assert!(item(json!({"vodName": "有名字"})).is_none());
        let it = item(json!({"vodId": 2, "vodName": "x", "remark": ""})).unwrap();
        assert_eq!(it.subtitle, None);
    }
}
