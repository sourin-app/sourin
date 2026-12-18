//! 分享有效性检查、具体文件标识与选集。分享页本身永不交给播放器。

use serde::{Deserialize, Serialize};

use crate::pan::PanKind;
use crate::pan_check::{CheckOutcome, CheckState, PanChecker};

use super::pan_drive::{DriveEntry, PanDrive};
use super::{CspDetail, CspEpisode, CspPlay};

const FILE_PREFIX: &str = "panfile:";

pub type PanRouting = (std::sync::Arc<crate::proxy::ProxyStore>, String);

tokio::task_local! {
    static SHARE_OPERATION: PanChecker;
}

/// Scoped to this resolve/cleanup future, never shared between playback owners.
/// Capture before the first await; helpers reuse its immutable routing clients.
pub(crate) async fn with_operation<T>(checker: PanChecker, future: impl std::future::Future<Output = T>) -> T {
    SHARE_OPERATION.scope(checker, future).await
}

pub(crate) fn current_operation() -> Option<PanChecker> {
    SHARE_OPERATION.try_with(Clone::clone).ok()
}

pub(crate) fn operation_checker(routing: Option<&PanRouting>) -> Result<PanChecker, String> {
    if let Some(checker) = current_operation() { return Ok(checker); }
    let checker = crate::pan_check::global_checker();
    match routing {
        Some((store, provider)) => checker.for_share_operation(store.clone(), provider),
        None => Ok(checker.clone()),
    }
}


#[derive(Debug, Clone, Default)]
pub struct EpisodeSpec {
    pub title: String,
    pub order: Option<u32>,
}

/// 只存稳定文件 id；临时 stoken/fid_token 必须在播放时重新配对取得。
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ShareFileRef {
    pub kind: String,
    pub share_id: String,
    pub passcode: String,
    pub fid: String,
}

pub fn encode_file_id(kind: PanKind, share_id: &str, passcode: &str, fid: &str) -> String {
    let file = ShareFileRef {
        kind: kind.code().to_string(),
        share_id: share_id.to_string(),
        passcode: passcode.to_string(),
        fid: fid.to_string(),
    };
    format!("{FILE_PREFIX}{}", super::shared::b64_encode_url(
        &serde_json::to_vec(&file).expect("share file reference serializes")
    ))
}

pub fn decode_file_id(id: &str) -> Result<ShareFileRef, String> {
    let encoded = id.strip_prefix(FILE_PREFIX).ok_or("不是网盘文件标识")?;
    let bytes = super::shared::b64_decode(encoded)?;
    let file: ShareFileRef = serde_json::from_slice(&bytes).map_err(|_| "网盘文件标识无效")?;
    if kind_of_code(&file.kind).is_none()
        || [&file.share_id, &file.fid].iter().any(|v| v.is_empty() || v.chars().any(char::is_control))
        || file.passcode.chars().any(char::is_control)
    {
        return Err("网盘文件标识无效".into());
    }
    Ok(file)
}

pub fn is_file_id(id: &str) -> bool {
    id.starts_with(FILE_PREFIX)
}

pub fn kind_of_code(code: &str) -> Option<PanKind> {
    [
        PanKind::Quark, PanKind::Uc, PanKind::Baidu, PanKind::Aliyun, PanKind::Xunlei,
        PanKind::Pan115, PanKind::Pan123, PanKind::Tianyi, PanKind::Guangya, PanKind::Caiyun,
    ].into_iter().find(|kind| kind.code() == code)
}

pub fn share_url(kind: PanKind, share_id: &str, passcode: &str) -> Result<String, String> {
    if kind == PanKind::Caiyun {
        if share_id.is_empty() || share_id.chars().any(|c| c.is_control() || matches!(c, '/' | '?' | '#' | '&')) {
            return Err("网盘分享地址无效".into());
        }
        let mut url = reqwest::Url::parse("https://yun.139.com/shareweb/")
            .map_err(|_| "网盘分享地址无效")?;
        let fragment = if passcode.is_empty() {
            format!("/w/i/{share_id}")
        } else {
            let mut qp = reqwest::Url::parse("https://yun.139.com/")
                .map_err(|_| "网盘分享地址无效")?;
            qp.query_pairs_mut().append_pair("pwd", passcode);
            format!("/w/i/{share_id}?{}", qp.query().unwrap_or(""))
        };
        url.set_fragment(Some(&fragment));
        return Ok(url.to_string());
    }
    let base = match kind {
        PanKind::Quark => "https://pan.quark.cn/s/",
        PanKind::Uc => "https://drive.uc.cn/s/",
        PanKind::Baidu => "https://pan.baidu.com/s/",
        PanKind::Aliyun => "https://www.aliyundrive.com/s/",
        PanKind::Xunlei => "https://pan.xunlei.com/s/",
        PanKind::Pan115 => "https://115.com/s/",
        PanKind::Pan123 => "https://www.123pan.com/s/",
        PanKind::Tianyi => "https://cloud.189.cn/t/",
        PanKind::Guangya => "https://www.guangyapan.com/s/",
        PanKind::Caiyun | PanKind::Unknown => return Err("无法识别网盘种类".into()),
    };
    let mut url = reqwest::Url::parse(base).map_err(|_| "网盘分享地址无效")?;
    url.path_segments_mut().map_err(|_| "网盘分享地址无效")?.pop_if_empty().push(share_id);
    if !passcode.is_empty() {
        url.query_pairs_mut().append_pair("pwd", passcode);
    }
    Ok(url.to_string())
}

/// 已知死链/提取码错误立即终止；不确定时必须由真实列文件请求再次验证。
pub fn validity_gate(outcome: &CheckOutcome) -> Result<(), String> {
    match outcome.state {
        CheckState::Bad => Err(format!("网盘链接无效：{}", outcome.summary)),
        CheckState::Locked => Err(format!("这个网盘分享需要正确的提取码：{}", outcome.summary)),
        CheckState::Ok | CheckState::Uncertain | CheckState::Unsupported => Ok(()),
    }
}

pub async fn check_before_listing(checker: &PanChecker, url: &str, pwd: &str) -> Result<CheckOutcome, String> {
    let (outcome, _, _) = checker.check_one(url, Some(pwd)).await;
    validity_gate(&outcome)?;
    Ok(outcome)
}

