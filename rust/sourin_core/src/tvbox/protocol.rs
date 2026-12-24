//! 未注册 CSP 仅在响应结构符合已支持的协议时转换；不执行配置中的脚本。
use super::{check_cms_status, cms_unsigned, jstr, normalize_api_url, parse_loose_json, pid_of, starts_http, ProbeOk, TvboxCategoryEntry, TVBOX_UA};
use crate::csp::{app_ys_v2, http_context::bounded_response_text, shared::configured_endpoint};
use serde_json::{json, Value};
use std::time::Duration;

pub(super) fn endpoint(site: &Value) -> Option<String> {
    let ext = site.get("ext")?;
    let object;
    let raw = match ext.as_str() {
        Some(text) if text.trim_start().starts_with('{') && text.len() <= 128 * 1024 => {
            object = serde_json::from_str::<Value>(text).ok()?;
            &object
        }
        _ => ext,
    };
    let raw = if let Some(map) = raw.as_object() {
        // 只接受单一明确的接口字段，不能从账号、密钥或混合规则中挑选地址。
        if map.len() != 1 { return None; }
        ["url", "api", "host", "baseUrl"].into_iter().find_map(|key| map.get(key))?
    } else { raw };
    let url = raw.as_str()?.trim();
    if !starts_http(url) || url.len() > 4096 || url.split_once("://")?.1.starts_with('/') { return None; }
    configured_endpoint(url).ok()?;
    Some(url.to_owned())
}

pub(super) enum Protocol {
    Cms(ProbeOk),
    App(ProbeOk),
}

async fn get(client: &reqwest::Client, url: &str) -> Option<Value> {
    let response = client.get(url).header(reqwest::header::USER_AGENT, TVBOX_UA)
        .timeout(Duration::from_secs(4)).send().await.ok()?;
    if !response.status().is_success() { return None; }
    let text = bounded_response_text(response, 512 * 1024, "协议探测").await.ok()?;
    cms_body(&text).ok()
}

pub(super) async fn sniff(client: &reqwest::Client, url: &str) -> Option<Protocol> {
    let api = normalize_api_url(url);
    if let Some(body) = get(client, &format!("{api}?ac=list")).await {
        if let Some(probe) = cms_probe(&body) {
            return Some(Protocol::Cms(probe));
        }
    }
    let base = app_ys_v2::base_of(url).ok()?;
    let nav = get(client, &app_ys_v2::nav_url(&base)).await?;
    let entries = app_ys_v2::cats_of(&nav).ok()?;
    if !nav["list"].as_array()?.iter().all(valid_category) { return None; }
    let classes = entries.into_iter().map(|entry| TvboxCategoryEntry {
        id: entry.id, name: entry.name, pid: None,
    }).collect();
    Some(Protocol::App(ProbeOk { classes, total: 0 }))
}

fn valid_category(row: &Value) -> bool {
    matches!(row.get("type_id"), Some(Value::String(_) | Value::Number(_)))
        && !jstr(row, "type_id").trim().is_empty()
        && row["type_name"].as_str().is_some_and(|s| !s.trim().is_empty())
}

fn cms_probe(body: &Value) -> Option<ProbeOk> {
    check_cms_status(body, "分类").ok()?;
    let entries = body.get("class")?.as_array()?;
    if entries.is_empty() || !entries.iter().all(valid_category) { return None; }
    let classes = entries.iter().map(|row| TvboxCategoryEntry {
        id: jstr(row, "type_id"), name: jstr(row, "type_name"), pid: pid_of(row),
    }).collect();
    Some(ProbeOk { classes, total: body.get("total").and_then(cms_unsigned).unwrap_or(0) })
}

// XML 与 JSON 共用后续的分类、分页、剧集和详情校验，避免只在导入时识别 XML。
pub(super) fn cms_body(text: &str) -> Result<Value, String> {
    let text = text.trim_start_matches('\u{feff}').trim();
    if !text.starts_with('<') {
        return parse_loose_json(text).map_err(|_| "接口返回的不是有效 JSON".into());
    }
    let invalid = "接口返回的不是有效 CMS XML";
    let doc = roxmltree::Document::parse_with_options(text, roxmltree::ParsingOptions {
        nodes_limit: 100_000, ..Default::default()
    }).map_err(|_| invalid)?;
    let root = doc.root_element();
    if !root.has_tag_name("rss") { return Err(invalid.into()); }
    let mut result = json!({});
    if let Some(class) = root.children().find(|n| n.has_tag_name("class")) {
        result["class"] = Value::Array(class.children().filter(|n| n.has_tag_name("ty")).map(|ty| {
            json!({"type_id":ty.attribute("id"), "type_name":ty.text(), "type_pid":ty.attribute("pid")})
        }).collect());
    }
    if let Some(list) = root.children().find(|n| n.has_tag_name("list")) {
        for (key, attr) in [("page", "page"), ("pagecount", "pagecount"), ("total", "recordcount")] {
            if let Some(value) = list.attribute(attr) { result[key] = json!(value); }
        }
        result["list"] = Value::Array(list.children().filter(|n| n.has_tag_name("video")).map(|video| {
            let field = |name: &str| video.children().find(|n| n.has_tag_name(name)).and_then(|n| n.text()).unwrap_or("");
            let (flags, urls): (Vec<_>, Vec<_>) = video.children().filter(|n| n.has_tag_name("dl"))
                .flat_map(|dl| dl.children().filter(|n| n.has_tag_name("dd")))
                .map(|dd| (dd.attribute("flag").unwrap_or(""), dd.text().unwrap_or(""))).unzip();
            json!({"vod_id":field("id"), "vod_name":field("name"), "vod_pic":field("pic"),
                "vod_remarks":field("note"), "vod_content":field("des"),
                "vod_play_from":flags.join("$$$"), "vod_play_url":urls.join("$$$")})
        }).collect());
    }
    if result["class"].is_null() && result["list"].is_null() { return Err(invalid.into()); }
    Ok(result)
}
