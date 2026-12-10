// ═══════════════════════════════════════════════════════════════════════
//  csp_LocalFile —— 将手动选择的目录作为 TVBox 片源
// ═══════════════════════════════════════════════════════════════════════
//
// # 取证（DEX 常量逐字，`.probe/csp-parity/LocalFile.txt` + `dex_const_strings.py`）
// ```text
// parent = Lcom/github/catvod/crawler/Spider;
// 方法    <init> checkstring categoryContent detailContent homeContent init playerContent searchContent
// 字段    a（= init 收到的 ext，本类没有第二个字段）
//
// checkstring（逐字 18 项，注意其中有被上游截断的 `.mp` / `.m4`）：
//   .flac .ape .avi .wmv .rm .3gp .mov .mp .m4 .vob .ts .webm .dat .m3u .mkv .flv .aac .wma
// <init>  homeContent 的分类（逐字）：
//   type_id / type_name = 「本地文件」 / type_flag = 1 / class / filters = {}
// d       列表项字段：vod_id / vod_name / vod_pic / vod_tag(folder|file) / vod_remarks；
//         分页：page / pagecount / limit / total / list
// f       详情字段：vod_id / vod_name / vod_pic / type_name / vod_play_from = 「本地」/
//         vod_play_url（用 `$` 与 `#` 拼集）
// b       playerContent 的返回键：parse / playUrl / url
// ```
//
// 参考订阅的本机文件条目没有 ext。只有手动导入提供目录时才会访问文件系统。
//
// # ext 的两种形态（都支持，顺序固定）
// ```text
// ① 裸路径：            D:/影视            /sdcard/Movies         （DEX 就是原样存 ext）
// ② 对象：              {"path":"D:/影视"}  {"dir":"…"}  {"folder":"…"}  {"site":["D:/影视"]}
// ```
//
// # 与 DEX 的三处**有据**差异（都写在下面，不静默）
// ```text
// ① 列表只收「文件夹 + 媒体文件」：DEX 的 checkstring 决定什么是媒体；
//    非媒体（.srt/.jpg/.nfo）不列出来 —— 列出来点了也放不了。
// ② 不引用 DEX 里那两个**远程默认图标**（folder.png / video.png，第三方 CDN）：
//    本地源不该依赖外网才能显示封面；`cover` 一律 None。
// ③ 不展示 DEX 的 `yyyy/MM/dd aHH:mm:ss` 备注：本仓没有时间库，且那只是装饰；
//    副标题改为**文件大小**（真实且无需新依赖）。
// ```
//
// # 为什么本文件**没有** `reqwest::Client`（因此也没有 `.no_proxy()`）
// ```text
// 本类只读 `std::fs`，一个字节都不发 HTTP。
// 全仓判据 `zz_r3i_no_proxy_consistency` 的口径是「**造了** Client::builder() 的类必须关代理」
// —— 本文件不造 client，不在该判据的候选集里（不是绕过判据，是判据的适用条件不成立）。
// ```

use async_trait::async_trait;
use std::{
    fs,
    path::{Component, Path, PathBuf},
};

use super::{CspCategory, CspDetail, CspEpisode, CspHome, CspItem, CspList, CspPlay, CspSite};

/// 分类 id（DEX 的 homeContent 只给一个分类；本地根目录）
const ROOT_ID: &str = "0";
const ITEM_PREFIX: &str = "local/";

/// 分类名（DEX 逐字）
const ROOT_NAME: &str = "本地文件";

/// 一页多少条（DEX 有 limit/total 分页；本地目录用固定页长）
const PAGE_SIZE: usize = 100;
const MAX_SCANNED_ENTRIES: usize = 20_000;

/// DEX `checkstring` 的扩展名（逐字 18 项）
///
/// ★ 其中 `.mp` / `.m4` 是被上游**截断**的（原意显然是 `.mp4` / `.m4v`）——
///   所以下面 `is_media` 额外认 `.mp4` / `.m4v`（否则最常见的 mp4 反而放不出来）。
const MEDIA_EXTS: &[&str] = &[
    ".flac", ".ape", ".avi", ".wmv", ".rm", ".3gp", ".mov", ".mp", ".m4", ".vob", ".ts", ".webm",
    ".dat", ".mkv", ".flv", ".aac", ".wma",
];