/// 年份/分辨率不作为集号。文件名中的显式 E/EP/第N集 或独立短数字可识别。
pub fn episode_number(text: &str) -> Option<u32> {
    let stem = if super::pan_drive::is_video_name(text) {
        let text = text.rsplit('/').next().unwrap_or(text);
        text.rsplit_once('.').map(|(stem, _)| stem).unwrap_or(text)
    } else { text };
    let chars: Vec<char> = stem.trim().chars().collect();
    let mut found = None;
    let mut i = 0;
    while i < chars.len() {
        if !chars[i].is_ascii_digit() { i += 1; continue; }
        let start = i;
        while i < chars.len() && chars[i].is_ascii_digit() { i += 1; }
        let number: String = chars[start..i].iter().collect();
        let n = number.parse::<u32>().ok()?;
        let prev = start.checked_sub(1).and_then(|p| chars.get(p)).copied();
        let next = chars.get(i).copied();
        let e_prefix = prev.is_some_and(|c| c.eq_ignore_ascii_case(&'e')) && (
            start == 1 || (start >= 2 && is_separator(chars[start - 2]))
                || {
                    let before: String = chars[..start.saturating_sub(1)].iter().rev()
                        .take_while(|c| !is_separator(**c) && **c != '/').collect::<String>()
                        .chars().rev().collect();
                    before.strip_prefix(['s', 'S']).is_some_and(|digits| !digits.is_empty() && digits.chars().all(|c| c.is_ascii_digit()))
                }
        );
        let ep_prefix = start >= 2
            && chars[start - 2..start].iter().collect::<String>().eq_ignore_ascii_case("ep")
            && (start == 2 || is_separator(chars[start - 3]));
        let explicit = matches!(next, Some('集' | '话' | '期' | '回')) || e_prefix || ep_prefix;
        let boundary = (start == 0 || prev.is_some_and(is_separator))
            && (i == chars.len() || next.is_some_and(is_separator));
        if n > 0 && n <= 999 && (explicit || (boundary && number.len() <= 3)) {
            if found.is_some_and(|old| old != n) { return None; }
            found = Some(n);
        }
    }
    found
}

fn is_separator(c: char) -> bool {
    c.is_whitespace() || "._-[]()【】（）".contains(c)
}

fn normalized_stem(text: &str) -> String {
    let text = text.rsplit('/').next().unwrap_or(text);
    let stem = if super::pan_drive::is_video_name(text) {
        text.rsplit_once('.').map(|(stem, _)| stem).unwrap_or(text)
    } else { text };
    stem.chars().filter(|c| !is_separator(*c)).flat_map(char::to_lowercase).collect()
}

/// 精确文件名或唯一集号才能选中；模糊包含关系不够证明是哪一集。
pub fn pick_episode_index(spec: &EpisodeSpec, names: &[String]) -> Result<usize, String> {
    if names.is_empty() {
        return Err("分享里没有可播放的视频文件".into());
    }
    let title = normalized_stem(&spec.title);
    if !title.is_empty() {
        let exact: Vec<usize> = names.iter().enumerate()
            .filter(|(_, name)| normalized_stem(name) == title).map(|(i, _)| i).collect();
        match exact.as_slice() {
            [i] => return Ok(*i),
            [] => {}
            _ => return Err("分享里有多个同名视频，请在文件列表里选择具体文件".into()),
        }
    }
    let desired = episode_number(&spec.title).or(spec.order.filter(|n| *n > 0));
    if let Some(order) = desired {
        let matches: Vec<usize> = names.iter().enumerate()
            .filter(|(_, name)| episode_number(name) == Some(order)).map(|(i, _)| i).collect();
        match matches.as_slice() {
            [i] => return Ok(*i),
            [] => {}
            _ => return Err(format!("第{order}集有多个视频版本，请在文件列表里选择具体文件")),
        }
        // 电影通常有 order=1，但唯一视频文件不一定叫「第1集」。
        if order == 1 && names.len() == 1 && episode_number(&spec.title).is_none() && episode_number(&names[0]).is_none() {
            return Ok(0);
        }
        return Err(format!("分享里没有对应第{order}集的视频，请刷新详情后选择具体文件"));
    }
    if names.len() == 1 { return Ok(0); }
    Err("分享里有多个视频，请刷新详情后选择具体文件".into())
}

pub fn pick_episode_file<'a>(spec: &EpisodeSpec, files: &'a [DriveEntry], fid: Option<&str>) -> Result<&'a DriveEntry, String> {
    let files: Vec<&DriveEntry> = files.iter()
        .filter(|f| !f.is_dir && f.size > 0 && super::pan_drive::is_video_name(&f.name)).collect();
    if let Some(fid) = fid {
        return files.into_iter().find(|f| f.fid == fid)
            .ok_or_else(|| "所选视频已不在分享里，请刷新详情后重新选集".into());
    }
    let names: Vec<String> = files.iter().map(|f| f.name.clone()).collect();
    Ok(files[pick_episode_index(spec, &names)?])
}

/// 生产与协议回放共用此入口：检查 → 列真实文件 → 选文件 → 转存 → 取媒体地址。
pub async fn resolve_family_with(
    checker: &PanChecker, drive: &PanDrive, url: &str, share_id: &str,
    passcode: &str, fid: Option<&str>, spec: &EpisodeSpec,
) -> Result<Vec<CspPlay>, String> {
    check_before_listing(checker, url, passcode).await?;
    let cookie = drive.cookie().ok_or_else(|| format!(
        "NEED_LOGIN:{}|还未登录{}账号，请前往账号中心登录",
        drive.kind().code(), drive.kind().display()
    ))?;
    let files = drive.share_video_files(&cookie, share_id, passcode, "0").await?;
    let selected = pick_episode_file(spec, &files, fid)?;
    // 验证/选片失败不动网盘，转存前才收走上一次临时文件。
    let _mutation = super::pan_playback_guard::mutation_lock(drive.kind().code()).await;
    super::pan_playback_guard::check_current()?;
    drive.purge_previous_with_cookie(&cookie).await;
    super::pan_playback_guard::check_current()?;
    let mut plays = drive.degrade_attempt_all(&cookie, share_id, passcode, selected).await?;
    super::pan_playback_guard::check_current()?;
    let fallback_label = format!("{} · {}", drive.kind().display(), selected.name);
    if plays.len() == 1 {
        plays[0].label = Some(fallback_label);
    } else {
        for play in &mut plays {
            let has_label = play.label.as_deref().is_some_and(|l| !l.trim().is_empty());
            if !has_label {
                play.label = Some(fallback_label.clone());
            }
        }
    }
    Ok(plays)
}

pub async fn resolve_family(url: &str, fid: Option<&str>, spec: &EpisodeSpec) -> Result<Vec<CspPlay>, String> {
    let share = super::pan_share_play::parse_share_page(url).ok_or("网盘分享地址无效")?;
    let drive = super::pan_share_play::drive_for(share.kind).ok_or("该网盘的分享解析尚未接入")?;
    let checker = operation_checker(None)?;
    resolve_family_with(&checker, &drive, url,
        &share.share_id, &share.passcode, fid, spec).await
}

