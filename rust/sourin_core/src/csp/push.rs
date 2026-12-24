//! 通用推送工具仅处理在线地址与本机文件，不注册成内容源。
use async_trait::async_trait;

use super::{CspDetail, CspEpisode, CspHome, CspList, CspPlay, CspSite};

pub const CLASS: &str = "Push";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PushKind {
    /// 本机文件（`file://`）
    LocalFile,
    Online,
    /// 认不出来（不是 http 也不是 file://）
    Unknown,
}

pub const FLAG_ONLINE: &str = "直连$$$嗅探$$$解析";
/// 线路名：本机文件（DEX 逐字）
pub const FLAG_LOCAL: &str = "本地";
/// 原版 `playerContentOld` 认的"直连"线路名（逐字）
pub const FLAG_DIRECT: &str = "直连";
pub fn classify(url: &str) -> PushKind {
    let raw = url.trim();
    if raw.is_empty() {
        return PushKind::Unknown;
    }
    let lower = raw.to_ascii_lowercase();
    if lower.starts_with("file://") {
        return PushKind::LocalFile;
    }
    if lower.starts_with("http://") || lower.starts_with("https://") {
        return PushKind::Online;
    }
    PushKind::Unknown
}
pub fn title_of(url: &str) -> String {
    let raw = url.trim();
    // 用闭包而不是 `split(['?', '#'])`：数组作为 Pattern 要较新的编译器，闭包在所有版本都行
    let no_query = raw.split(|c| c == '?' || c == '#').next().unwrap_or(raw);
    let tail = no_query
        .trim_end_matches('/')
        .rsplit(|c| c == '/' || c == '\\')
        .next()
        .unwrap_or("")
        .trim();
    if tail.is_empty() {
        raw.to_string()
    } else {
        tail.to_string()
    }
}
pub fn push_detail(url: &str) -> Result<CspDetail, String> {
    let raw = url.trim();
    if raw.is_empty() {
        return Err("推送地址为空".to_string());
    }
    let title = title_of(raw);
    match classify(raw) {
        PushKind::Online => Ok(CspDetail {
            id: raw.to_string(),
            title: title.clone(),
            cover: None,
            description: Some("手机推送的在线地址".to_string()),
            episodes: vec![CspEpisode {
                id: raw.to_string(),
                title,
                flag: FLAG_ONLINE.to_string(),
            }],
        }),
        PushKind::LocalFile => Ok(CspDetail {
            id: raw.to_string(),
            title: title.clone(),
            cover: None,
            description: Some("手机推送的本机文件".to_string()),
            episodes: vec![CspEpisode {
                id: raw.to_string(),
                title,
                flag: FLAG_LOCAL.to_string(),
            }],
        }),
        PushKind::Unknown => Err("不支持此推送地址".into()),
    }
}

/// 不看网络、只看形状：这条推送地址能不能直接被播放器打开
pub fn is_direct_playable(url: &str) -> bool {
    matches!(classify(url), PushKind::Online | PushKind::LocalFile)
}

pub struct Push;

impl Push {
    pub const CLASS: &'static str = CLASS;

    pub fn new() -> Self {
        Self
    }
}

impl Default for Push {
    fn default() -> Self {
        Self::new()
    }
}

/// 统一的"这不是内容源"文案（**用户可见**：不用 `**`，用「」）
fn not_a_source(seg: &str) -> String {
    format!(
        "「手机推送视频」不是内容源：它在本软件里是手机把一条地址（或本机文件）推给电视的入口，\
         原版没有列表接口，只有「拿到地址 → 认出类型 → 交给播放器」。\
         本仓的源契约是「分类 / 列表 / 详情 / 取流」，{seg} 的 id 只能来自列表，\
         而推送入口没有列表 ⇒ 这里不提供数据。推送需要宿主自己的「接收/粘贴地址」入口。"
    )
}