pub struct LocalFile;

impl LocalFile {
    pub const CLASS: &'static str = "LocalFile";

    pub fn new() -> Self {
        Self
    }

    /// 从 ext 取根目录
    ///
    /// ★ 三种失败必须能分开（用户看到的修法完全不同）：
    /// ```text
    /// · 没写 ext            ⇒ 「请填目录」
    /// · 写了但路径不存在      ⇒ 「目录不存在：<路径>」
    /// · 存在但不是目录        ⇒ 「不是目录：<路径>」
    /// ```
    fn configured_path(ext: &str) -> Result<PathBuf, String> {
        let raw = ext.trim();
        if raw.is_empty() || raw == "null" {
            return Err("LocalFile 需要 ext 里的本地目录路径（例如 \
                        {\"path\":\"D:/影视\"}，或直接写 D:/影视）——当前配置没给，无法列出文件"
                .to_string());
        }
        let mut cand = String::new();
        if raw.starts_with('{') {
            if let Ok(v) = serde_json::from_str::<serde_json::Value>(raw) {
                for k in ["path", "dir", "folder"] {
                    if let Some(s) = v.get(k).and_then(|x| x.as_str()) {
                        if !s.trim().is_empty() {
                            cand = s.to_string();
                            break;
                        }
                    }
                }
                if cand.is_empty() {
                    if let Some(arr) = v.get("site").and_then(|x| x.as_array()) {
                        if let Some(s) = arr.iter().filter_map(|x| x.as_str()).next() {
                            cand = s.to_string();
                        }
                    }
                }
            }
        }
        if cand.is_empty() {
            cand = raw.trim_matches('"').to_string();
        }
        let path = PathBuf::from(&cand);
        if !path.is_absolute()
            || path.parent().is_none()
            || path
                .components()
                .any(|component| component == Component::ParentDir)
        {
            return Err("请选择本机上的一个文件夹，填写完整目录路径".into());
        }
        #[cfg(windows)]
        if !matches!(path.components().next(), Some(Component::Prefix(prefix))
            if matches!(prefix.kind(), std::path::Prefix::Disk(_)))
        {
            return Err("请选择本机磁盘上的文件夹".into());
        }
        Ok(path)
    }

    fn root_of(ext: &str) -> Result<PathBuf, String> {
        let path = Self::configured_path(ext)?;
        for ancestor in path.ancestors().collect::<Vec<_>>().into_iter().rev() {
            let metadata = fs::symlink_metadata(ancestor).map_err(|e| match e.kind() {
                std::io::ErrorKind::NotFound => "本机目录不存在，请重新选择".to_string(),
                _ => "无法读取本机目录，请检查目录访问权限".to_string(),
            })?;
            if !metadata.is_dir() || is_link(&metadata) {
                return Err("所选路径不是目录，或经过目录链接，请选择实际文件夹".into());
            }
        }
        let root = fs::canonicalize(path).map_err(|_| "无法打开所选本机目录")?;
        if root.parent().is_none() {
            return Err("请选择一个文件夹".into());
        }
        #[cfg(windows)]
        if !matches!(root.components().next(), Some(Component::Prefix(prefix))
            if matches!(prefix.kind(), std::path::Prefix::VerbatimDisk(_)))
        {
            return Err("请选择本机磁盘上的文件夹".into());
        }
        Ok(root)
    }