pub async fn resolve_share(url: &str, fid: Option<&str>, spec: &EpisodeSpec) -> Result<Vec<CspPlay>, String> {
    if super::pan_share_play::parse_share_page(url).is_some() {
        return resolve_family(url, fid, spec).await;
    }
    let share = crate::pan::parse_share(url);
    let passcode = share.pwd_in_url.as_deref().unwrap_or("");
    let checker = operation_checker(None)?;
    let outcome = check_before_listing(&checker, url, passcode).await?;
    match share.kind {
        PanKind::Xunlei => super::pan_xunlei_play::resolve_selected(&share.share_id, passcode, fid, spec)
            .await
            .map(|play| vec![play]),
        // 百度使用真实文件标识与完整下载直链，不把分享页交回播放器。
        PanKind::Baidu => super::pan_baidu_play::resolve_selected(&share.share_id, passcode, fid, spec)
            .await
            .map(|play| vec![play]),
        PanKind::Aliyun => super::pan_ali_play::resolve_selected(&share.share_id, passcode, fid, spec).await,
        PanKind::Caiyun => super::pan_139_play::resolve_selected(&share.share_id, passcode, fid, spec).await,
        _ => Err(format!("{}的分享播放尚未接入：{}", share.kind.display(), outcome.summary)),
    }
}

pub async fn resolve_file_id(id: &str, spec: &EpisodeSpec) -> Result<Vec<CspPlay>, String> {
    let file = decode_file_id(id)?;
    let kind = kind_of_code(&file.kind).ok_or("无法识别网盘种类")?;
    let url = share_url(kind, &file.share_id, &file.passcode)?;
    resolve_share(&url, Some(&file.fid), spec).await
}

pub async fn family_episodes(url: &str, flag: &str) -> Result<Vec<CspEpisode>, String> {
    family_episodes_at(url, flag, "0").await
}

pub async fn family_episodes_at(url: &str, flag: &str, folder: &str) -> Result<Vec<CspEpisode>, String> {
    family_episodes_at_with_routing(url, flag, folder, None).await
}

pub(crate) async fn family_episodes_at_with_routing(url: &str, flag: &str, folder: &str, routing: Option<&PanRouting>) -> Result<Vec<CspEpisode>, String> {
    let checker = operation_checker(routing)?;
    family_episodes_using(url, flag, folder, &checker).await
}

#[derive(Debug, Clone)]
pub struct ExpandDetailOutcome {
    pub detail: CspDetail,
    pub dropped_dead_count: usize,
    pub all_dead_reason: Option<String>,
}

enum ShareExpandFailure {
    Dead(String),
    Retain(String),
}

impl ShareExpandFailure {
    fn into_message(self) -> String {
        match self {
            ShareExpandFailure::Dead(msg) | ShareExpandFailure::Retain(msg) => msg,
        }
    }
}

async fn check_before_listing_classified(
    checker: &PanChecker,
    url: &str,
    pwd: &str,
) -> Result<CheckOutcome, ShareExpandFailure> {
    let (outcome, _, _) = checker.check_one(url, Some(pwd)).await;
    match outcome.state {
        CheckState::Bad => Err(ShareExpandFailure::Dead(format!(
            "网盘链接无效：{}",
            outcome.summary
        ))),
        CheckState::Locked => Err(ShareExpandFailure::Retain(format!(
            "这个网盘分享需要正确的提取码：{}",
            outcome.summary
        ))),
        CheckState::Ok | CheckState::Uncertain | CheckState::Unsupported => Ok(outcome),
    }
}

fn classify_listing_error(err: String) -> ShareExpandFailure {
    if crate::pan_check::is_dead_upstream_text(&err) {
        ShareExpandFailure::Dead(err)
    } else {
        ShareExpandFailure::Retain(err)
    }
}

async fn family_episodes_using_classified(
    url: &str,
    flag: &str,
    folder: &str,
    checker: &PanChecker,
) -> Result<Vec<CspEpisode>, ShareExpandFailure> {
    let share = super::pan_share_play::parse_share_page(url)
        .ok_or_else(|| ShareExpandFailure::Dead("网盘分享地址无效".into()))?;
    check_before_listing_classified(checker, url, &share.passcode).await?;
    let mut drive = super::pan_share_play::drive_for(share.kind)
        .ok_or_else(|| ShareExpandFailure::Retain("该网盘的分享解析尚未接入".into()))?;
    if let Some(client) = checker.drive_client() { drive = drive.with_client(client); }
    // 浏览分享无需账号；取流入口再要求登录。
    let files = drive
        .share_video_files("", &share.share_id, &share.passcode, folder)
        .await
        .map_err(classify_listing_error)?;
    Ok(files.into_iter().map(|f| CspEpisode {
        id: encode_file_id(share.kind, &share.share_id, &share.passcode, &f.fid),
        title: f.name,
        flag: flag.to_string(),
    }).collect())
}

async fn family_episodes_using(url: &str, flag: &str, folder: &str, checker: &PanChecker) -> Result<Vec<CspEpisode>, String> {
    family_episodes_using_classified(url, flag, folder, checker)
        .await
        .map_err(ShareExpandFailure::into_message)
}

pub async fn share_episodes(url: &str, flag: &str) -> Result<Vec<CspEpisode>, String> {
    share_episodes_with_routing(url, flag, None).await
}

pub(crate) async fn share_episodes_with_routing(url: &str, flag: &str, routing: Option<&PanRouting>) -> Result<Vec<CspEpisode>, String> {
    let checker = operation_checker(routing)?;
    share_episodes_using(url, flag, &checker).await
}

