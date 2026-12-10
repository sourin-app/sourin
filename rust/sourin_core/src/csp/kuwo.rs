//! Native adapters for the reference TingHai playlists and Kuwo artist catalogue.
use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use reqwest::Url;
use serde::Deserialize;
use serde_json::Value;

use super::http_context::{bounded_response_text, CspHttpContext};
use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

const UA: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36";
const REFERER: &str = "https://www.kuwo.cn/";
const SOURCE: &str = "kwplayer_ar_4.4.2.7_B_nuoweida_vh.apk";
const PAGE_SIZE: u32 = 30;
const TAGS: &[(&str, &str, &[(&str, &str)])] = &[
    (
        "12",
        "专区",
        &[
            ("12", "国风专区"),
            ("13", "老歌专区"),
            ("143", "BGM专区"),
            ("147", "伤感专区"),
        ],
    ),
    (
        "2189",
        "主题",
        &[
            ("2189", "抖音"),
            ("1265", "经典"),
            ("2200", "情歌"),
            ("2199", "BGM"),
            ("2212", "演唱会"),
            ("1877", "游戏"),
            ("155", "怀旧"),
            ("2201", "合唱"),
            ("621", "网络"),
            ("171", "儿童"),
            ("181", "ACG"),
            ("180", "影视"),
            ("1879", "网红"),
            ("2190", "春节"),
            ("1848", "翻唱"),
        ],
    ),
    (
        "146",
        "心情",
        &[
            ("146", "伤感"),
            ("62", "解压"),
            ("58", "励志"),
            ("143", "开心"),
            ("137", "甜蜜"),
            ("139", "兴奋"),
            ("67", "安静"),
            ("160", "思念"),
        ],
    ),
    (
        "376",
        "场景",
        &[
            ("376", "开车"),
            ("366", "运动"),
            ("354", "睡眠"),
            ("378", "跳舞"),
            ("1876", "学习"),
            ("353", "清晨"),
            ("361", "KTV"),
            ("263", "店铺专用"),
            ("382", "校园"),
            ("375", "旅行"),
            ("386", "工作"),
            ("334", "广场舞"),
            ("2202", "通勤"),
            ("2203", "宅家"),
            ("2214", "Citywalk"),
            ("2213", "露营"),
        ],
    ),
    (
        "637",
        "年代",
        &[
            ("637", "70后"),
            ("638", "80后"),
            ("639", "90后"),
            ("640", "00后"),
        ],
    ),
    (
        "393",
        "曲风流派",
        &[
            ("393", "流行"),
            ("168", "DJ"),
            ("127", "古风"),
            ("220", "佛乐"),
            ("173", "轻音乐"),
            ("577", "纯音乐"),
            ("391", "电子"),
            ("216", "喊麦"),
            ("1366", "3D"),
            ("578", "器乐"),
            ("389", "摇滚"),
            ("1921", "民歌"),
            ("392", "民谣"),
            ("390", "古典"),
            ("387", "嘻哈"),
            ("399", "乡村"),
            ("397", "爵士"),
            ("394", "R&B"),
        ],
    ),
    (
        "37",
        "语言",
        &[
            ("37", "华语"),
            ("35", "欧美"),
            ("1093", "韩语"),
            ("13", "粤语"),
            ("1091", "日语"),
            ("12", "小语种"),
        ],
    ),
];
const ARTISTS: &[(&str, &str)] = &[
    ("1", "华语男"),
    ("2", "华语女"),
    ("3", "华语组合"),
    ("4", "日韩男"),
    ("5", "日韩女"),
    ("6", "日韩组合"),
    ("7", "欧美男"),
    ("8", "欧美女"),
    ("9", "欧美组合"),
    ("0", "其他"),
];