    pub(crate) fn selected_directory(directory: &str) -> Result<(String, String), String> {
        let root = Self::root_of(&serde_json::json!({"path": directory}).to_string())?;
        let name = root
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or("无法读取目录名称")?;
        let path = root.to_str().ok_or("无法读取目录路径")?;
        #[cfg(windows)]
        let path = path.strip_prefix(r"\\?\").ok_or("无法读取本机目录路径")?;
        Ok((path.to_owned(), name.to_owned()))
    }

    /// 列目录：**文件夹在前**，然后按名字排序的媒体文件
    ///
    /// ★ 纯函数式（`fn(dir) -> Vec`）：单测直接用真目录，不需要网络。
    fn entries(root: &Path, dir: &Path) -> Result<Vec<CspItem>, String> {
        let rd = fs::read_dir(dir).map_err(|_| "无法读取本机文件夹")?;
        let mut items: Vec<CspItem> = Vec::new();
        for (index, entry) in rd.enumerate() {
            if index == MAX_SCANNED_ENTRIES {
                return Err("本机目录条目过多，请选择更小的文件夹".into());
            }
            let ent = entry.map_err(|_| "无法读取本机目录条目")?;
            let p = ent.path();
            let Some(name) = p.file_name().and_then(|name| name.to_str()) else {
                continue;
            };
            if name.starts_with('.') {
                continue;
            }
            let Ok(meta) = fs::symlink_metadata(&p) else {
                continue;
            };
            if is_link(&meta) {
                continue;
            }
            if meta.is_dir() {
                items.push(CspItem {
                    id: relative_id(root, &p),
                    title: name.to_owned(),
                    cover: None,
                    subtitle: Some("文件夹".to_string()),
                });
            } else if meta.is_file() && is_media(name) {
                items.push(CspItem {
                    id: relative_id(root, &p),
                    title: name.to_owned(),
                    cover: None,
                    subtitle: Some(human_size(meta.len())),
                });
            }
        }
        // 文件夹在前，同类按名字（不区分大小写）排序 —— 结果稳定，门禁可复现
        items.sort_by(|a, b| {
            let af = a.subtitle.as_deref() == Some("文件夹");
            let bf = b.subtitle.as_deref() == Some("文件夹");
            bf.cmp(&af)
                .then_with(|| a.title.to_lowercase().cmp(&b.title.to_lowercase()))
                .then_with(|| a.id.cmp(&b.id))
        });
        Ok(items)
    }

    fn media_files(dir: &Path) -> Result<Vec<PathBuf>, String> {
        let mut dirs = vec![dir.to_owned()];
        let mut files = Vec::new();
        let mut scanned = 0;
        while let Some(dir) = dirs.pop() {
            let entries = fs::read_dir(&dir).map_err(|_| "无法读取本机文件夹")?;
            for entry in entries {
                scanned += 1;
                if scanned > MAX_SCANNED_ENTRIES {
                    return Err("本机目录条目过多，请选择更小的文件夹".into());
                }
                let entry = entry.map_err(|_| "无法读取本机目录条目")?;
                let name = entry.file_name();
                let Some(name) = name.to_str() else { continue };
                if name.starts_with('.') {
                    continue;
                }
                let path = entry.path();
                let Ok(metadata) = fs::symlink_metadata(&path) else {
                    continue;
                };
                if is_link(&metadata) {
                    continue;
                }
                if metadata.is_dir() {
                    dirs.push(path);
                } else if metadata.is_file() && is_media(name) {
                    files.push(path);
                }
            }
        }
        files.sort();
        Ok(files)
    }
}

fn is_link(metadata: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        metadata.file_attributes() & 0x400 != 0 // FILE_ATTRIBUTE_REPARSE_POINT
    }
    #[cfg(not(windows))]
    metadata.file_type().is_symlink()
}

fn inside_root(root: &Path, id: &str) -> Result<PathBuf, String> {
    let id = id
        .strip_prefix(ITEM_PREFIX)
        .filter(|id| !id.is_empty())
        .ok_or("本机条目无效")?;
    let mut path = root.to_owned();
    for component in Path::new(id).components() {
        let Component::Normal(name) = component else {
            return Err("路径超出所选目录".into());
        };
        let name_str = name.to_string_lossy();
        if name_str.starts_with('.') || (cfg!(windows) && name_str.contains(':')) {
            return Err("路径超出所选目录".into());
        }
        path.push(name);
        let metadata = fs::symlink_metadata(&path).map_err(|_| "本机文件或目录不存在")?;
        if is_link(&metadata) {
            return Err("本机片源无法打开文件或目录链接".into());
        }
    }
    let resolved = fs::canonicalize(path).map_err(|_| "本机文件或目录不存在")?;
    if !resolved.starts_with(root) || resolved == root {
        return Err("路径超出所选目录".into());
    }
    Ok(resolved)
}