async fn share_episodes_using_classified(
    url: &str,
    flag: &str,
    checker: &PanChecker,
) -> Result<Vec<CspEpisode>, ShareExpandFailure> {
    if super::pan_share_play::parse_share_page(url).is_some() {
        return family_episodes_using_classified(url, flag, "0", checker).await;
    }
    let share = crate::pan::parse_share(url);
    let passcode = share.pwd_in_url.as_deref().unwrap_or("");
    let outcome = check_before_listing_classified(checker, url, passcode).await?;
    match share.kind {
        PanKind::Baidu => {
            let files = super::pan_baidu_play::list_share_files_with_client(
                &super::pan_baidu_play::BaiduEndpoints::default(),
                &share.share_id,
                passcode,
                checker.baidu_client(),
            )
            .await
            .map_err(classify_listing_error)?;
            Ok(baidu_episodes(&share.share_id, passcode, flag, files))
        }
        PanKind::Xunlei => {
            let files = match checker.xunlei_client() {
                Some(client) => super::pan_xunlei_play::list_share_files_with_client(&share.share_id, passcode, client).await,
                None => super::pan_xunlei_play::list_share_files(&share.share_id, passcode).await,
            }
            .map_err(classify_listing_error)?;
            Ok(files.into_iter().map(|f| CspEpisode {
                id: encode_file_id(share.kind, &share.share_id, passcode, &f.id),
                title: f.name,
                flag: flag.to_string(),
            }).collect())
        }
        PanKind::Aliyun => {
            let files = match checker.aliyun_client() {
                Some(client) => super::pan_ali_play::list_share_files_with_client(&share.share_id, passcode, client).await,
                None => super::pan_ali_play::list_share_files(&share.share_id, passcode).await,
            }
            .map_err(classify_listing_error)?;
            Ok(files.into_iter().map(|f| CspEpisode {
                id: encode_file_id(share.kind, &share.share_id, passcode, &f.fid),
                title: f.name,
                flag: flag.to_string(),
            }).collect())
        }
        PanKind::Caiyun => {
            let files = match checker.caiyun_client() {
                Some(client) => super::pan_139_play::list_share_files_with_client(&share.share_id, passcode, client).await,
                None => super::pan_139_play::list_share_files(&share.share_id, passcode).await,
            }
            .map_err(classify_listing_error)?;
            Ok(files.into_iter().map(|f| CspEpisode {
                id: encode_file_id(share.kind, &share.share_id, passcode, &f.fid),
                title: f.name,
                flag: flag.to_string(),
            }).collect())
        }
        _ => Err(ShareExpandFailure::Retain(format!(
            "{}的分享文件列表尚未接入：{}",
            share.kind.display(),
            outcome.summary
        ))),
    }
}

async fn share_episodes_using(url: &str, flag: &str, checker: &PanChecker) -> Result<Vec<CspEpisode>, String> {
    share_episodes_using_classified(url, flag, checker)
        .await
        .map_err(ShareExpandFailure::into_message)
}

pub(crate) fn baidu_episodes(share_id: &str, passcode: &str, flag: &str, files: Vec<DriveEntry>) -> Vec<CspEpisode> {
    files.into_iter().map(|file| CspEpisode {
        id: encode_file_id(PanKind::Baidu, share_id, passcode, &file.fid),
        title: file.name,
        flag: flag.into(),
    }).collect()
}

pub(crate) fn share_page_payload(id: &str) -> String {
    super::app99::episode_url(id)
        .unwrap_or_else(|| id.split_once('\u{1}').map(|(_, tail)| tail).unwrap_or(id).to_string())
}

fn pan_short_label(kind: PanKind) -> &'static str {
    match kind {
        PanKind::Quark => "夸克",
        PanKind::Uc => "UC",
        PanKind::Baidu => "百度",
        PanKind::Aliyun => "阿里",
        PanKind::Xunlei => "迅雷",
        PanKind::Caiyun => "移动",
        _ => kind.display(),
    }
}

/// 剥离同一分享展开后集名的公共目录前缀（仅在至少 2 集且剥离后均非空时生效）。
fn strip_common_dir_prefix(episodes: &mut [CspEpisode]) {
    if episodes.len() < 2 {
        return;
    }
    loop {
        let Some((first_dir, _)) = episodes[0].title.split_once('/') else {
            break;
        };
        if first_dir.is_empty() {
            break;
        }
        let prefix = format!("{first_dir}/");
        let can_strip = episodes.iter().all(|ep| {
            ep.title
                .strip_prefix(&prefix)
                .is_some_and(|rest| !rest.is_empty())
        });
        if !can_strip {
            break;
        }
        for ep in episodes.iter_mut() {
            if let Some(rest) = ep.title.strip_prefix(&prefix) {
                ep.title = rest.to_string();
            }
        }
    }
}

/// 当同一作品包含多个网盘分享且原 `flag` 冲突时，为冲突组内各分享分配独立线路名。
fn resolve_share_flags(
    episodes: &[CspEpisode],
    share_kinds: &std::collections::HashMap<usize, PanKind>,
    dead_indices: &std::collections::HashSet<usize>,
) -> std::collections::HashMap<usize, String> {
    let mut alive_shares: Vec<(usize, PanKind, &str)> = Vec::new();
    for (index, episode) in episodes.iter().enumerate() {
        if dead_indices.contains(&index) {
            continue;
        }
        if let Some(&kind) = share_kinds.get(&index) {
            alive_shares.push((index, kind, episode.flag.as_str()));
        }
    }
    let mut out = std::collections::HashMap::new();
    if alive_shares.len() < 2 {
        return out;
    }

    let mut groups: std::collections::HashMap<&str, Vec<(usize, PanKind)>> =
        std::collections::HashMap::new();
    for (index, kind, flag) in alive_shares {
        groups.entry(flag).or_default().push((index, kind));
    }

    for (orig_flag, members) in groups {
        let needs_split = members.len() >= 2 || orig_flag.trim().is_empty();
        if !needs_split {
            continue;
        }
        let mut kind_totals: std::collections::HashMap<&'static str, usize> =
            std::collections::HashMap::new();
        for &(_, kind) in &members {
            *kind_totals.entry(pan_short_label(kind)).or_insert(0) += 1;
        }
        let mut kind_seen: std::collections::HashMap<&'static str, usize> =
            std::collections::HashMap::new();
        for (index, kind) in members {
            let short = pan_short_label(kind);
            let total = kind_totals[short];
            let label = if total == 1 {
                short.to_string()
            } else {
                let seq = kind_seen.entry(short).or_insert(0);
                *seq += 1;
                format!("{short} {seq}")
            };
            out.insert(index, label);
        }
    }
    out
}

/// 只展开本来把整份分享当一集的线路。真实文件 id/媒体直链保持原样。
pub async fn expand_detail(detail: CspDetail) -> CspDetail {
    expand_detail_with_routing(detail, None).await
}

pub(crate) async fn expand_detail_with_routing(detail: CspDetail, routing: Option<&PanRouting>) -> CspDetail {
    expand_detail_with_budget(detail, routing, std::time::Duration::from_secs(75)).await
}

pub(crate) async fn expand_detail_with_budget(
    detail: CspDetail,
    routing: Option<&PanRouting>,
    budget: std::time::Duration,
) -> CspDetail {
    expand_detail_with_options(detail, routing, budget, false).await.detail
}