#[derive(Default, Deserialize)]
#[serde(deny_unknown_fields)]
struct Config {
    api: Option<String>,
    search: Option<String>,
    play: Option<String>,
}
impl Config {
    fn parse(ext: &str) -> Result<Self, String> {
        let config: Self = if ext.trim().is_empty() {
            Self::default()
        } else {
            serde_json::from_str(ext).map_err(|_| "酷我配置需要 api、search、play 地址对象")?
        };
        for address in [&config.api, &config.search, &config.play]
            .into_iter()
            .flatten()
        {
            let url = Url::parse(address).map_err(|_| "酷我配置地址无效")?;
            if !http_url(&url)
                || url.path() != "/"
                || url.query().is_some()
                || url.fragment().is_some()
            {
                return Err("酷我配置地址必须是 HTTP 服务首页".into());
            }
        }
        Ok(config)
    }
    fn origin(&self, service: &str) -> &str {
        match service {
            "search" => self.search.as_deref().unwrap_or("https://search.kuwo.cn"),
            "play" => self.play.as_deref().unwrap_or("https://nmobi.kuwo.cn"),
            _ => self.api.as_deref().unwrap_or("https://wapi.kuwo.cn"),
        }
    }
}

pub struct KuwoMusic {
    artists: bool,
    client: CspHttpContext,
}
impl KuwoMusic {
    pub fn new(artists: bool) -> Self {
        Self {
            artists,
            client: CspHttpContext::new(|| {
                reqwest::Client::builder()
                    .user_agent(UA)
                    .connect_timeout(Duration::from_secs(8))
                    .timeout(Duration::from_secs(20))
            }),
        }
    }

    async fn get(
        &self,
        config: &Config,
        service: &str,
        path: &str,
        query: &[(&str, String)],
    ) -> Result<Value, String> {
        let mut url = Url::parse(config.origin(service))
            .and_then(|base| base.join(path))
            .map_err(|_| "parse: 酷我请求地址无效")?;
        url.query_pairs_mut()
            .extend_pairs(query.iter().map(|(key, value)| (*key, value.as_str())));
        self.client.check_url(url.as_str())?;
        let response = self
            .client
            .client()?
            .get(url)
            .header("Referer", REFERER)
            .send()
            .await
            .map_err(|_| "network: 酷我请求未完成，请稍后重试")?;
        if !response.status().is_success() {
            let status = response.status().as_u16();
            let kind = if matches!(status, 401 | 403) {
                "unauthorized"
            } else {
                "network"
            };
            return Err(format!("{kind}: 酷我返回 HTTP {status}"));
        }
        let body = bounded_response_text(response, 4 * 1024 * 1024, "酷我").await?;
        let value: Value =
            serde_json::from_str(&body).map_err(|_| "parse: 酷我响应不是有效 JSON")?;
        if let Some(code) = value.get("code") {
            let code = number(code).ok_or("parse: 酷我业务状态无效")?;
            if code != 200 {
                let kind = if matches!(code, 401 | 403) {
                    "unauthorized"
                } else {
                    "network"
                };
                return Err(format!("{kind}: 酷我请求未通过（code={code}）"));
            }
        } else if service != "search" {
            return Err("parse: 酷我响应缺少业务状态".into());
        }
        Ok(value)
    }

    async fn track(&self, config: &Config, rid: &str) -> Result<Value, String> {
        let value = self
            .get(
                config,
                "api",
                "/api/www/music/musicInfo",
                &[("mid", rid.into())],
            )
            .await?;
        let data = value
            .get("data")
            .filter(|v| v.is_object())
            .ok_or("parse: 酷我缺少曲目信息")?;
        if song_id(data).as_deref() != Some(rid) {
            return Err("parse: 酷我返回了不同的曲目".into());
        }
        Ok(data.clone())
    }