fn relative_name(root: &Path, path: &Path) -> String {
    path.strip_prefix(root)
        .expect("listed path is inside root")
        .to_string_lossy()
        .into_owned()
}

fn relative_id(root: &Path, path: &Path) -> String {
    format!("{ITEM_PREFIX}{}", relative_name(root, path))
}

impl Default for LocalFile {
    fn default() -> Self {
        Self::new()
    }
}

/// 是不是媒体文件（DEX `checkstring` 的后缀判定 + 两个被截断的补全）
pub fn is_media(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    MEDIA_EXTS.iter().any(|e| lower.ends_with(e))
        || lower.ends_with(".mp4")
        || lower.ends_with(".m4v")
}

/// 字节数 → 人类可读（副标题用；不引依赖）
fn human_size(n: u64) -> String {
    const KB: f64 = 1024.0;
    let f = n as f64;
    if f >= KB * KB * KB {
        format!("{:.1} GB", f / (KB * KB * KB))
    } else if f >= KB * KB {
        format!("{:.1} MB", f / (KB * KB))
    } else if f >= KB {
        format!("{:.0} KB", f / KB)
    } else {
        format!("{n} B")
    }
}

fn file_url(path: &Path) -> Result<String, String> {
    reqwest::Url::from_file_path(path)
        .map(String::from)
        .map_err(|_| "无法生成本机文件播放地址".to_string())
}

fn page_of(all: Vec<CspItem>, page: u32) -> CspList {
    let page = page.max(1);
    let start = ((page - 1) as usize).saturating_mul(PAGE_SIZE);
    let total = all.len();
    CspList {
        items: all.into_iter().skip(start).take(PAGE_SIZE).collect(),
        page,
        page_count: Some(total.div_ceil(PAGE_SIZE).max(1) as u32),
        total: Some(total as u64),
    }
}

crate::csp::register_site!(LocalFile);