#[async_trait]
impl CspSite for Push {
    fn class(&self) -> &'static str {
        Self::CLASS
    }

    /// 不实现：原版**没有** `homeContent`
    async fn home(&self, _ext: &str) -> Result<CspHome, String> {
        Err(not_a_source("首页"))
    }

    /// 不实现：原版**没有** `categoryContent`
    async fn list(&self, _tid: &str, _page: u32, _ext: &str) -> Result<CspList, String> {
        Err(not_a_source("分类列表"))
    }

    /// 不实现：id 只能由宿主推入，本仓没有这条通道
    ///
    /// ★ 真正可用的逻辑在 [`push_detail`]（纯函数，已测）；这里**不**假装支持，
    ///   否则 UI 上会多一条"点进去能看一片、点第二次啥也没有"的源。
    async fn detail(&self, _id: &str, _ext: &str) -> Result<CspDetail, String> {
        Err(not_a_source("详情"))
    }

    async fn search(&self, _kw: &str, _page: u32, _ext: &str) -> Result<CspList, String> {
        Err(not_a_source("搜索"))
    }

    fn supports_search(&self) -> bool {
        // 订阅里就是 `searchable:0`
        false
    }

    async fn play(&self, _flag: &str, _id: &str, _ext: &str) -> Result<Vec<CspPlay>, String> {
        Err(not_a_source("取流"))
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn local_and_online_and_unknown_are_separated() {
        assert_eq!(classify("file:///storage/emulated/0/a.mp4"), PushKind::LocalFile);
        assert_eq!(classify("https://cdn.example.com/a.m3u8"), PushKind::Online);
        assert_eq!(classify("http://192.168.1.2:8080/a.mp4"), PushKind::Online);
        assert_eq!(classify(""), PushKind::Unknown);
        assert_eq!(classify("magnet:?xt=urn:btih:abc"), PushKind::Unknown);
    }

    #[test]
    fn push_detail_maps_the_three_landings() {
        let d = push_detail("https://cdn.example.com/movie/a.mp4?token=1").expect("直链应能成片");
        assert_eq!(d.episodes.len(), 1, "推送＝一条地址＝一集");
        assert_eq!(d.episodes[0].flag, FLAG_ONLINE);
        assert_eq!(d.episodes[0].title, "a.mp4", "标题取路径最后一段，去掉查询串");
        assert_eq!(d.episodes[0].id, "https://cdn.example.com/movie/a.mp4?token=1");

        let l = push_detail("file:///storage/emulated/0/Download/b.mkv").expect("本机文件应能成片");
        assert_eq!(l.episodes[0].flag, FLAG_LOCAL);
        assert_eq!(l.episodes[0].title, "b.mkv");

        assert!(push_detail("  ").is_err(), "空地址必须 Err");
        assert!(push_detail("magnet:?xt=1").is_err(), "认不出的必须 Err");
    }

    #[test]
    fn flags_are_the_dex_literals() {
        assert_eq!(FLAG_ONLINE, "直连$$$嗅探$$$解析", "DEX 的 vod_play_from 逐字");
        assert_eq!(FLAG_LOCAL, "本地");
        assert_eq!(FLAG_DIRECT, "直连");
    }

    #[test]
    fn title_of_handles_edge_shapes() {
        assert_eq!(title_of("https://a.example/x/y.mp4?q=1#t=2"), "y.mp4");
        assert_eq!(title_of("https://a.example/x/"), "x");
        assert_eq!(title_of("https://a.example"), "a.example");
        assert_eq!(title_of("file:///mnt/m/a.mp4"), "a.mp4");
    }

    #[test]
    fn is_direct_playable_only_for_playable_shapes() {
        assert!(is_direct_playable("https://a.example/a.m3u8"));
        assert!(is_direct_playable("file:///mnt/a.mp4"));
        assert!(!is_direct_playable("unsupported://example"));
        assert!(!is_direct_playable(""));
    }

    // ── ② 契约层：六方法**必须** Err，文案说清性质 ──

    #[tokio::test]
    async fn every_segment_says_this_is_not_a_content_source() {
        let s = Push::new();
        for (seg, e) in [
            ("首页", s.home("").await.err()),
            ("分类", s.list("1", 1, "").await.err()),
            ("详情", s.detail("1", "").await.err()),
            ("搜索", s.search("x", 1, "").await.err()),
            ("取流", s.play("", "1", "").await.err()),
        ] {
            let msg = e.unwrap_or_else(|| panic!("{seg} 必须 Err（推送入口没有内容可取）"));
            assert!(msg.contains("不是内容源"), "{seg} 文案要说明性质：{msg}");
            assert!(msg.contains("推送"), "{seg} 文案要点名它是什么：{msg}");
            assert!(
                !msg.contains("**"),
                "{seg} 是用户可见文案，不许用 ** 强调：{msg}"
            );
        }
    }

    #[test]
    fn search_is_declared_unsupported() {
        assert!(!Push::new().supports_search());
    }

    #[test]
    fn class_name_is_exact() {
        assert_eq!(Push::CLASS, "Push");
    }

    // ── ③ 不注册 ──

    #[test]
    fn must_not_register_this_batch() {
        assert!(
            !crate::csp::is_implemented("csp_Push"),
            "★ 工具类不注册（注册 = 一条首页永远报错的假源）"
        );
        let flat = crate::csp::shared::impl_src_only(include_str!("push.rs"));
        let needle = format!("register_site!({})", "Push");
        assert!(!flat.contains(&needle), "★ 不许写注册行");
    }

    // ── ④ 没有 client ⇒ `.no_proxy()` 不适用（说明而不是漏写）──

    #[test]
    fn no_http_client_so_no_proxy_rule_does_not_apply() {
        let src = crate::csp::shared::impl_src_only(include_str!("push.rs"));
        let needle = format!("Client::{}", "builder");
        assert!(!src.contains(&needle), "★ 本类不该建 client（推送只做分派）");
        assert!(!src.contains(".timeout("), "★ 没有 client 就不该有 timeout");
    }
}