    async fn song_pages(
        &self,
        config: &Config,
        id: &str,
    ) -> Result<(Value, Vec<CspEpisode>), String> {
        let mut first = Value::Null;
        let mut episodes = Vec::new();
        let mut seen = HashSet::new();
        let page_size: u32 = if self.artists { 30 } else { 100 };
        let max_pages = if self.artists { 10 } else { 5 };
        for page in 1..=max_pages {
            let (path, key) = if self.artists {
                ("/api/www/artist/artistMusic", "artistid")
            } else {
                ("/api/www/playlist/playListInfo", "pid")
            };
            let value = self
                .get(
                    config,
                    "api",
                    path,
                    &[
                        (key, id.into()),
                        ("pn", page.to_string()),
                        ("rn", page_size.to_string()),
                        ("httpsStatus", "1".into()),
                    ],
                )
                .await?;
            let data = value.get("data").ok_or("parse: 酷我缺少曲目目录")?;
            let list = if self.artists {
                data.get("list")
            } else {
                data.get("musicList").or_else(|| data.get("musiclist"))
            }
            .and_then(Value::as_array)
            .ok_or("parse: 酷我曲目目录格式变化")?;
            if page == 1 {
                first = data.clone();
            }
            let before = episodes.len();
            for song in list {
                if let Some(rid) = song_id(song).filter(|rid| seen.insert(rid.clone())) {
                    let title = song_title(song);
                    if !title.is_empty() {
                        episodes.push(CspEpisode {
                            id: format!("kwmusic|{rid}"),
                            title,
                            flag: "酷我音乐".into(),
                        });
                    }
                }
            }
            if !list.is_empty() && episodes.len() == before {
                return Err("parse: 酷我分页没有返回新曲目".into());
            }
            let total = data.get("total").and_then(number);
            if list.is_empty()
                || total.is_some_and(|n| u64::from(page * page_size) >= n)
                || (total.is_none() && list.len() < page_size as usize)
            {
                break;
            }
        }
        Ok((first, episodes))
    }
}

fn http_url(url: &Url) -> bool {
    matches!(url.scheme(), "http" | "https")
        && url.host_str().is_some()
        && url.username().is_empty()
        && url.password().is_none()
}
fn number(value: &Value) -> Option<u64> {
    value.as_u64().or_else(|| value.as_str()?.parse().ok())
}
fn text(value: &Value, keys: &[&str]) -> String {
    keys.iter()
        .find_map(|key| {
            value
                .get(*key)
                .and_then(Value::as_str)
                .filter(|s| !s.trim().is_empty())
        })
        .map(|s| {
            super::libvio::strip_tags(s)
                .replace("&nbsp;", " ")
                .trim()
                .to_string()
        })
        .unwrap_or_default()
}
fn digits(id: &str) -> bool {
    !id.is_empty() && id.len() <= 20 && id.bytes().all(|b| b.is_ascii_digit())
}
fn record_id(value: &Value, keys: &[&str]) -> Option<String> {
    keys.iter().find_map(|key| {
        let value = value.get(*key)?;
        let id = value
            .as_str()
            .map(str::to_owned)
            .or_else(|| value.as_u64().map(|n| n.to_string()))?;
        let id = id.strip_prefix("MUSIC_").unwrap_or(&id);
        digits(id).then(|| id.to_owned())
    })
}
fn song_id(value: &Value) -> Option<String> {
    record_id(value, &["rid", "musicrid", "MUSICRID", "DC_TARGETID"])
}
fn song_title(song: &Value) -> String {
    let title = text(song, &["name", "SONGNAME", "NAME"]);
    let artist = text(song, &["artist", "ARTIST"]);
    if title.is_empty() || artist.is_empty() {
        title
    } else {
        format!("{title} [{artist}]")
    }
}
fn cover(value: &Value) -> Option<String> {
    let raw = text(
        value,
        &[
            "pic300",
            "albumpic",
            "pic",
            "img500",
            "img",
            "pic120",
            "hts_PICPATH",
            "hts_MVPIC",
        ],
    );
    let raw = if raw.is_empty() {
        let short = text(value, &["web_albumpic_short"]);
        if short.is_empty() {
            return None;
        }
        format!("https://img1.kuwo.cn/star/albumcover/{short}")
    } else {
        raw
    };
    Url::parse(&raw).ok().filter(http_url).map(Into::into)
}
fn page(items: Vec<CspItem>, current: u32, total: Option<u64>, size: u32) -> CspList {
    CspList {
        items,
        page: current.max(1),
        page_count: total.map(|n| n.div_ceil(size as u64).max(1).min(u32::MAX as u64) as u32),
        total,
    }
}
fn catalog_item(value: &Value, artists: bool) -> Option<CspItem> {
    let id = record_id(
        value,
        if artists {
            &["id", "ARTISTID", "DC_TARGETID"]
        } else {
            &["id"]
        },
    )?;
    let title = text(value, &["name", "ARTIST"]);
    if title.is_empty() {
        return None;
    }
    Some(CspItem {
        id,
        title,
        cover: cover(value),
        subtitle: None,
    })
}