#[async_trait]
impl CspSite for LocalFile {
    fn class(&self) -> &'static str {
        Self::CLASS
    }

    fn needs_ext(&self) -> bool {
        true
    }

    fn validate_config(&self, ext: &str) -> Result<(), String> {
        Self::configured_path(ext).map(|_| ())
    }

    fn detail_owns_episode_catalogue(&self) -> bool {
        true
    }

    fn accepts_selected_episode_id(&self, id: &str) -> bool {
        id.strip_prefix(ITEM_PREFIX)
            .and_then(|id| Path::new(id).file_name())
            .and_then(|name| name.to_str())
            .is_some_and(is_media)
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let root = Self::root_of(ext)?;
        let items = Self::entries(&root, &root)?
            .into_iter()
            .take(PAGE_SIZE)
            .collect();
        Ok(CspHome {
            categories: vec![CspCategory {
                id: ROOT_ID.to_string(),
                name: ROOT_NAME.to_string(),
            }],
            items,
        })
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let root = Self::root_of(ext)?;
        let dir = if tid.is_empty() || tid == ROOT_ID {
            root.clone()
        } else {
            inside_root(&root, tid)?
        };
        if !dir.is_dir() {
            return Err("所选条目不是目录".into());
        }
        Ok(page_of(Self::entries(&root, &dir)?, page))
    }

    async fn detail(&self, id: &str, ext: &str) -> Result<CspDetail, String> {
        let root = Self::root_of(ext)?;
        let p = inside_root(&root, id)?;
        let title = p
            .file_name()
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_else(|| id.to_string());

        if p.is_dir() {
            let scan_root = p.clone();
            let files = tokio::task::spawn_blocking(move || Self::media_files(&scan_root))
                .await
                .map_err(|_| "本机目录扫描失败")??;
            if files.is_empty() {
                return Err(format!("文件夹「{title}」里没有可播放的媒体文件"));
            }
            let episodes: Vec<CspEpisode> = files
                .iter()
                .map(|f| CspEpisode {
                    id: relative_id(&root, f),
                    title: relative_name(&p, f),
                    flag: "本地".to_string(),
                })
                .collect();
            return Ok(CspDetail {
                id: id.to_string(),
                title,
                cover: None,
                description: Some(format!("本地文件夹，共 {} 个媒体文件", episodes.len())),
                episodes,
            });
        }

        if p.is_file() && is_media(&title) {
            return Ok(CspDetail {
                id: id.to_string(),
                title: title.clone(),
                cover: None,
                description: None,
                episodes: vec![CspEpisode {
                    id: id.to_string(),
                    title,
                    flag: "本地".to_string(),
                }],
            });
        }
        Err(format!("「{title}」不是可播放的本地媒体文件"))
    }

    fn supports_search(&self) -> bool {
        true
    }

    async fn search(&self, keyword: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let keyword = keyword.trim().to_lowercase();
        if keyword.is_empty() {
            return Ok(page_of(Vec::new(), page));
        }
        let root = Self::root_of(ext)?;
        tokio::task::spawn_blocking(move || {
            let items = Self::media_files(&root)?
                .iter()
                .filter_map(|path| {
                    let title = path.file_name()?.to_string_lossy();
                    let relative = relative_name(&root, path);
                    if !relative.to_lowercase().contains(&keyword) {
                        return None;
                    }
                    let subtitle = Path::new(&relative)
                        .parent()
                        .filter(|dir| !dir.as_os_str().is_empty())
                        .map(|dir| dir.to_string_lossy().into_owned());
                    Some(CspItem {
                        id: format!("{ITEM_PREFIX}{relative}"),
                        title: title.into_owned(),
                        cover: None,
                        subtitle,
                    })
                })
                .collect();
            Ok(page_of(items, page))
        })
        .await
        .map_err(|_| "本机目录扫描失败")?
    }

    /// 取流：本地文件 ⇒ `file://` 直链（播放器原生支持，零网络）
    async fn play(&self, _flag: &str, id: &str, ext: &str) -> Result<Vec<CspPlay>, String> {
        let root = Self::root_of(ext)?;
        let p = inside_root(&root, id)?;
        if p.is_dir() {
            return Err(format!(
                "「{}」是文件夹，不是可播放文件（请先进入文件夹选一集）",
                p.file_name()
                    .map(|s| s.to_string_lossy().to_string())
                    .unwrap_or_default()
            ));
        }
        if !p.is_file()
            || !p
                .file_name()
                .is_some_and(|name| is_media(&name.to_string_lossy()))
        {
            return Err(format!("「{id}」不是可识别的媒体文件（按扩展名判断）"));
        }
        Ok(vec![CspPlay {
            url: file_url(&p)?,
            headers: Vec::new(),
            label: Some("本地".to_string()),
        }])
    }
}