pub(crate) async fn expand_detail_with_options(
    mut detail: CspDetail,
    routing: Option<&PanRouting>,
    budget: std::time::Duration,
    drop_all_bad: bool,
) -> ExpandDetailOutcome {
    let mut join = tokio::task::JoinSet::new();
    let sem = std::sync::Arc::new(tokio::sync::Semaphore::new(4));
    let mut shares = std::collections::HashMap::<String, Vec<usize>>::new();
    let mut share_kinds = std::collections::HashMap::<usize, PanKind>::new();
    for (index, episode) in detail.episodes.iter().enumerate() {
        let url = share_page_payload(&episode.id);
        let share = crate::pan::parse_share(&url);
        if !matches!(share.kind, PanKind::Quark | PanKind::Uc | PanKind::Xunlei | PanKind::Baidu | PanKind::Aliyun | PanKind::Caiyun) || share.share_id.is_empty() { continue; }
        share_kinds.insert(index, share.kind);
        shares.entry(url).or_default().push(index);
    }
    if shares.is_empty() {
        return ExpandDetailOutcome { detail, dropped_dead_count: 0, all_dead_reason: None };
    }
    let checker = match operation_checker(routing) {
        Ok(checker) => checker,
        Err(_) => {
            crate::applog::write_file_log("PAN", "分享文件网络配置不可用，保留待检查的分享入口");
            return ExpandDetailOutcome { detail, dropped_dead_count: 0, all_dead_reason: None };
        }
    };
    // Prioritize the first visible choices rather than HashMap iteration order.
    let mut shares: Vec<_> = shares.into_iter().collect();
    shares.sort_by_key(|(_, indexes)| indexes[0]);
    for (url, indexes) in shares {
        let sem = sem.clone();
        let checker = checker.clone();
        join.spawn(async move {
            let _permit = sem.acquire_owned().await;
            (indexes, share_episodes_using_classified(&url, "", &checker).await)
        });
    }
    let mut expanded = std::collections::HashMap::new();
    let mut dead_indices = std::collections::HashSet::new();
    let mut first_dead_reason: Option<String> = None;
    let deadline = tokio::time::Instant::now() + budget;
    while !join.is_empty() {
        let done = match tokio::time::timeout_at(deadline, join.join_next()).await {
            Ok(Some(done)) => done,
            _ => {
                crate::applog::write_file_log("PAN", "分享文件展开超过总预算，保留待检查的分享入口");
                join.abort_all();
                break;
            }
        };
        match done {
            Ok((indexes, Ok(episodes))) => {
                if episodes.is_empty() { continue; }
                let mut cleaned = episodes;
                strip_common_dir_prefix(&mut cleaned);
                for index in indexes {
                    expanded.insert(index, cleaned.clone());
                }
            }
            Ok((indexes, Err(ShareExpandFailure::Dead(reason)))) => {
                first_dead_reason.get_or_insert(reason);
                for index in indexes {
                    dead_indices.insert(index);
                }
            }
            // 上游错误可能带分享地址或 token，只记类别和保留入口的事实。
            Ok((indexes, Err(ShareExpandFailure::Retain(_)))) => crate::applog::write_file_log("PAN", &format!(
                "分享文件展开失败，保留 {} 个入口；点击时需重新检查", indexes.len()
            )),
            Err(_) => crate::applog::write_file_log("PAN", "分享文件展开任务异常，保留待检查的分享入口"),
        }
    }
    let resolved_flags = if expanded.len() >= 2 {
        resolve_share_flags(&detail.episodes, &share_kinds, &dead_indices)
    } else {
        std::collections::HashMap::new()
    };
    let mut episodes = Vec::new();
    let mut seen = std::collections::HashSet::new();
    for (index, episode) in detail.episodes.iter().enumerate() {
        if dead_indices.contains(&index) {
            continue;
        }
        let target_flag = resolved_flags
            .get(&index)
            .cloned()
            .unwrap_or_else(|| episode.flag.clone());
        if let Some(mut list) = expanded.remove(&index) {
            for ep in &mut list {
                ep.flag = target_flag.clone();
            }
            for ep in list {
                if seen.insert((ep.flag.clone(), ep.id.clone())) { episodes.push(ep); }
            }
        } else {
            let mut retained = episode.clone();
            retained.flag = target_flag;
            if seen.insert((retained.flag.clone(), retained.id.clone())) {
                episodes.push(retained);
            }
        }
    }
    if !dead_indices.is_empty() && episodes.is_empty() {
        if drop_all_bad {
            let dropped = dead_indices.len();
            crate::applog::write_file_log("PAN", &format!("分享链接全部失效，已剔除 {dropped} 个无效入口"));
            detail.episodes = Vec::new();
            return ExpandDetailOutcome {
                detail,
                dropped_dead_count: dropped,
                all_dead_reason: Some(first_dead_reason.unwrap_or_else(|| "网盘分享链接均已失效".into())),
            };
        }
        crate::applog::write_file_log("PAN", &format!(
            "全部 {} 个分享入口失效，当前调用保留原始条目供上层处理", dead_indices.len()
        ));
        return ExpandDetailOutcome { detail, dropped_dead_count: 0, all_dead_reason: None };
    }
    let dropped_dead_count = dead_indices.len();
    if dropped_dead_count > 0 {
        crate::applog::write_file_log("PAN", &format!(
            "分享文件展开剔除 {dropped_dead_count} 个已失效链接"
        ));
    }
    detail.episodes = episodes;
    ExpandDetailOutcome { detail, dropped_dead_count, all_dead_reason: None }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn file(fid: &str, name: &str, size: u64) -> DriveEntry {
        DriveEntry { fid: fid.into(), name: name.into(), size, is_dir: false, fid_token: None }
    }

    #[tokio::test]
    async fn qiwei_preload_budget_keeps_every_unresolved_share_and_cancels_waiting_requests() {
        use std::sync::{Arc, atomic::{AtomicUsize, Ordering}};
        use crate::csp::http_context::test_support::custom;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let proxy = format!("http://{}", listener.local_addr().unwrap());
        let accepted = Arc::new(AtomicUsize::new(0));
        let observed = accepted.clone();
        let server = tokio::spawn(async move {
            let mut sockets = Vec::new();
            while let Ok((socket, _)) = listener.accept().await {
                observed.fetch_add(1, Ordering::SeqCst);
                sockets.push(socket);
            }
        });
        let store = Arc::new(crate::proxy::ProxyStore::new());
        custom(&store, &proxy);
        let routing = (store, "qiwei-budget-fixture".into());
        let episodes: Vec<_> = (0..12).map(|index| CspEpisode {
            id: format!("https://pan.quark.cn/s/qiweiBudget{index}"),
            title: format!("Choice {index}"), flag: "Quark".into(),
        }).collect();
        let original: Vec<_> = episodes.iter().map(|e| (e.id.clone(), e.title.clone(), e.flag.clone())).collect();
        let detail = CspDetail {id:"movie".into(),title:"Film".into(),cover:Some("cover.jpg".into()),episodes,..Default::default()};
        let started = std::time::Instant::now();
        let result = expand_detail_with_budget(detail, Some(&routing), std::time::Duration::from_millis(200)).await;
        assert!(started.elapsed() < std::time::Duration::from_secs(3));
        assert_eq!(result.cover.as_deref(), Some("cover.jpg"));
        assert_eq!(result.episodes.iter().map(|e| (e.id.clone(),e.title.clone(),e.flag.clone())).collect::<Vec<_>>(), original);
        assert!(accepted.load(Ordering::SeqCst) > 0, "a real proxy request must be pending");
        tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        let count = accepted.load(Ordering::SeqCst);
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
        assert_eq!(accepted.load(Ordering::SeqCst), count, "queued shares must not start after the budget expires");
        server.abort();
        let _ = server.await;
    }

    #[test]
    fn file_reference_roundtrips_and_does_not_store_temporary_tokens() {
        let id = encode_file_id(PanKind::Quark, "share1", "a+b", "file2");
        let out = decode_file_id(&id).unwrap();
        assert_eq!(out.kind, "quark");
        assert_eq!(out.share_id, "share1");
        assert_eq!(out.passcode, "a+b");
        assert_eq!(out.fid, "file2");
        assert!(is_file_id(&id));
        assert!(decode_file_id("panfile:invalid").is_err());
        assert!(decode_file_id(&encode_file_id(PanKind::Quark, "s", "", "")).is_err());
    }

    #[test]
    fn file_reference_urlsafe_unicode_payload_roundtrips() {
        let fid = "文件\u{ffff}";
        let id = encode_file_id(PanKind::Uc, "分享", "口令", fid);
        assert!(id.contains('-') || id.contains('_'), "夹具必须实际覆盖URL-safe字母表");
        let out = decode_file_id(&id).unwrap();
        assert_eq!(out.kind, "uc");
        assert_eq!(out.share_id, "分享");
        assert_eq!(out.passcode, "口令");
        assert_eq!(out.fid, fid);
    }

    #[test]
    fn share_payload_extracts_structured_and_legacy_source_episode_ids() {
        let url = "https://pan.quark.cn/s/fixture?pwd=ab";
        let id = format!("app99:{}", super::super::shared::b64_encode(&serde_json::to_vec(
            &serde_json::json!({"url":url,"code":"line","title":"第3集","index":3})
        ).unwrap()));
        assert_eq!(share_page_payload(&id), url);
        assert_eq!(share_page_payload(&format!("line\u{1}{url}")), url);
        assert_eq!(share_page_payload(url), url);
        assert_eq!(share_page_payload("https://cdn.example/movie.mp4"), "https://cdn.example/movie.mp4");
    }

    #[test]
    fn chooses_explicit_episode_not_largest_or_similar_title() {
        let files = [file("first", "第1集.mkv", 9000), file("third", "第3集.mkv", 1000)];
        let spec = EpisodeSpec { title: "第3集".into(), order: Some(3) };
        assert_eq!(pick_episode_file(&spec, &files, None).unwrap().fid, "third");
        let unrelated = vec!["第13集.mkv".into(), "第30集.mkv".into()];
        assert!(pick_episode_index(&spec, &unrelated).is_err());
    }

    #[test]
    fn exact_file_id_beats_title_and_duplicate_episode_versions() {
        let files = [file("a", "第3集.mkv", 1000), file("b", "第3集.mp4", 2000)];
        let spec = EpisodeSpec { title: "第3集".into(), order: Some(3) };
        assert!(pick_episode_file(&spec, &files, None).is_err());
        assert_eq!(pick_episode_file(&spec, &files, Some("b")).unwrap().fid, "b");
        assert!(pick_episode_file(&spec, &files, Some("missing")).is_err());
    }

    #[test]
    fn ignores_empty_files_and_does_not_guess_for_multi_file_shares() {
        let files = [file("empty", "第3集.mkv", 0), file("real", "第3集.mp4", 10)];
        let spec = EpisodeSpec { title: "第3集".into(), order: None };
        assert_eq!(pick_episode_file(&spec, &files, None).unwrap().fid, "real");
        assert!(pick_episode_index(&EpisodeSpec::default(), &["A.mkv".into(), "B.mkv".into()]).is_err());
        assert_eq!(pick_episode_index(&EpisodeSpec { title: "正片".into(), order: Some(1) }, &["电影.mkv".into()]).unwrap(), 0);
        assert!(pick_episode_index(&EpisodeSpec { title: "未知标题".into(), order: Some(2) }, &["电影.mkv".into()]).is_err());
    }

    #[test]
    fn episode_numbers_are_narrow() {
        for (name, number) in [("第03集", 3), ("03.mp4", 3), ("EP07.mkv", 7), ("S01E09.mkv", 9), ("剧.12.1080p.mkv", 12), ("第1季/EP03.WEBRip.mkv", 3)] {
            assert_eq!(episode_number(name), Some(number), "{name}");
        }
        for name in ["1080P", "2023", "2023.mkv", "Movie.2023.1080p.mkv", "03/45", "第3集第4集", "第3季", "Movie2.mkv"] {
            assert_eq!(episode_number(name), None, "{name}");
        }
    }

    #[test]
    fn invalid_and_locked_stop_before_listing_but_uncertain_needs_listing() {
        for state in [CheckState::Bad, CheckState::Locked] {
            assert!(validity_gate(&CheckOutcome { state, summary: "检查原文".into(), cacheable: true }).is_err());
        }
        for state in [CheckState::Ok, CheckState::Uncertain, CheckState::Unsupported] {
            assert!(validity_gate(&CheckOutcome { state, summary: "检查原文".into(), cacheable: false }).is_ok());
        }
        // 放行预检不确定态不是放行媒体；没有真实文件仍然不可选。
        assert!(pick_episode_file(&EpisodeSpec::default(), &[], None).is_err());
    }

    #[tokio::test(flavor = "current_thread")]
    async fn expand_detail_drops_dead_share_when_other_entries_remain_and_preserves_single_by_default() {
        use axum::response::IntoResponse;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let server = tokio::spawn(async move {
            let app = axum::Router::new().fallback(|req: axum::extract::Request| async move {
                let path = req.uri().path().to_string();
                if path.contains("/page/") {
                    return "share page".into_response();
                }
                if path.contains("/token") {
                    let body = axum::body::to_bytes(req.into_body(), 4096).await.unwrap();
                    let v: serde_json::Value = serde_json::from_slice(&body).unwrap_or_default();
                    let id = v["pwd_id"].as_str().unwrap_or("");
                    return match id {
                        "deadShare" => r#"{"status":41003,"message":"分享已过期"}"#.into_response(),
                        "lockedShare" => r#"{"status":41009,"message":"需要提取码"}"#.into_response(),
                        _ => (axum::http::StatusCode::INTERNAL_SERVER_ERROR, "busy").into_response(),
                    };
                }
                axum::http::StatusCode::NOT_FOUND.into_response()
            });
            axum::serve(listener, app).await.unwrap();
        });
        let checker = Box::leak(Box::new(PanChecker::with_endpoints(
            crate::pan_check::PanEndpoints {
                quark_page: format!("{base}/page"),
                quark_token: format!("{base}/token"),
                quark_detail: format!("{base}/detail"),
                ..Default::default()
            },
        )));
        let _guard = crate::pan_check::override_global_checker_for_tests(checker);

        // 1. 多条链接中含明确死链 + 需提取码 + 瞬态失败 + 直链 ⇒ 仅剔除死链
        let mixed = CspDetail {
            id: "m1".into(),
            title: "混合详情".into(),
            episodes: vec![
                CspEpisode {
                    id: "https://pan.quark.cn/s/deadShare".into(),
                    title: "死链".into(),
                    flag: "夸克1".into(),
                },
                CspEpisode {
                    id: "https://pan.quark.cn/s/lockedShare".into(),
                    title: "加密".into(),
                    flag: "夸克2".into(),
                },
                CspEpisode {
                    id: "https://pan.quark.cn/s/transientShare".into(),
                    title: "瞬态".into(),
                    flag: "夸克3".into(),
                },
                CspEpisode {
                    id: "https://cdn.example/video.mp4".into(),
                    title: "直链".into(),
                    flag: "直链".into(),
                },
            ],
            ..Default::default()
        };
        let out = expand_detail_with_options(mixed, None, std::time::Duration::from_secs(5), true).await;
        assert_eq!(out.dropped_dead_count, 1);
        assert!(out.all_dead_reason.is_none());
        let ids: Vec<&str> = out.detail.episodes.iter().map(|e| e.id.as_str()).collect();
        assert_eq!(
            ids,
            vec![
                "https://pan.quark.cn/s/lockedShare",
                "https://pan.quark.cn/s/transientShare",
                "https://cdn.example/video.mp4",
            ]
        );

        // 2. 全部失效：drop_all_bad=false（默认/resolve 二跳兼容）保留原条目；drop_all_bad=true 剔除并返回明确原因
        let single_dead = CspDetail {
            id: "m2".into(),
            title: "单失效详情".into(),
            episodes: vec![CspEpisode {
                id: "https://pan.quark.cn/s/deadShare".into(),
                title: "死链".into(),
                flag: "夸克".into(),
            }],
            ..Default::default()
        };
        let kept = expand_detail_with_budget(single_dead.clone(), None, std::time::Duration::from_secs(5)).await;
        assert_eq!(kept.episodes.len(), 1);
        assert_eq!(kept.episodes[0].id, "https://pan.quark.cn/s/deadShare");

        let dropped = expand_detail_with_options(single_dead, None, std::time::Duration::from_secs(5), true).await;
        assert!(dropped.detail.episodes.is_empty());
        assert_eq!(dropped.dropped_dead_count, 1);
        assert!(dropped.all_dead_reason.as_deref().is_some_and(|r| r.contains("无效")));

        server.abort();
        let _ = server.await;
    }

    #[test]
    fn strip_common_dir_prefix_removes_shared_folders_only() {
        let mut single_level = vec![
            CspEpisode { id: "1".into(), title: "少年歌行/第01集.mp4".into(), flag: "夸克".into() },
            CspEpisode { id: "2".into(), title: "少年歌行/第02集.mp4".into(), flag: "夸克".into() },
        ];
        strip_common_dir_prefix(&mut single_level);
        assert_eq!(
            single_level.iter().map(|e| e.title.as_str()).collect::<Vec<_>>(),
            vec!["第01集.mp4", "第02集.mp4"]
        );

        let mut nested = vec![
            CspEpisode { id: "1".into(), title: "剧集/第一季/E01.mkv".into(), flag: "夸克".into() },
            CspEpisode { id: "2".into(), title: "剧集/第一季/E02.mkv".into(), flag: "夸克".into() },
        ];
        strip_common_dir_prefix(&mut nested);
        assert_eq!(
            nested.iter().map(|e| e.title.as_str()).collect::<Vec<_>>(),
            vec!["E01.mkv", "E02.mkv"]
        );

        let mut mixed_dirs = vec![
            CspEpisode { id: "1".into(), title: "第一季/E01.mkv".into(), flag: "夸克".into() },
            CspEpisode { id: "2".into(), title: "第二季/E02.mkv".into(), flag: "夸克".into() },
        ];
        strip_common_dir_prefix(&mut mixed_dirs);
        assert_eq!(
            mixed_dirs.iter().map(|e| e.title.as_str()).collect::<Vec<_>>(),
            vec!["第一季/E01.mkv", "第二季/E02.mkv"]
        );

        let mut single_ep = vec![
            CspEpisode { id: "1".into(), title: "电影/正片.mp4".into(), flag: "夸克".into() },
        ];
        strip_common_dir_prefix(&mut single_ep);
        assert_eq!(single_ep[0].title, "电影/正片.mp4");
    }

    #[test]
    fn resolve_share_flags_splits_conflicting_shares_and_numbers_same_kind() {
        // 1 夸克 + 1 UC 共用 "默认" -> "夸克" / "UC"
        let eps_pair = vec![
            CspEpisode { id: "https://pan.quark.cn/s/q1".into(), title: "q1".into(), flag: "默认".into() },
            CspEpisode { id: "https://drive.uc.cn/s/u1".into(), title: "u1".into(), flag: "默认".into() },
        ];
        let kinds_pair = std::collections::HashMap::from([(0, PanKind::Quark), (1, PanKind::Uc)]);
        let flags_pair = resolve_share_flags(&eps_pair, &kinds_pair, &std::collections::HashSet::new());
        assert_eq!(flags_pair.get(&0).map(String::as_str), Some("夸克"));
        assert_eq!(flags_pair.get(&1).map(String::as_str), Some("UC"));

        // 2 夸克 + 1 UC 共用 "默认" -> "夸克 1" / "夸克 2" / "UC"
        let eps_multi = vec![
            CspEpisode { id: "https://pan.quark.cn/s/q1".into(), title: "q1".into(), flag: "默认".into() },
            CspEpisode { id: "https://pan.quark.cn/s/q2".into(), title: "q2".into(), flag: "默认".into() },
            CspEpisode { id: "https://drive.uc.cn/s/u1".into(), title: "u1".into(), flag: "默认".into() },
        ];
        let kinds_multi = std::collections::HashMap::from([
            (0, PanKind::Quark),
            (1, PanKind::Quark),
            (2, PanKind::Uc),
        ]);
        let flags_multi = resolve_share_flags(&eps_multi, &kinds_multi, &std::collections::HashSet::new());
        assert_eq!(flags_multi.get(&0).map(String::as_str), Some("夸克 1"));
        assert_eq!(flags_multi.get(&1).map(String::as_str), Some("夸克 2"));
        assert_eq!(flags_multi.get(&2).map(String::as_str), Some("UC"));

        // 原 flag 均唯一且非空 -> 保持原样
        let eps_distinct = vec![
            CspEpisode { id: "https://pan.quark.cn/s/q1".into(), title: "q1".into(), flag: "线路A".into() },
            CspEpisode { id: "https://drive.uc.cn/s/u1".into(), title: "u1".into(), flag: "线路B".into() },
        ];
        let flags_distinct = resolve_share_flags(&eps_distinct, &kinds_pair, &std::collections::HashSet::new());
        assert!(flags_distinct.is_empty());
    }

    #[tokio::test(flavor = "current_thread")]
    async fn expand_detail_splits_conflicting_quark_and_uc_flags_and_strips_common_dir() {
        use axum::response::IntoResponse;
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let server = tokio::spawn(async move {
            let app = axum::Router::new().fallback(|req: axum::extract::Request| async move {
                let path = req.uri().path().to_string();
                let query = req.uri().query().unwrap_or("").to_string();
                if path.contains("/page/") {
                    return "share page".into_response();
                }
                if path.contains("/token") {
                    let body = axum::body::to_bytes(req.into_body(), 4096).await.unwrap();
                    let v: serde_json::Value = serde_json::from_slice(&body).unwrap_or_default();
                    let id = v["pwd_id"].as_str().unwrap_or("");
                    return format!(r#"{{"status":200,"code":0,"data":{{"stoken":"st-{id}"}}}}"#).into_response();
                }
                if path.contains("/detail") {
                    if query.contains("pwd_id=q1") || query.contains("pwd_id=q2") {
                        let prefix = if query.contains("pwd_id=q1") { "q1" } else { "q2" };
                        if query.contains("pdir_fid=0") {
                            return format!(
                                r#"{{"status":200,"code":0,"data":{{"list":[{{"fid":"dir-{prefix}","file_name":"少年歌行","dir":true,"file_type":0,"size":0}}]}}}}"#
                            ).into_response();
                        }
                        return format!(
                            r#"{{"status":200,"code":0,"data":{{"list":[
                                {{"fid":"{prefix}-f1","file_name":"第01集.mp4","dir":false,"file_type":1,"size":1024}},
                                {{"fid":"{prefix}-f2","file_name":"第02集.mp4","dir":false,"file_type":1,"size":2048}}
                            ]}}}}"#
                        ).into_response();
                    }
                    if query.contains("pwd_id=u1") {
                        return r#"{"status":200,"code":0,"data":{"list":[
                            {"fid":"u1-f1","file_name":"第01集.mp4","dir":false,"file_type":1,"size":1024},
                            {"fid":"u1-f2","file_name":"第02集.mp4","dir":false,"file_type":1,"size":2048}
                        ]}}"#.into_response();
                    }
                }
                axum::http::StatusCode::NOT_FOUND.into_response()
            });
            axum::serve(listener, app).await.unwrap();
        });

        let checker = Box::leak(Box::new(PanChecker::with_endpoints(
            crate::pan_check::PanEndpoints {
                quark_page: format!("{base}/q/page"),
                quark_token: format!("{base}/q/token"),
                quark_detail: format!("{base}/q/detail"),
                uc_page: format!("{base}/u/page"),
                uc_token: format!("{base}/u/token"),
                uc_detail: format!("{base}/u/detail"),
                ..Default::default()
            },
        )));
        let _guard = crate::pan_check::override_global_checker_for_tests(checker);
        let _bases = crate::csp::pan_drive::debug_override_api_bases(vec![
            ("drive-pc.quark.cn".into(), base.clone()),
            ("pc-api.uc.cn".into(), base.clone()),
        ]);

        // 验证同分享 1 夸克 + 1 UC 拆成 "夸克" / "UC"，且夸克子目录前缀 "少年歌行/" 被剥离
        let detail_pair = CspDetail {
            id: "s1".into(),
            title: "少年歌行".into(),
            episodes: vec![
                CspEpisode { id: "https://pan.quark.cn/s/q1".into(), title: "分享1".into(), flag: "默认".into() },
                CspEpisode { id: "https://drive.uc.cn/s/u1".into(), title: "分享2".into(), flag: "默认".into() },
            ],
            ..Default::default()
        };
        let out_pair = expand_detail_with_budget(detail_pair, None, std::time::Duration::from_secs(5)).await;
        let got_pair: Vec<(&str, &str)> = out_pair
            .episodes
            .iter()
            .map(|e| (e.flag.as_str(), e.title.as_str()))
            .collect();
        assert_eq!(
            got_pair,
            vec![
                ("夸克", "第01集.mp4"),
                ("夸克", "第02集.mp4"),
                ("UC", "第01集.mp4"),
                ("UC", "第02集.mp4"),
            ]
        );

        // 验证 2 夸克 + 1 UC 拆成 "夸克 1" / "夸克 2" / "UC"
        let detail_multi = CspDetail {
            id: "s2".into(),
            title: "少年歌行".into(),
            episodes: vec![
                CspEpisode { id: "https://pan.quark.cn/s/q1".into(), title: "分享1".into(), flag: "默认".into() },
                CspEpisode { id: "https://pan.quark.cn/s/q2".into(), title: "分享2".into(), flag: "默认".into() },
                CspEpisode { id: "https://drive.uc.cn/s/u1".into(), title: "分享3".into(), flag: "默认".into() },
            ],
            ..Default::default()
        };
        let out_multi = expand_detail_with_budget(detail_multi, None, std::time::Duration::from_secs(5)).await;
        let flags_multi: Vec<&str> = out_multi.episodes.iter().map(|e| e.flag.as_str()).collect();
        assert_eq!(flags_multi, vec!["夸克 1", "夸克 1", "夸克 2", "夸克 2", "UC", "UC"]);

        server.abort();
        let _ = server.await;
    }
}

#[cfg(test)]
#[path = "pan_episode_proxy_tests.rs"]
mod proxy_tests;