fn artist_search_cover(row: &Value, response: &Value) -> Option<String> {
    if let Some(cover) = cover(row) {
        return Some(cover);
    }
    let path = row.get("PICPATH")?.as_str()?.trim();
    if path.is_empty() {
        return None;
    }
    let base = response
        .get("BASEPICPATH")
        .and_then(Value::as_str)
        .unwrap_or("https://img1.kuwo.cn/star/starheads/");
    Url::parse(base)
        .ok()?
        .join(path)
        .ok()
        .filter(http_url)
        .map(Into::into)
}

#[async_trait]
impl CspSite for KuwoMusic {
    fn class(&self) -> &'static str {
        if self.artists {
            "Kuwo"
        } else {
            "TingHai"
        }
    }
    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy {
            self.client.set_discovery_proxy(proxy);
        }
        true
    }
    fn set_http_context(&self, proxy: Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(proxy, provider);
    }
    fn validate_config(&self, ext: &str) -> Result<(), String> {
        Config::parse(ext).map(|_| ())
    }
    fn supports_search(&self) -> bool {
        true
    }
    fn is_audio_only(&self) -> bool {
        true
    }
    fn detail_owns_episode_catalogue(&self) -> bool {
        true
    }
    fn accepts_selected_episode_id(&self, id: &str) -> bool {
        id.strip_prefix("kwmusic|").is_some_and(digits)
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let config = Config::parse(ext)?;
        let categories = self
            .categories(ext)
            .await?
            .into_iter()
            .map(|c| CspCategory {
                id: c.id,
                name: c.name,
            })
            .collect();
        let items = if self.artists {
            self.list("1", 1, ext).await?.items
        } else {
            let value = self
                .get(
                    &config,
                    "api",
                    "/api/pc/classify/playlist/getRcmPlayList",
                    &[
                        ("pn", "1".into()),
                        ("rn", PAGE_SIZE.to_string()),
                        ("order", "hot".into()),
                    ],
                )
                .await?;
            value
                .pointer("/data/data")
                .and_then(Value::as_array)
                .ok_or("parse: 酷我缺少推荐歌单")?
                .iter()
                .filter_map(|v| catalog_item(v, false))
                .collect()
        };
        Ok(CspHome { categories, items })
    }
    async fn categories(&self, ext: &str) -> Result<Vec<crate::model::Category>, String> {
        Config::parse(ext)?;
        use crate::model::{Category, CategoryFilter, CategoryFilterOption};
        if self.artists {
            return Ok(ARTISTS
                .iter()
                .map(|(id, name)| Category {
                    id: (*id).into(),
                    name: (*name).into(),
                    children: vec![],
                    filters: vec![],
                })
                .collect());
        }
        Ok(TAGS
            .iter()
            .map(|(id, name, options)| Category {
                id: (*id).into(),
                name: (*name).into(),
                children: vec![],
                filters: vec![CategoryFilter {
                    key: "type".into(),
                    name: (*name).into(),
                    default: Some((*id).into()),
                    options: options
                        .iter()
                        .map(|(value, label)| CategoryFilterOption {
                            value: (*value).into(),
                            label: (*label).into(),
                        })
                        .collect(),
                }],
            })
            .collect())
    }
    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        self.list_filtered(tid, page, &HashMap::new(), ext).await
    }
    async fn list_filtered(
        &self,
        tid: &str,
        current: u32,
        filters: &HashMap<String, String>,
        ext: &str,
    ) -> Result<CspList, String> {
        let selected = if self.artists {
            if !filters.is_empty() || !ARTISTS.iter().any(|(id, _)| *id == tid) {
                return Err("parse: 酷我歌手分类无效".into());
            }
            tid
        } else {
            let (_, _, options) = TAGS
                .iter()
                .find(|(id, _, _)| *id == tid)
                .ok_or("parse: 听海分类无效")?;
            let selected = filters
                .get("type")
                .map(String::as_str)
                .filter(|s| !s.is_empty())
                .unwrap_or(tid);
            if filters.keys().any(|key| key != "type")
                || !options.iter().any(|(id, _)| *id == selected)
            {
                return Err("parse: 听海筛选条件无效".into());
            }
            selected
        };
        let config = Config::parse(ext)?;
        let (path, key, array) = if self.artists {
            ("/api/www/artist/artistInfo", "category", "/data/artistList")
        } else {
            (
                "/api/pc/classify/playlist/getTagPlayList",
                "id",
                "/data/data",
            )
        };
        let value = self
            .get(
                &config,
                "api",
                path,
                &[
                    (key, selected.into()),
                    ("pn", current.max(1).to_string()),
                    ("rn", PAGE_SIZE.to_string()),
                ],
            )
            .await?;
        let list = value
            .pointer(array)
            .and_then(Value::as_array)
            .ok_or("parse: 酷我分类列表格式变化")?;
        let items = list
            .iter()
            .filter_map(|v| catalog_item(v, self.artists))
            .collect::<Vec<_>>();
        if !list.is_empty() && items.is_empty() {
            return Err("parse: 酷我分类没有有效条目".into());
        }
        Ok(page(
            items,
            current,
            value.pointer("/data/total").and_then(number),
            PAGE_SIZE,
        ))
    }
    async fn search(&self, kw: &str, current: u32, ext: &str) -> Result<CspList, String> {
        if kw.trim().is_empty() {
            return Ok(page(vec![], current, Some(0), PAGE_SIZE));
        }
        let config = Config::parse(ext)?;
        let value = self
            .get(
                &config,
                "search",
                "/r.s",
                &[
                    ("client", "kt".into()),
                    ("pn", current.max(1).saturating_sub(1).to_string()),
                    ("rn", PAGE_SIZE.to_string()),
                    ("all", kw.trim().into()),
                    ("vipver", "1".into()),
                    ("encoding", "utf8".into()),
                    ("rformat", "json".into()),
                    ("mobi", "1".into()),
                    ("ft", if self.artists { "artist" } else { "music" }.into()),
                ],
            )
            .await?;
        let list = value
            .get("abslist")
            .and_then(Value::as_array)
            .ok_or("parse: 酷我搜索列表格式变化")?;
        let items = list
            .iter()
            .filter_map(|row| {
                if self.artists {
                    let mut item = catalog_item(row, true)?;
                    item.cover = artist_search_cover(row, &value);
                    return Some(item);
                }
                let id = song_id(row)?;
                let title = song_title(row);
                (!title.is_empty()).then(|| CspItem {
                    id: format!("song:{id}"),
                    title,
                    cover: cover(row),
                    subtitle: Some(text(row, &["ALBUM"])),
                })
            })
            .collect::<Vec<_>>();
        if !list.is_empty() && items.is_empty() {
            return Err("parse: 酷我搜索没有有效条目".into());
        }
        Ok(page(
            items,
            current,
            value.get("TOTAL").and_then(number),
            PAGE_SIZE,
        ))
    }
    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        let config = Config::parse(ext)?;
        if let Some(rid) = id.strip_prefix("song:").filter(|id| digits(id)) {
            let track = self.track(&config, rid).await?;
            return Ok(CspDetail {
                id: id.into(),
                title: song_title(&track),
                cover: cover(&track),
                description: Some(text(&track, &["album"])),
                episodes: vec![CspEpisode {
                    id: format!("kwmusic|{rid}"),
                    title: song_title(&track),
                    flag: "酷我音乐".into(),
                }],
            });
        }
        if !digits(id) {
            return Err("parse: 酷我条目标识无效".into());
        }
        let metadata = if self.artists {
            let value = self
                .get(
                    &config,
                    "api",
                    "/api/www/artist/artist",
                    &[("artistid", id.into())],
                )
                .await?;
            Some(
                value
                    .get("data")
                    .filter(|d| d.is_object())
                    .ok_or("parse: 酷我缺少歌手信息")?
                    .clone(),
            )
        } else {
            None
        };
        let (playlist, episodes) = self.song_pages(&config, id).await?;
        let data = metadata.as_ref().unwrap_or(&playlist);
        let title = text(data, &["name"]);
        if title.is_empty() {
            return Err("parse: 酷我条目缺少名称".into());
        }
        let mut description = text(data, &["info", "desc"]);
        if playlist
            .get("total")
            .and_then(number)
            .is_some_and(|n| n > episodes.len() as u64)
        {
            description.push_str(&format!("\n已加载前 {} 首曲目", episodes.len()));
        }
        Ok(CspDetail {
            id: id.into(),
            title,
            cover: cover(data),
            description: Some(description),
            episodes,
        })
    }
    async fn play(&self, _flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        let rid = id
            .strip_prefix("kwmusic|")
            .filter(|rid| digits(rid))
            .ok_or("parse: 酷我曲目标识无效")?;
        let config = Config::parse(ext)?;
        let track = self.track(&config, rid).await?;
        if track.get("online").and_then(number) == Some(0)
            || track
                .pointer("/payInfo/cannotOnlinePlay")
                .and_then(number)
                .is_some_and(|n| n != 0)
        {
            return Err("unauthorized: 酷我当前不允许播放这首曲目".into());
        }
        // Use the normal anonymous standard-quality endpoint; preserve its signed URL.
        let value = self
            .get(
                &config,
                "play",
                "/mobi.s",
                &[
                    ("f", "web".into()),
                    ("user", "0".into()),
                    ("source", SOURCE.into()),
                    ("type", "convert_url_with_sign".into()),
                    ("rid", rid.into()),
                    ("format", "mp3".into()),
                    ("bitrate", "128".into()),
                ],
            )
            .await?;
        let data = value.get("data").ok_or("parse: 酷我未返回播放信息")?;
        if record_id(data, &["rid"])
            .as_deref()
            .is_some_and(|returned| returned != rid)
        {
            return Err("parse: 酷我返回了不同曲目的地址".into());
        }
        let raw = data.get("url").and_then(Value::as_str).unwrap_or("").trim();
        let url = Url::parse(raw)
            .ok()
            .filter(http_url)
            .ok_or("parse: 酷我未返回可播放地址")?;
        if url.path().to_ascii_lowercase().ends_with(".mgg") {
            return Err("unauthorized: 酷我返回了需要授权解密的音频".into());
        }
        if ![".mp3", ".m4a", ".aac", ".flac", ".ogg", ".wav"]
            .iter()
            .any(|ext| url.path().to_ascii_lowercase().ends_with(ext))
        {
            return Err("parse: 酷我返回的地址不是音频文件".into());
        }
        let preview = match (
            track.get("duration").and_then(number),
            data.get("duration").and_then(number),
        ) {
            (Some(full), Some(returned)) => returned.saturating_add(2) < full,
            _ => false,
        };
        Ok(vec![CspPlay {
            url: raw.into(),
            headers: vec![
                ("User-Agent".into(), UA.into()),
                ("Referer".into(), REFERER.into()),
            ],
            label: Some(
                if preview {
                    "酷我试听"
                } else {
                    "酷我标准音质"
                }
                .into(),
            ),
        }])
    }
}

inventory::submit! { super::CspRegistration { class: "TingHai", make: || Arc::new(KuwoMusic::new(false)) } }
inventory::submit! { super::CspRegistration { class: "Kuwo", make: || Arc::new(KuwoMusic::new(true)) } }

#[cfg(test)]
#[path = "kuwo_tests.rs"]
mod tests;