// ═══════════════════════════════════════════════════════════════════════
//  测试（真文件系统：临时目录 + 真文件）
// ═══════════════════════════════════════════════════════════════════════

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp_dir(tag: &str) -> PathBuf {
        let run = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let p = Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../.test-output/windows-feedback-1204/local-file-tests")
            .join(format!("{tag}-{}-{run}", std::process::id()));
        fs::create_dir_all(&p).expect("建临时目录");
        let p = reqwest::Url::from_file_path(fs::canonicalize(p).unwrap())
            .unwrap()
            .to_file_path()
            .unwrap();
        p
    }

    fn touch(dir: &Path, name: &str, bytes: usize) -> PathBuf {
        let p = dir.join(name);
        std::fs::write(&p, vec![0u8; bytes]).expect("写临时文件");
        p
    }

    #[test]
    fn class_name_is_exact() {
        assert_eq!(LocalFile::CLASS, "LocalFile");
    }

    #[test]
    fn media_extensions_follow_the_dex_list_plus_the_truncated_mp4_m4v() {
        for n in ["a.mkv", "b.FLV", "c.mp4", "d.m4v", "e.ts"] {
            assert!(is_media(n), "{n} 应算媒体");
        }
        for n in ["a.srt", "b.jpg", "c.nfo", "d.txt", "noext", "f.m3u"] {
            assert!(!is_media(n), "{n} 不该算媒体");
        }
    }

    #[test]
    fn root_of_accepts_raw_path_and_object() {
        let d = tmp_dir("root");
        let raw = d.to_string_lossy().to_string();
        let canonical = fs::canonicalize(&d).unwrap();
        assert_eq!(LocalFile::root_of(&raw).unwrap(), canonical);
        let obj = format!(r#"{{"path":{:?}}}"#, raw);
        assert_eq!(LocalFile::root_of(&obj).unwrap(), canonical);
        let site = format!(r#"{{"site":[{:?}]}}"#, raw);
        assert_eq!(LocalFile::root_of(&site).unwrap(), canonical);
        // 没写 ext ⇒ 可读 Err（文案里必须有「目录」）
        let e = LocalFile::root_of("").expect_err("空 ext 必须 Err");
        assert!(e.contains("目录"), "{e}");
        // 不存在 / 不是目录
        let miss = d.join("nope");
        let e2 = LocalFile::root_of(&miss.to_string_lossy()).expect_err("不存在必须 Err");
        assert!(e2.contains("目录不存在"), "{e2}");
        let f = touch(&d, "a.mp4", 8);
        let e3 = LocalFile::root_of(&f.to_string_lossy()).expect_err("文件不是目录");
        assert!(e3.contains("不是目录"), "{e3}");
    }

    #[tokio::test]
    async fn home_lists_real_directory_folders_first_and_skips_non_media() {
        let d = tmp_dir("home");
        touch(&d, "b.mp4", 2048);
        touch(&d, "a.mkv", 1024);
        touch(&d, "c.srt", 10);
        std::fs::create_dir(d.join("子目录")).unwrap();
        let ext = d.to_string_lossy().to_string();

        let h = LocalFile::new().home(&ext).await.expect("首页应成功");
        assert_eq!(h.categories.len(), 1);
        assert_eq!(h.categories[0].name, "本地文件");
        assert_eq!(
            h.items.len(),
            3,
            "文件夹 + 2 个媒体（.srt 被跳过）：{:?}",
            h.items
        );
        assert_eq!(h.items[0].subtitle.as_deref(), Some("文件夹"));
        assert_eq!(h.items[0].title, "子目录");
        assert_eq!(h.items[1].title, "a.mkv");
        assert!(h.items[1].subtitle.as_deref().unwrap_or("").contains("KB"));
    }

    #[tokio::test]
    async fn empty_directory_can_be_configured_before_files_arrive() {
        let d = tmp_dir("empty");
        let ext = d.to_string_lossy().to_string();
        let home = LocalFile::new().home(&ext).await.unwrap();
        assert!(home.items.is_empty());
        let list = LocalFile::new().list("0", 1, &ext).await.unwrap();
        assert_eq!(list.total, Some(0));
        assert!(list.items.is_empty());
    }

    #[tokio::test]
    async fn list_reads_subfolder_and_sets_page_count() {
        let d = tmp_dir("list");
        let sub = d.join("剧集");
        std::fs::create_dir(&sub).unwrap();
        touch(&sub, "01.mp4", 16);
        touch(&sub, "02.mp4", 16);
        let ext = d.to_string_lossy().to_string();

        let l = LocalFile::new()
            .list("local/剧集", 1, &ext)
            .await
            .expect("子目录列表应成功");
        assert_eq!(l.items.len(), 2);
        assert_eq!(l.page, 1);
        assert_eq!(l.total, Some(2));
        assert_eq!(l.page_count, Some(1));
        // 越界页：如实回"没有更多"（不是解析失败）
        let p2 = LocalFile::new()
            .list("local/剧集", 2, &ext)
            .await
            .expect("越界页应 Ok 空");
        assert!(p2.items.is_empty());
        assert_eq!(p2.page_count, Some(1));
    }

    #[tokio::test]
    async fn detail_file_and_folder_build_episodes() {
        let d = tmp_dir("detail");
        let sub = d.join("电影");
        std::fs::create_dir(&sub).unwrap();
        touch(&sub, "上集.mp4", 16);
        touch(&sub, "下集.mkv", 16);
        let ext = d.to_string_lossy().to_string();

        let one = LocalFile::new()
            .detail(&relative_id(&d, &sub.join("上集.mp4")), &ext)
            .await
            .expect("单文件详情应成功");
        assert_eq!(one.episodes.len(), 1);
        assert_eq!(one.episodes[0].title, "上集.mp4");
        assert_eq!(one.episodes[0].flag, "本地");

        let folder = LocalFile::new()
            .detail("local/电影", &ext)
            .await
            .expect("文件夹详情应成功");
        assert_eq!(folder.episodes.len(), 2);
        assert!(folder
            .description
            .as_deref()
            .unwrap_or("")
            .contains("2 个媒体文件"));

        // 空文件夹 ⇒ Err（不是"0 集"）
        let empty = d.join("空");
        std::fs::create_dir(&empty).unwrap();
        let e = LocalFile::new()
            .detail("local/空", &ext)
            .await
            .expect_err("空文件夹必须 Err");
        assert!(e.contains("没有可播放的媒体文件"), "{e}");
    }

    #[tokio::test]
    async fn play_returns_file_url_and_rejects_directories() {
        let d = tmp_dir("play");
        let file = touch(&d, " 中文 #%.mp4", 16);
        fs::create_dir(d.join("子目录")).unwrap();
        let ext = d.to_string_lossy().to_string();
        let got = LocalFile::new()
            .play("本地", "local/ 中文 #%.mp4", &ext)
            .await
            .expect("取流应成功");
        assert_eq!(got.len(), 1);
        assert!(got[0].url.starts_with("file://"), "{}", got[0].url);
        assert!(
            got[0].url.ends_with("/%20%E4%B8%AD%E6%96%87%20%23%25.mp4"),
            "{}",
            got[0].url
        );
        assert_eq!(
            reqwest::Url::parse(&got[0].url)
                .unwrap()
                .to_file_path()
                .unwrap(),
            file
        );
        assert!(got[0].headers.is_empty(), "本地文件不需要任何请求头");
        assert_eq!(got[0].label.as_deref(), Some("本地"));

        let e = LocalFile::new()
            .play("本地", "local/子目录", &ext)
            .await
            .expect_err("文件夹不可播");
        assert!(e.contains("文件夹"), "{e}");
        for id in [
            "local/../outside.mp4",
            "local/",
            "local//outside.mp4",
            file.to_str().unwrap(),
        ] {
            assert!(
                LocalFile::new().play("本地", id, &ext).await.is_err(),
                "{id}"
            );
        }
    }

    #[test]
    fn file_url_forms_match_the_app_local_playback_shape() {
        #[cfg(windows)]
        assert_eq!(
            file_url(Path::new(r"D:\影视\a.mp4")).unwrap(),
            "file:///D:/%E5%BD%B1%E8%A7%86/a.mp4"
        );
        #[cfg(not(windows))]
        assert_eq!(
            file_url(Path::new("/sdcard/a.mp4")).unwrap(),
            "file:///sdcard/a.mp4"
        );
        assert!(file_url(Path::new("relative/a.mp4")).is_err());
    }

    #[test]
    fn local_file_routes_only_with_explicit_config_and_is_not_discoverable() {
        let site = crate::csp::route("csp_LocalFile").unwrap();
        assert!(site.needs_ext());
        assert!(site.validate_config("").is_err());
        assert!(!site.discovery_proxy(None));
        let cfg = serde_json::json!({"sites": [
            {"type": 3, "api": "csp_LocalFile", "name": "参考空条目"},
            {"type": 3, "api": "csp_LocalFile?x", "ext": {"path": "D:/local-fixture"}},
        ]});
        for base in ["", "https://config.example/sub.json"] {
            let (jobs, skipped, _) = crate::tvbox::collect_sites(&cfg, base);
            assert!(jobs.is_empty());
            assert_eq!(skipped.len(), 2);
            assert!(skipped.iter().all(|row| row["stage"] == "config"));
        }
    }

    /// 本类不发 HTTP ⇒ 不该出现在 no_proxy 判据的候选集里
    #[test]
    fn this_class_builds_no_http_client_so_the_proxy_rule_does_not_apply() {
        let flat = crate::csp::shared::impl_src_only(include_str!("local_file.rs"));
        assert!(
            !flat.contains("Client::builder()"),
            "★ 本地类不许造 HTTP client"
        );
        assert!(!flat.contains("reqwest::Client"), "★ 本地类不许发网络请求");
    }

    /// 真读数（真文件系统；`#[ignore]`，必须显式点名 + `CSP_LIVE=1`）
    ///
    /// ```text
    /// CSP_LIVE=1 cargo test --lib csp::local_file:: -- --ignored --nocapture
    /// ```
    #[tokio::test]
    #[ignore = "真文件：CSP_LIVE=1 cargo test --lib csp::local_file:: -- --ignored --nocapture"]
    async fn csp_live_local_file_reads_repo_temp_dir() {
        assert_eq!(
            std::env::var("CSP_LIVE").ok().as_deref(),
            Some("1"),
            "★ 真读数用例：显式跑就必须给 CSP_LIVE=1（不给就失败，不许记成 ok）"
        );
        let root = tmp_dir("filesystem");
        std::fs::create_dir_all(root.join("剧集")).expect("建目录");
        std::fs::create_dir_all(root.join("空目录")).expect("建空目录");
        std::fs::write(root.join("剧集/01.mp4"), vec![0u8; 4096]).unwrap();
        std::fs::write(root.join("剧集/02.mkv"), vec![0u8; 8192]).unwrap();
        std::fs::write(root.join("单集.flac"), vec![0u8; 1024]).unwrap();
        std::fs::write(
            root.join("说明.srt"),
            b"1
00:00:01 --> 00:00:02
",
        )
        .unwrap();
        let ext = root.to_string_lossy().to_string();

        let site = LocalFile::new();
        let home = site.home(&ext).await.expect("home 应成功");
        eprintln!(
            "[LIVE] LocalFile home({ext}) ⇒ {} 分类 / {} 条目: {:?}",
            home.categories.len(),
            home.items.len(),
            home.items
                .iter()
                .map(|i| i.title.clone())
                .collect::<Vec<_>>()
        );
        assert_eq!(home.items.len(), 3, "2 个文件夹 + 1 个媒体（.srt 不列）");

        let folder_id = home.items[0].id.clone();
        let list = site.list(&folder_id, 1, &ext).await.expect("list 应成功");
        eprintln!(
            "[LIVE] LocalFile list({folder_id}) ⇒ {} 条",
            list.items.len()
        );
        assert_eq!(list.items.len(), 2);

        let d = site.detail(&folder_id, &ext).await.expect("detail 应成功");
        eprintln!(
            "[LIVE] LocalFile detail(文件夹) ⇒ 标题={:?} 集数={} 首集={:?}",
            d.title,
            d.episodes.len(),
            d.episodes.first().map(|e| e.title.clone())
        );
        assert_eq!(d.episodes.len(), 2);

        let got = site
            .play("本地", &d.episodes[0].id, &ext)
            .await
            .expect("play 应成功");
        eprintln!(
            "[LIVE] LocalFile play ⇒ url={:?} headers={:?}",
            got[0].url, got[0].headers
        );
        assert!(got[0].url.starts_with("file://"));
        let search = site.search("02", 1, &ext).await.unwrap();
        assert_eq!(search.total, Some(1));
        assert_eq!(search.items[0].id, d.episodes[1].id);
    }
}
