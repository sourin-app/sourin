// ═══════════════════════════════════════════════════════════════════════
//  csp_Douban —— TVBox `csp_Douban` 的 Rust 重写（豆瓣推荐/榜单源）
// ═══════════════════════════════════════════════════════════════════════
//
// # 这个类在配置里覆盖什么（实测取自 `.probe/ref-subscription.json`）
//
// ```json
// {"key":"豆瓣","name":"🔰豆瓣丨影视推荐","type":3,"api":"csp_Douban",
//  "indexs":1,"searchable":0}
// ```
// ⇒ **没有 ext**：站点写死 `frodo.douban.com`，`apikey` 也写死在类里
//   （`0ac44ae016490db2204ce0a042db2916`，DEX `<init>` 的常量）。
//
// # ★ 协议（反汇编复原 + 真网络实证，2026-10-27）
//
// ### ① 两个请求头集合（**不一样，不能混**）
// ```text
// A. 内容接口（home 预取的 subject_collection、list 的三类接口）
//    Host: frodo.douban.com
//    Connection: Keep-Alive
//    Referer: https://servicewechat.com/wx2f9b06c1de1ccfca/84/page-frame.html
//    User-Agent: Mozilla/5.0 (Windows NT 6.1; WOW64) … MicroMessenger/7.0.9.501
//                NetType/WIFI MiniProgramEnv/Windows WindowsWechat
//    ★ 实测：**缺 Referer/UA 就是 HTTP 400 / 154 字节**；带上 ⇒ 200 + 真数据
// B. 封面（`pic.normal`）—— DEX 在 URL 尾部拼了 `@Referer=https://api.douban.com/@User-Agent=<Chrome151>`
//    （TVBox 的"地址@头=值"约定）。本仓没有这种地址语法 ⇒ 见文件头「已知缺口 ③」。
// ```
//
// ### ② 八个分类（DEX homeContent 的两个字符串数组**按位对应**，逐字）
// ```text
// key                 name          请求形态
// hot_gaia            热门电影      /movie/hot_gaia?…&sort=&area=&start=&count=20        → items[]
// tv_hot              热播剧集      /subject_collection/tv_hot/items?…                 → subject_collection_items[]
// anime_hot           热门动漫      /tv/recommend?…&sort=&tags=动画                     → items[]
// show_hot            热播综艺      /subject_collection/show_hot/items?…               → subject_collection_items[]
// movie               电影筛选      /movie/recommend?…&sort=&tags=                         → items[]
// tv                  电视筛选      /tv/recommend?…&sort=&tags=                            → items[]
// rank_list_movie     电影榜单      /subject_collection/<榜单值>/items?…               → subject_collection_items[]
// rank_list_tv        电视剧榜单    /subject_collection/<榜单值>/items?…               → subject_collection_items[]
// ```
// ★ `homePage`（`/peizhi.json`）能裁剪分类：`homePage` 逗号分隔**只留列出的** key。
//   实测该文件**取不到**（见「上游可用性」）⇒ 按 DEX 的兜底：**全 8 个都上**
//   （DEX 里 `if (!TextUtils.isEmpty(homePage)) set.addAll(...)`，取不到就不裁剪）。
//
// ### ③ 三种条目形态（**字段名不同，必须分开认**）
// ```text
// 形态 1 `items[]`（hot_gaia / movie / tv recommend）
//     id / title / pic.normal / rating.value / card_subtitle
// 形态 2 `subject_collection_items[]`（tv_hot / show_hot / 各榜单）
//     id / title / pic.normal / rating.value / episodes_info / card_subtitle
// 形态 3 榜单里的条目可能只有 `cover_url`（无 `pic` 对象）—— DEX 里单独一条分支
// ```
//
// ★ **实证读数（2026-10-27 真打 frodo.douban.com，全部带上面 A 那组头）**
// ```text
// /movie/hot_gaia?…sort=recommend&area=全部&start=0&count=20  ⇒ 200 42266b items=**19** …
// /movie/recommend?…sort=T&tags=&start=0&count=20             ⇒ 200 20764b items=**9**   …
// /tv/recommend?…sort=T&tags=动画&start=0&count=20            ⇒ 200 57536b items=**20**  …
// /subject_collection/tv_hot/items?…&count=20                 ⇒ 200 42670b items=**20**
// /subject_collection/movie_real_time_hotest/items?…&count=10 ⇒ 200 22123b items=**10**
// ⚠️ 不带 Referer/UA ⇒ 400（实测 154 字节）
// ```
//
// # ⚠️ 已知缺口（如实登记，按契约"不许静默丢、不许自己造"）
//
// ```text
// ① ★★ `msearch:`（**宿主钩子，本仓无等价位**）
//    DEX 把每个条目的 id 拼成 **`msearch:<豆瓣id>`**，并在**每条**上都拼。
//    这是 TVBox 的约定：以 `msearch:` 开头的 id 表示"**宿主去按标题跨源搜索**"
//    （豆瓣本身不提供播放，它的详情/播放靠别的源搜同一个片名）。
//    实测本仓**没有任何地方处理 `msearch:` 前缀**（`grep -rn msearch rust/sourin_core/src/`
//    零命中）⇒ 若我们照抄前缀，`detail()` 会把 `msearch:12345` 原样发给上游 ⇒ 必错。
//    ⇒ 处置：`CspItem.id` 存**裸 id**（`detail()` 才可能用得上），
//       并在 `detail()` 里**手写 Err 说明这个缺口**（不假装能播）。
//    ⇒ **本仓无等价位，未实现**（按契约原话登记）。
//
// ② ★ `detailContent` / `playerContent` / `searchContent`：**DEX 里 Douban 就没有这三段**
//    （`.probe/decompiled/r3dex-spider.json` 的 methods 清单只有 init/homeContent/
//      categoryContent + 七个 process* + 三个私有工具 ⇒ **没有 detail/play/search**）。
//    这不是"我们没写"，而是**这个源本来就不提供**：它是推荐/榜单源，点进去要靠宿主的
//      `msearch:` 跨源找片。
//    ⇒ 三段都**手写结构化 Err**（点名"上游不提供 + 本仓无 msearch: 等价位"），
//       `supports_search() = false`。**不占位返回空**。
//
// ③ ★ 封面头（`@Referer=https://api.douban.com/@User-Agent=<Chrome151>`）
//    DEX 走的是 **TVBox 的"地址@头=值"约定**（把取图要用的头**写在 URL 尾巴上**）。
//    契约说 `loadPic` ⇒ 写进该源的 `cover_headers`（声明式）。
//    ⚠️ **但现在没有地方能写**：`CspProvider::new` 里 `cover_headers: Vec::new()` 是**写死**的
//      （`csp/provider.rs:118`），而 `CspSite` trait **没有** `cover_headers()` 这个方法
//      ⇒ 类**无法**声明自己的取图头。**这是契约缺的能力位**，已报 Lead。
//    ⇒ 本实现对 `cover` 返回**裸 URL**（不带 `@头=值` 尾巴 —— 带了本仓只会当成 URL 的一部分），
//      并在测试里钉住"不许把 `@Referer=…` 塞进 cover URL"。
//```

use async_trait::async_trait;
use serde_json::Value;
use std::collections::HashMap;
use std::future::Future;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};
use tokio::sync::watch;

use super::{CspCategory, CspDetail, CspHome, CspItem, CspList, CspPlay, CspSite};

/// 内容接口 UA（桌面 Chrome）
pub const MSG_UA: &str = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 \
(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

/// 内容接口 Referer
pub const MSG_REFERER: &str = "https://m.douban.com/";

/// 内容接口 Host
pub const MSG_HOST: &str = "m.douban.com";

/// 封面请求头常量
pub const COVER_REFERER: &str = "https://m.douban.com/";
pub const COVER_UA: &str = MSG_UA;

const API: &str = "https://m.douban.com/rexxar/api/v2";
pub const PAGE_SIZE: u32 = 50;

const LIST_CACHE_TTL: Duration = Duration::from_secs(30 * 60);
const LIST_CACHE_MAX_ENTRIES: usize = 256;
const BACKDROP_CACHE_TTL: Duration = Duration::from_secs(60 * 60);
const BACKDROP_MISS_TTL: Duration = Duration::from_secs(60);
const BACKDROP_CACHE_MAX_ENTRIES: usize = 512;
const BACKDROP_PAGE_SIZES: [usize; 3] = [15, 50, 50];

// ═══════════════════════════════════════════════════════════════════════
//  分类表与旧 ID 兼容映射
// ═══════════════════════════════════════════════════════════════════════

/// 默认分类（均为 m.douban.com 实测稳定 HTTP 200 的 subject_collection 集合）
pub const CATS: &[(&str, &str)] = &[
    ("movie_hot_gaia", "热播电影"),
    ("movie_showing", "正在热映"),
    ("movie_latest", "最新电影"),
    ("movie_top250", "豆瓣高分"),
    ("movie_weekly_best", "一周口碑电影"),
    ("movie_real_time_hotest", "实时热门电影"),
    ("movie_soon", "即将上映"),
    ("movie_scifi", "科幻电影"),
    ("movie_comedy", "喜剧电影"),
    ("movie_action", "动作电影"),
    ("movie_love", "爱情电影"),
    ("tv_hot", "热播剧集"),
    ("tv_real_time_hotest", "实时热门剧集"),
    ("tv_chinese_best_weekly", "华语口碑剧集"),
    ("tv_global_best_weekly", "全球口碑剧集"),
    ("tv_domestic", "国产剧"),
    ("tv_american", "美剧"),
    ("tv_korean", "韩剧"),
    ("tv_japanese", "日剧"),
    ("tv_animation", "热门动漫"),
    ("show_hot", "热门综艺"),
    ("show_domestic", "国内综艺"),
    ("show_foreign", "国外综艺"),
    ("tv_documentary", "纪录片"),
];

/// 旧分类 ID 到新 subject_collection ID 的兼容映射
pub fn legacy_collection_id(tid: &str) -> Option<&'static str> {
    match tid {
        "hot_gaia" => Some("movie_hot_gaia"),
        "movie_hot" => Some("movie_hot"),
        "anime_hot" => Some("tv_animation"),
        "movie" => Some("movie_hot_gaia"),
        "tv" => Some("tv_hot"),
        "rank_list_movie" => Some("movie_top250"),
        "rank_list_tv" => Some("tv_chinese_best_weekly"),
        "tv_chinese_best_weekly" => Some("tv_chinese_best_weekly"),
        "tv_global_best_weekly" => Some("tv_global_best_weekly"),
        "tv_variety_show" => Some("tv_variety_show"),
        _ => None,
    }
}

pub fn collection_value(tid: &str, tag: &str) -> String {
    let t = tag.trim();
    if !t.is_empty() {
        return t.to_string();
    }
    if let Some(mapped) = legacy_collection_id(tid) {
        return mapped.to_string();
    }
    tid.to_string()
}

/// 构造分类分页请求 `(url, 条目所在键)`
pub fn request_of(tid: &str, page: u32, tag: &str) -> Option<(String, &'static str)> {
    let known = CATS.iter().any(|(k, _)| *k == tid) || legacy_collection_id(tid).is_some();
    if !known {
        return None;
    }
    let start = page.saturating_sub(1) * PAGE_SIZE;
    let v = collection_value(tid, tag);
    let url = format!(
        "{API}/subject_collection/{}/items?start={start}&count={PAGE_SIZE}",
        urlencoding::encode(&v)
    );
    Some((url, "subject_collection_items"))
}

/// 首页预取 URL（与首分类保持一致以复用进程级缓存）
pub fn home_prefetch_url() -> String {
    format!("{API}/subject_collection/movie_hot_gaia/items?start=0&count={PAGE_SIZE}")
}

/// 从豆瓣分页响应中提取 `total` 并计算 `page_count`
pub fn pagination_of(v: &Value, page_size: u32) -> (Option<u32>, Option<u64>) {
    let total = v.get("total").and_then(|t| t.as_u64());
    let page_count = match (total, page_size as u64) {
        (Some(0), ps) if ps > 0 => Some(0),
        (Some(total), ps) if ps > 0 => {
            Some(((total + ps - 1) / ps).min(u32::MAX as u64) as u32)
        }
        _ => None,
    };
    (page_count, total)
}

// ═══════════════════════════════════════════════════════════════════════
//  进程级 TTL 内存缓存与同键并发请求合并
// ═══════════════════════════════════════════════════════════════════════

struct CacheEntry<T> {
    value: T,
    inserted_at: Instant,
    expires_at: Instant,
}

struct CacheState<T> {
    entries: HashMap<String, CacheEntry<T>>,
    inflight: HashMap<String, watch::Receiver<Option<Result<T, String>>>>,
}

struct TtlInflightCache<T> {
    ttl: fn(&T) -> Duration,
    max_entries: usize,
    state: Mutex<CacheState<T>>,
}

struct InflightGuard<'a, T: Clone> {
    cache: &'a TtlInflightCache<T>,
    key: String,
    tx: Option<watch::Sender<Option<Result<T, String>>>>,
}

impl<'a, T: Clone> InflightGuard<'a, T> {
    fn finish(mut self, result: Result<T, String>) -> Result<T, String> {
        let now = Instant::now();
        if let Ok(mut guard) = self.cache.state.lock() {
            guard.inflight.remove(&self.key);
            if let Ok(ref value) = result {
                guard.entries.retain(|_, e| e.expires_at > now);
                if !guard.entries.contains_key(&self.key)
                    && guard.entries.len() >= self.cache.max_entries
                {
                    if let Some(evict_key) = guard
                        .entries
                        .iter()
                        .min_by_key(|(_, e)| (e.inserted_at, e.expires_at))
                        .map(|(k, _)| k.clone())
                    {
                        guard.entries.remove(&evict_key);
                    }
                }
                guard.entries.insert(
                    self.key.clone(),
                    CacheEntry {
                        value: value.clone(),
                        inserted_at: now,
                        expires_at: now + (self.cache.ttl)(value),
                    },
                );
            }
        }
        if let Some(tx) = self.tx.take() {
            let _ = tx.send(Some(result.clone()));
        }
        result
    }
}

impl<T: Clone> Drop for InflightGuard<'_, T> {
    fn drop(&mut self) {
        if let Some(tx) = self.tx.take() {
            if let Ok(mut guard) = self.cache.state.lock() {
                guard.inflight.remove(&self.key);
            }
            let _ = tx.send(Some(Err("豆瓣请求已取消".to_string())));
        }
    }
}

impl<T: Clone + Send + Sync + 'static> TtlInflightCache<T> {
    fn new(ttl: fn(&T) -> Duration, max_entries: usize) -> Self {
        Self {
            ttl,
            max_entries: max_entries.max(1),
            state: Mutex::new(CacheState {
                entries: HashMap::new(),
                inflight: HashMap::new(),
            }),
        }
    }

    async fn get_or_fetch<F, Fut>(&self, key: String, fetcher: F) -> Result<T, String>
    where
        F: FnOnce() -> Fut,
        Fut: Future<Output = Result<T, String>>,
    {
        let mut existing_rx = None;
        let mut leader_tx = None;
        {
            let mut guard = self.state.lock().map_err(|_| "豆瓣缓存锁异常".to_string())?;
            let now = Instant::now();
            if let Some(entry) = guard.entries.get(&key) {
                if entry.expires_at > now {
                    return Ok(entry.value.clone());
                }
                guard.entries.remove(&key);
            }
            if let Some(rx) = guard.inflight.get(&key) {
                existing_rx = Some(rx.clone());
            } else {
                let (tx, rx) = watch::channel(None);
                guard.inflight.insert(key.clone(), rx);
                leader_tx = Some(tx);
            }
        }

        if let Some(mut rx) = existing_rx {
            let ready = rx
                .wait_for(|v| v.is_some())
                .await
                .map_err(|_| "等待豆瓣并发请求失败".to_string())?;
            return ready
                .clone()
                .ok_or_else(|| "豆瓣并发请求返回空结果".to_string())?;
        }

        let guard = InflightGuard {
            cache: self,
            key,
            tx: leader_tx,
        };
        let res = fetcher().await;
        guard.finish(res)
    }

    fn clear_entries(&self) {
        if let Ok(mut guard) = self.state.lock() {
            guard.entries.clear();
        }
    }

    #[cfg(test)]
    fn clear(&self) {
        if let Ok(mut guard) = self.state.lock() {
            guard.entries.clear();
            guard.inflight.clear();
        }
    }
}

fn list_cache() -> &'static TtlInflightCache<Value> {
    static CACHE: OnceLock<TtlInflightCache<Value>> = OnceLock::new();
    CACHE.get_or_init(|| TtlInflightCache::new(|_| LIST_CACHE_TTL, LIST_CACHE_MAX_ENTRIES))
}

fn backdrop_cache() -> &'static TtlInflightCache<Option<String>> {
    static CACHE: OnceLock<TtlInflightCache<Option<String>>> = OnceLock::new();
    CACHE.get_or_init(|| {
        TtlInflightCache::new(
            |url| if url.is_some() { BACKDROP_CACHE_TTL } else { BACKDROP_MISS_TTL },
            BACKDROP_CACHE_MAX_ENTRIES,
        )
    })
}

/// 清理豆瓣列表/首页推荐的进程级内存缓存（保留剧照缓存与进行中的并发请求）。
pub fn clear_cache() {
    list_cache().clear_entries();
}

// ═══════════════════════════════════════════════════════════════════════
//  解析（纯函数，全部可离线测）
// ═══════════════════════════════════════════════════════════════════════

/// 将豆瓣图床普通海报路径规范化为 `l_ratio_poster`（高清且加载快，不强升 `raw`）
pub fn normalize_douban_poster_url(url: &str) -> String {
    let u = url.trim();
    if u.is_empty() {
        return String::new();
    }
    if !u.contains("doubanio.com/") {
        return u.to_string();
    }
    for ratio in ["/s_ratio_poster/", "/m_ratio_poster/", "/raw/"] {
        if u.contains(ratio) {
            return u.replacen(ratio, "/l_ratio_poster/", 1);
        }
    }
    u.to_string()
}

/// 将豆瓣图床缩略图路径提升为 `raw` 高清原图，保留纯裸 URL
pub fn upgrade_douban_image_url(url: &str) -> String {
    let u = url.trim();
    if u.is_empty() {
        return String::new();
    }
    // 签名图床会校验路径和查询串，必须保留原地址。
    if !u.contains("doubanio.com/") || u.contains('?') || u.contains("-sign.doubanio.com/") {
        return u.to_string();
    }
    for ratio in ["/s_ratio_poster/", "/m_ratio_poster/", "/l_ratio_poster/"] {
        if u.contains(ratio) {
            return u.replacen(ratio, "/raw/", 1);
        }
    }
    u.to_string()
}

/// 从条目里取 id（**数字或字符串都认**；实测 `id` 两种形态都出现过）
pub fn id_of(o: &Value) -> Option<String> {
    let x = o.get("id")?;
    let s = if let Some(n) = x.as_i64() {
        n.to_string()
    } else {
        x.as_str()?.trim().to_string()
    };
    if s.is_empty() {
        None
    } else {
        Some(s)
    }
}

/// 从条目里取封面，兼容 `cover.url` / `pic.large` / `pic.normal` / `cover_url` / `images[0]` / `photos[0]`，
/// 并将豆瓣图床海报路径规范化为 `l_ratio_poster`（返回纯裸 URL，不带 `@Referer=...`）。
pub fn cover_of(o: &Value) -> Option<String> {
    let candidates = [
        o.get("cover").and_then(|c| c.get("url")).and_then(|x| x.as_str()),
        o.get("pic").and_then(|p| p.get("large")).and_then(|x| x.as_str()),
        o.get("pic").and_then(|p| p.get("normal")).and_then(|x| x.as_str()),
        o.get("cover_url").and_then(|x| x.as_str()),
        o.get("images")
            .and_then(|x| x.as_array())
            .and_then(|a| a.first())
            .and_then(|x| x.as_str()),
        o.get("photos")
            .and_then(|x| x.as_array())
            .and_then(|a| a.first())
            .and_then(|x| x.as_str()),
    ];
    for candidate in candidates.into_iter().flatten() {
        let trimmed = candidate.trim();
        if !trimmed.is_empty() {
            return Some(normalize_douban_poster_url(trimmed));
        }
    }
    None
}

/// 从条目里取"评分：<值>"备注（DEX 的 `评分：` + `rating.value`）
pub fn remark_of(o: &Value) -> Option<String> {
    if let Some(v) = o.get("rating").and_then(|r| r.get("value")) {
        let s = if let Some(f) = v.as_f64() {
            if f > 0.0 {
                format!("评分：{f}")
            } else {
                String::new()
            }
        } else {
            v.as_str()
                .filter(|s| !s.trim().is_empty() && *s != "0")
                .map(|s| format!("评分：{s}"))
                .unwrap_or_default()
        };
        if !s.is_empty() {
            return Some(s);
        }
    }
    // 退到 `card_subtitle`（实测大部分条目都有：`2026 / 中国大陆 / 犯罪 武侠 古装 / 刘文普`）
    o.get("card_subtitle")
        .or_else(|| o.get("episodes_info"))
        .and_then(|x| x.as_str())
        .filter(|s| !s.trim().is_empty())
        .map(|s| s.trim().to_string())
}

/// `items[]` / `subject_collection_items[]` → 条目；**0 条 ⇒ Err**
///
/// # 为什么必须 Err（铁律 149）
/// ```text
/// 豆瓣的"某分类今天没内容"与"上游改协议了"在**空数组**上长得一模一样。
/// ⇒ 空数组一律当错报出来（错误里带 key 名 + 数组长度 + 前几个顶层键），
///   而不是"成功返回 0 条"让用户看到一个永远空着的分类。
/// ```
pub fn items_of(v: &Value, key: &str, what: &str) -> Result<Vec<CspItem>, String> {
    let arr = v.get(key).and_then(|x| x.as_array()).ok_or_else(|| {
        format!(
            "上游 {what} 响应里没有 {key}（实际顶层键：{:?}）",
            v.as_object()
                .map(|o| o.keys().take(8).cloned().collect::<Vec<_>>())
                .unwrap_or_default()
        )
    })?;
    let mut out = Vec::new();
    for o in arr {
        let Some(id) = id_of(o) else { continue };
        let title = match o.get("title").and_then(|x| x.as_str()) {
            Some(t) if !t.trim().is_empty() => t.trim().to_string(),
            _ => match o.get("name").and_then(|x| x.as_str()) {
                Some(t) if !t.trim().is_empty() => t.trim().to_string(),
                _ => continue,
            },
        };
        // DEX 的 filterItemsWithoutPic：**没有图的条目直接丢**（豆瓣榜单里混着人物条目）
        let Some(cover) = cover_of(o) else { continue };
        out.push(CspItem {
            id,
            title,
            cover: Some(cover),
            subtitle: remark_of(o),
        });
    }
    if out.is_empty() {
        return Err(format!(
            "上游 {what} 的 {key} 解析出 0 条（{key} 有 {} 项）—— \
             上游改协议、或该分类当下确实没有带图的条目",
            arr.len()
        ));
    }
    Ok(out)
}

fn read_dim(v: &Value) -> Option<(u64, u64)> {
    let w = v.get("width").and_then(|x| x.as_u64())?;
    let h = v.get("height").and_then(|x| x.as_u64())?;
    if w == 0 || h == 0 {
        return None;
    }
    Some((w, h))
}

/// 从豆瓣剧照列表 JSON 中挑选符合原生横版比例的剧照 URL（优先 `raw`，其次 `large`）
pub fn pick_backdrop_url(v: &Value) -> Option<String> {
    let photos = v.get("photos").and_then(|x| x.as_array())?;
    let mut fallback = None;
    for photo in photos {
        let image = photo.get("image");
        let fallback_dim = image
            .and_then(|img| {
                img.get("raw")
                    .and_then(read_dim)
                    .or_else(|| img.get("large").and_then(read_dim))
                    .or_else(|| img.get("normal").and_then(read_dim))
            })
            .or_else(|| read_dim(photo));
        for variant in ["raw", "large"] {
            let Some(node) = image.and_then(|img| img.get(variant)) else {
                continue;
            };
            let Some(url) = node.get("url").and_then(|x| x.as_str()).map(str::trim) else {
                continue;
            };
            if url.is_empty() {
                continue;
            }
            let Some((w, h)) = read_dim(node).or(fallback_dim) else {
                continue;
            };
            if w >= 640 && h >= 320 && w.saturating_mul(5) >= h.saturating_mul(7) {
                if w >= 1280 && h >= 720 {
                    return Some(upgrade_douban_image_url(url));
                }
                fallback.get_or_insert(url);
            }
        }
    }
    fallback.map(upgrade_douban_image_url)
}

/// 从 ext 的 `q` 里取一个键的裸值（如 `榜单` / `tags` / `area`）
///
/// ⚠️ 刻意只做**裸键值**扫描：ext 可能是字符串也可能是对象，本仓契约是"原样文本"。
///
/// ★ 第一版只认 `key=` 与 `"key":"v"` 两种，**漏了 JSON 里常见的 `"key":"v"` 之外
///   那种"值在键后面隔着冒号"的形态**（实测喂 `{"tags":"动画"}` 返回 None ⇒ 门禁红）。
///   ⇒ 改为：先按分隔符切段，再在每段里找 `<key><sep><value>`，且**剥掉包围的引号**
///     与尾部标点。判据见 `q_value_scans_bare_keys`。
pub fn q_value(ext: &str, key: &str) -> Option<String> {
    let t = ext.trim();
    if t.is_empty() {
        return None;
    }
    for seg in t.split(['&', '?', '{', '}', ',']) {
        let s = seg.trim();
        if s.is_empty() {
            continue;
        }
        for sep in ['=', ':'] {
            let pat = format!("{key}{sep}");
            if let Some(rest) = s.strip_prefix(&pat) {
                // 剥掉包围的引号 + 去掉尾部可能的引号
                let v = rest.trim().trim_matches('"').trim().trim_end_matches('"').trim();
                if !v.is_empty() {
                    return Some(v.to_string());
                }
                // 该键存在但值为空 ⇒ 继续找下一个段（可能还有别处给了值）
            }
        }
        // 键在段中间（`…"tags":"动画"…` 被上面的 `,`/`{}"` 切过之后一般已经对齐，
        // 但 `:` 两侧带空格时 rest 会带前导空格 —— trim 已处理）
    }
    // 兜底：整段里直接找 `"key": "v"` / `key: v` 形态（容忍空格）
    let pat = format!("\"{key}\"");
    if let Some(pos) = t.find(&pat) {
        let after = &t[pos + pat.len()..];
        let after = after.trim_start();
        let after = after.strip_prefix(':').or_else(|| after.strip_prefix('='))?.trim();
        let v = after.trim_start_matches('"').split('"').next().unwrap_or("").trim();
        if !v.is_empty() {
            return Some(v.to_string());
        }
    }
    None
}

/// `homePage`（`/peizhi.json`）能裁剪分类：逗号分隔**只留列出的** key
///
/// 取不到 / 空 ⇒ **返回全部 8 个**（DEX 的兜底就是这个：`isEmpty` 就不裁剪）。
pub fn cats_of_homepage(home_page: &str) -> Vec<CspCategory> {
    let wanted: Vec<&str> = home_page
        .split(',')
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
    CATS.iter()
        .filter(|(k, _)| wanted.is_empty() || wanted.contains(k))
        .map(|(k, n)| CspCategory {
            id: (*k).to_string(),
            name: (*n).to_string(),
        })
        .collect()
}

// ═══════════════════════════════════════════════════════════════════════
//  站点实现
// ═══════════════════════════════════════════════════════════════════════

pub struct Douban {
    client: super::http_context::CspHttpContext,
}

impl Douban {
    pub const CLASS: &'static str = "Douban";

    pub fn new() -> Self {
        let client = super::http_context::CspHttpContext::new(|| reqwest::Client::builder()
            // Ignore environment proxies; an injected context applies the app's policy.
            .no_proxy()
            .timeout(std::time::Duration::from_secs(20))
        );
        Self { client }
    }

    async fn get_raw(&self, url: &str) -> Result<(reqwest::StatusCode, reqwest::Url, String), String> {
        let resp = self
            .client
            .client()?
            .get(url)
            .header("Host", MSG_HOST)
            .header(reqwest::header::CONNECTION, "Keep-Alive")
            .header(reqwest::header::REFERER, MSG_REFERER)
            .header(reqwest::header::USER_AGENT, MSG_UA)
            .header(reqwest::header::ACCEPT, "application/json")
            .send()
            .await
            .map_err(|e| format!("请求豆瓣失败（{url}）：{e}"))?;
        let status = resp.status();
        let response_url = resp.url().clone();
        let body = if self.client.is_discovery()? {
            super::http_context::bounded_response_text(resp, 2 * 1024 * 1024, "豆瓣").await?
        } else {
            resp.text().await.map_err(|e| format!("读取豆瓣响应失败（{url}）：{e}"))?
        };
        Ok((status, response_url, body))
    }

    /// 底层无缓存 JSON 请求（供代理测试与缓存回源使用）
    async fn get_json(&self, url: &str) -> Result<Value, String> {
        let (status, _, body) = self.get_raw(url).await?;
        if !status.is_success() {
            let head = body.chars().take(80).collect::<String>();
            return Err(format!("豆瓣返回 HTTP {status}（{url}）：{head}"));
        }
        serde_json::from_str(&body).map_err(|e| {
            format!(
                "豆瓣响应不是合法 JSON（{url}）：{e}；前 100 字：{}",
                body.chars().take(100).collect::<String>()
            )
        })
    }

    /// 带进程级 30 分钟 TTL 缓存与并发请求合并的 JSON 请求（发现代理模式自动绕过缓存）
    async fn get_json_cached(&self, url: &str) -> Result<Value, String> {
        if self.client.is_discovery()? {
            return self.get_json(url).await;
        }
        list_cache()
            .get_or_fetch(url.to_string(), || self.get_json(url))
            .await
    }

    /// 获取豆瓣条目的原生横版剧照 URL，合并并发请求，命中缓存 60 分钟，未命中缓存 1 分钟。
    pub async fn fetch_backdrop_url(&self, subject_id: &str) -> Result<Option<String>, String> {
        self.fetch_backdrop_url_with_base(API, subject_id).await
    }

    async fn fetch_backdrop_url_with_base(
        &self,
        base: &str,
        subject_id: &str,
    ) -> Result<Option<String>, String> {
        let id = subject_id.trim();
        if id.is_empty() {
            return Ok(None);
        }
        let base = base.trim_end_matches('/');
        let key = format!("{base}::backdrop::{id}");
        if self.client.is_discovery()? {
            return self.fetch_backdrop_uncached(base, id).await;
        }
        backdrop_cache()
            .get_or_fetch(key, || self.fetch_backdrop_uncached(base, id))
            .await
    }

    async fn fetch_backdrop_uncached(&self, base: &str, id: &str) -> Result<Option<String>, String> {
        let encoded = urlencoding::encode(id);
        let tv_path = format!("/tv/{encoded}/photos");
        let mut kind = "movie";
        let mut start = 0;
        let mut total = None;
        let mut page = 0;
        while let Some(&count) = BACKDROP_PAGE_SIZES.get(page) {
            let url = format!("{base}/{kind}/{encoded}/photos?type=S&start={start}&count={count}&items_only=1");
            let (status, response_url, body) = self.get_raw(&url).await?;
            // 剧集的电影接口会重定向到 /tv，后续页直接访问剧集接口。
            if response_url.path().ends_with(&tv_path) {
                kind = "tv";
            }
            let try_tv = page == 0 && kind == "movie";
            if try_tv && matches!(status.as_u16(), 301 | 302 | 307 | 308 | 404) {
                kind = "tv";
                continue;
            }
            if status == reqwest::StatusCode::NOT_FOUND && page == 0 {
                return Ok(None);
            }
            if !status.is_success() {
                return Err(format!("豆瓣剧照返回 HTTP {status}（{url}）"));
            }
            let v: Value = serde_json::from_str(&body)
                .map_err(|e| format!("豆瓣剧照响应不是合法 JSON（{url}）：{e}"))?;
            let Some(photos) = v.get("photos").and_then(Value::as_array) else {
                if try_tv {
                    kind = "tv";
                    continue;
                }
                return Err(format!("豆瓣剧照响应缺少有效的 photos 数组（{url}）"));
            };
            if let Some(url) = pick_backdrop_url(&v) {
                return Ok(Some(url));
            }
            start += photos.len() as u64;
            total = v.get("total").and_then(Value::as_u64).or(total);
            if photos.is_empty() || total.map_or(photos.len() < count, |n| start >= n) {
                break;
            }
            page += 1;
        }
        Ok(None)
    }

    /// `/peizhi.json` 取 `homePage`（裁剪用）；取不到 ⇒ 空串（= 不裁剪）
    ///
    /// ⚠️ DEX 是**读本地文件** `/peizhi.json`（`merge.m.k.d/a` 那对 File API），
    ///    不是网络请求 —— 那是 TVBox 的"配置目录下放一个 peizhi.json 就能裁剪首页"的能力。
    ///    本仓**没有**等价的"每源本地配置文件"机制（无能力位）⇒ 这里如实留空，
    ///    即**全 8 个分类都上**（与 DEX 在文件缺失时的兜底**行为一致**）。
    fn home_page_of(_ext: &str) -> String {
        String::new()
    }
}

impl Default for Douban {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl CspSite for Douban {
    fn set_http_context(&self, proxy: std::sync::Arc<crate::proxy::ProxyStore>, provider: &str) {
        self.client.set_proxy(proxy, provider);
    }

    fn discovery_proxy(&self, proxy: Option<reqwest::Proxy>) -> bool {
        if let Some(proxy) = proxy {
            self.client.set_discovery_proxy(proxy);
        }
        true
    }

    fn class(&self) -> &'static str {
        Self::CLASS
    }

    async fn home(&self, ext: &str) -> Result<CspHome, String> {
        let categories = cats_of_homepage(&Self::home_page_of(ext));
        let items = match self.get_json_cached(&home_prefetch_url()).await {
            Ok(v) => items_of(&v, "subject_collection_items", "首页预取")
                .unwrap_or_default(),
            Err(_) => Vec::new(),
        };
        Ok(CspHome { categories, items })
    }

    async fn list(&self, tid: &str, page: u32, ext: &str) -> Result<CspList, String> {
        let tag = q_value(ext, "榜单")
            .or_else(|| q_value(ext, "tag"))
            .or_else(|| q_value(ext, "tags"))
            .or_else(|| q_value(ext, "area"))
            .unwrap_or_default();
        let (url, key) = request_of(tid, page, &tag).ok_or_else(|| {
            format!(
                "未知分类 {tid:?}（默认分类：{:?}）",
                CATS.iter().map(|(k, _)| *k).collect::<Vec<_>>()
            )
        })?;
        let v = self.get_json_cached(&url).await?;
        let items = items_of(&v, key, &format!("分类 {tid} 第 {page} 页"))?;
        let (page_count, total) = pagination_of(&v, PAGE_SIZE);
        Ok(CspList {
            items,
            page,
            page_count,
            total,
        })
    }

    /// ★ **本类不支持搜索** —— DEX 里 Douban **没有** `searchContent`
    ///   （见文件头「已知缺口 ②」）。手写 Err 点名原因，不占位返回空。
    async fn search(&self, _kw: &str, _page: u32, _ext: &str) -> Result<CspList, String> {
        Err("Douban 不支持搜索（上游类本来就不提供 searchContent：它是推荐/榜单源；\
             原实现是靠宿主 `msearch:` 钩子按标题跨源找片，本仓无该等价位）"
            .to_string())
    }

    fn supports_search(&self) -> bool {
        false
    }

    fn is_catalog_only(&self) -> bool {
        true
    }

    /// ★ **本类不提供详情** —— DEX 里 Douban **没有** `detailContent`
    ///   （见文件头「已知缺口 ①②」）。
    async fn detail(&self, id: &str, _ext: &str) -> Result<CspDetail, String> {
        Err(format!(
            "Douban 不提供详情（上游类没有 detailContent；它是推荐/榜单源，\
             条目 id={id:?} 在原实现里靠宿主 `msearch:` 钩子按标题跨源找片，\
             本仓无该等价位 ⇒ 本仓无等价位，未实现）"
        ))
    }

    /// ★ **本类不提供播放** —— DEX 里 Douban **没有** `playerContent`。
    async fn play(&self, _flag: &str, id: &str, _ext: &str) -> Result<Vec<CspPlay>, String> {
        Err(format!(
            "Douban 不提供播放（上游类没有 playerContent；它是推荐/榜单源，\
             条目 id={id:?} 在原实现里靠宿主 `msearch:` 钩子跨源找片，\
             本仓无该等价位 ⇒ 本仓无等价位，未实现）"
        ))
    }
}

// ═══════════════════════════════════════════════════════════════════════
//  ★★★ 自注册
// ═══════════════════════════════════════════════════════════════════════
crate::csp::register_site!(Douban);

#[cfg(test)]
#[path = "douban_proxy_tests.rs"]
mod proxy_tests;

// ═══════════════════════════════════════════════════════════════════════
//  测试
// ═══════════════════════════════════════════════════════════════════════

#[cfg(test)]
mod tests {
    use super::*;
    use crate::csp::http_context::test_support::serve;
    use axum::response::IntoResponse;
    use serde_json::json;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::Arc;

    #[test]
    fn cats_are_positionally_paired() {
        assert_eq!(CATS.len(), 24);
        assert_eq!(CATS[0], ("movie_hot_gaia", "热播电影"));
        assert_eq!(CATS[4], ("movie_weekly_best", "一周口碑电影"));
        assert_eq!(CATS[11], ("tv_hot", "热播剧集"));
        assert_eq!(CATS[23], ("tv_documentary", "纪录片"));
        let mut seen = std::collections::HashSet::new();
        for (id, label) in CATS {
            assert!(!id.is_empty() && !label.is_empty());
            assert!(seen.insert(*id), "分类 ID 重复：{id}");
        }
    }

    #[test]
    fn request_shape_matches_live_readings() {
        let (u, k) = request_of("movie_hot_gaia", 1, "").unwrap();
        assert_eq!(
            u,
            "https://m.douban.com/rexxar/api/v2/subject_collection/movie_hot_gaia/items?start=0&count=50"
        );
        assert_eq!(k, "subject_collection_items");
        assert!(!u.contains("apikey="), "m.douban.com 接口无需 apikey：{u}");

        let (u2, k2) = request_of("tv_hot", 1, "").unwrap();
        assert!(
            u2.contains("https://m.douban.com/rexxar/api/v2/subject_collection/tv_hot/items?start=0&count=50"),
            "{u2}"
        );
        assert_eq!(k2, "subject_collection_items");

        // 旧分类 ID 兼容映射
        for (legacy, target) in [
            ("hot_gaia", "movie_hot_gaia"),
            ("movie_hot", "movie_hot"),
            ("anime_hot", "tv_animation"),
            ("movie", "movie_hot_gaia"),
            ("tv", "tv_hot"),
            ("rank_list_movie", "movie_top250"),
            ("rank_list_tv", "tv_chinese_best_weekly"),
            ("tv_chinese_best_weekly", "tv_chinese_best_weekly"),
            ("tv_global_best_weekly", "tv_global_best_weekly"),
            ("tv_variety_show", "tv_variety_show"),
        ] {
            let (url, key) = request_of(legacy, 1, "").unwrap();
            assert!(
                url.contains(&format!("/subject_collection/{target}/items?start=0&count=50")),
                "{legacy} -> {url}"
            );
            assert_eq!(key, "subject_collection_items");
        }

        let (u5b, _) = request_of("rank_list_tv", 1, "tv_chinese_best_weekly").unwrap();
        assert!(u5b.contains("/subject_collection/tv_chinese_best_weekly/items?"), "{u5b}");

        // 分页：start = (page-1)*50
        let (u6, _) = request_of("hot_gaia", 3, "").unwrap();
        assert!(u6.contains("start=100&count=50"), "{u6}");

        // 未知分类 ⇒ None
        assert!(request_of("不存在", 1, "").is_none());

        // 首页预取走 m.douban.com movie_hot_gaia
        assert_eq!(
            home_prefetch_url(),
            "https://m.douban.com/rexxar/api/v2/subject_collection/movie_hot_gaia/items?start=0&count=50"
        );
    }

    #[test]
    fn pagination_parses_total_and_computes_page_count() {
        let v: Value = serde_json::from_str(r#"{"total": 353, "count": 50}"#).unwrap();
        assert_eq!(pagination_of(&v, PAGE_SIZE), (Some(8), Some(353)));

        let exact: Value = serde_json::from_str(r#"{"total": 250}"#).unwrap();
        assert_eq!(pagination_of(&exact, PAGE_SIZE), (Some(5), Some(250)));

        let zero: Value = serde_json::from_str(r#"{"total": 0}"#).unwrap();
        assert_eq!(pagination_of(&zero, PAGE_SIZE), (Some(0), Some(0)));

        let missing: Value = serde_json::from_str(r#"{"subject_collection_items": []}"#).unwrap();
        assert_eq!(pagination_of(&missing, PAGE_SIZE), (None, None));
    }

    #[test]
    fn empty_items_are_an_error() {
        // 键名变了
        let wrong: Value = serde_json::from_str(r#"{"itmes":[{"id":1,"title":"x"}]}"#).unwrap();
        let e = items_of(&wrong, "items", "热门电影").expect_err("★ 键名变了必须 Err");
        assert!(e.contains("items"), "错误要点名缺的键：{e}");
        assert!(e.contains("itmes"), "错误要带回实际的顶层键便于定位：{e}");

        // 数组空
        let empty: Value = serde_json::from_str(r#"{"items":[]}"#).unwrap();
        let e2 = items_of(&empty, "items", "热门电影").expect_err("★ 0 条必须 Err");
        assert!(e2.contains("0 条"), "{e2}");

        // 有项但全没图（DEX 的 filterItemsWithoutPic 会把它们丢掉 ⇒ 结果仍是 0 条）
        let nopic: Value =
            serde_json::from_str(r#"{"items":[{"id":1,"title":"人物条目"}]}"#).unwrap();
        let e3 = items_of(&nopic, "items", "热门电影").expect_err("★ 全无图也必须 Err");
        assert!(e3.contains("0 条"), "{e3} → 这正是「空集恒真」的反面形态");
    }

    #[test]
    fn parses_three_item_shapes() {
        let v1: Value = serde_json::from_str(
            r#"{"subject_collection_items":[
                {"id":"35724561","title":"怒刺",
                 "cover":{"url":"https://img9.doubanio.com/view/photo/m_ratio_poster/public/p1.jpg"},
                 "pic":{"normal":"https://img9.doubanio.com/view/photo/s_ratio_poster/public/p1_old.jpg"},
                 "rating":{"value":4.6},"card_subtitle":"2026 / 中国大陆 / 犯罪 武侠 古装"},
                {"id":36675942,"title":"剧集A",
                 "pic":{"large":"https://img1.doubanio.com/view/photo/l_ratio_poster/public/p2.jpg",
                        "normal":"https://img1.doubanio.com/view/photo/s_ratio_poster/public/p2_s.jpg"},
                 "rating":{"value":0},"card_subtitle":"2026 / 中国大陆 / 剧情"}]}"#,
        )
        .unwrap();
        let l = items_of(&v1, "subject_collection_items", "热播电影").unwrap();
        assert_eq!(l.len(), 2);
        assert_eq!(l[0].id, "35724561");
        assert_eq!(l[0].title, "怒刺");
        assert_eq!(
            l[0].cover.as_deref(),
            Some("https://img9.doubanio.com/view/photo/l_ratio_poster/public/p1.jpg")
        );
        assert_eq!(l[0].subtitle.as_deref(), Some("评分：4.6"));
        assert_eq!(
            l[1].cover.as_deref(),
            Some("https://img1.doubanio.com/view/photo/l_ratio_poster/public/p2.jpg")
        );
        assert_eq!(
            l[1].subtitle.as_deref(),
            Some("2026 / 中国大陆 / 剧情"),
        );

        let v2: Value = serde_json::from_str(
            r#"{"subject_collection_items":[{"id":36675942,"title":"小城大事",
                 "pic":{"normal":"https://img3.doubanio.com/view/photo/s_ratio_poster/public/p3.jpg"},
                 "episodes_info":"更新至第14集"}]}"#,
        )
        .unwrap();
        let l2 = items_of(&v2, "subject_collection_items", "热播剧集").unwrap();
        assert_eq!(l2[0].id, "36675942");
        assert_eq!(
            l2[0].cover.as_deref(),
            Some("https://img3.doubanio.com/view/photo/l_ratio_poster/public/p3.jpg")
        );
        assert_eq!(l2[0].subtitle.as_deref(), Some("更新至第14集"));

        let v3: Value = serde_json::from_str(
            r#"{"subject_collection_items":[{"id":1,"title":"榜单片",
                 "cover_url":"https://img1/c.jpg"}]}"#,
        )
        .unwrap();
        let l3 = items_of(&v3, "subject_collection_items", "电影榜单").unwrap();
        assert_eq!(l3[0].cover.as_deref(), Some("https://img1/c.jpg"));

        let v4: Value = serde_json::from_str(
            r#"{"items":[
                {"id":"2","title":"图集片","images":["https://img2.doubanio.com/view/photo/m_ratio_poster/public/p4.jpg"]},
                {"id":"3","title":"照片片","photos":["https://img/p.jpg"]}
            ]}"#,
        )
        .unwrap();
        let l4 = items_of(&v4, "items", "x").unwrap();
        assert_eq!(
            l4[0].cover.as_deref(),
            Some("https://img2.doubanio.com/view/photo/l_ratio_poster/public/p4.jpg")
        );
        assert_eq!(l4[1].cover.as_deref(), Some("https://img/p.jpg"));
    }

    #[test]
    fn cover_is_a_bare_url_without_tvbox_header_suffix() {
        let v: Value = serde_json::from_str(
            r#"{"items":[{"id":"1","title":"x","pic":{"normal":"https://img9.doubanio.com/view/photo/s_ratio_poster/public/p.jpg"}}]}"#,
        )
        .unwrap();
        let c = items_of(&v, "items", "x").unwrap()[0].cover.clone().unwrap();
        assert_eq!(c, "https://img9.doubanio.com/view/photo/l_ratio_poster/public/p.jpg");
        assert!(!c.contains('@'), "★ 不许带 @ 尾巴（本仓没有那个地址语法）：{c}");
        assert!(!c.contains("Referer"), "★ 不许把 Referer 拼进 URL：{c}");

        assert_eq!(COVER_REFERER, "https://m.douban.com/");
        assert!(COVER_UA.contains("Chrome/"), "{COVER_UA}");
    }

    /// ★★ 三段"上游不提供"必须**手写 Err**（不是 `Ok(空)`），能力位必须是 false
    ///
    /// DEX 依据：Douban 的 methods 清单里**没有** detailContent/playerContent/searchContent。
    /// 注入：把任一段改成 `Ok(Default::default())` ⇒ 本条红。
    ///
    /// ⚠️ 用 `#[tokio::test]` 时**不能**再叠 `#[test]`。
    #[tokio::test]
    async fn unsupported_segments_error_instead_of_returning_empty() {
        let s = Douban::new();
        assert!(!s.supports_search(), "★ 不提供搜索 ⇒ 能力位必须 false");

        let e1 = s.search("庆余年", 1, "").await.expect_err("★ 搜索必须 Err");
        assert!(e1.contains("不支持搜索"), "{e1}");
        assert!(e1.contains("msearch"), "要点名真实原因（本仓无 msearch: 等价位）：{e1}");

        let e2 = s.detail("35724561", "").await.expect_err("★ 详情必须 Err");
        assert!(e2.contains("不提供详情"), "{e2}");
        assert!(e2.contains("35724561"), "错误要带上 id 便于定位：{e2}");
        assert!(e2.contains("无等价位"), "要点名缺口：{e2}");

        let e3 = s.play("", "35724561", "").await.expect_err("★ 播放必须 Err");
        assert!(e3.contains("不提供播放"), "{e3}");
    }

    #[test]
    fn homepage_trims_categories_in_order() {
        assert_eq!(cats_of_homepage("").len(), 24);
        let three = cats_of_homepage("tv_animation,movie_top250,movie_hot_gaia");
        assert_eq!(three.len(), 3);
        assert_eq!(
            three.iter().map(|c| c.id.clone()).collect::<Vec<_>>(),
            vec!["movie_hot_gaia", "movie_top250", "tv_animation"],
        );
        assert_eq!(cats_of_homepage("  , ,  ").len(), 24);
        assert_eq!(cats_of_homepage("不存在的key").len(), 0);
    }

    #[test]
    fn collection_defaults_per_category() {
        assert_eq!(collection_value("movie_hot_gaia", ""), "movie_hot_gaia");
        assert_eq!(collection_value("movie_hot", ""), "movie_hot");
        assert_eq!(collection_value("tv_hot", ""), "tv_hot");
        assert_eq!(collection_value("show_hot", ""), "show_hot");
        assert_eq!(collection_value("tv_animation", ""), "tv_animation");
        assert_eq!(collection_value("hot_gaia", ""), "movie_hot_gaia");
        assert_eq!(collection_value("anime_hot", ""), "tv_animation");
        assert_eq!(collection_value("movie", ""), "movie_hot_gaia");
        assert_eq!(collection_value("tv", ""), "tv_hot");
        assert_eq!(collection_value("rank_list_movie", ""), "movie_top250");
        assert_eq!(collection_value("rank_list_tv", ""), "tv_chinese_best_weekly");
        assert_ne!(
            collection_value("rank_list_movie", ""),
            collection_value("rank_list_tv", ""),
        );
        assert_eq!(collection_value("tv_hot", "tv_domestic"), "tv_domestic");
    }

    #[test]
    fn pick_backdrop_filters_landscape_and_prefers_raw() {
        let payload: Value = serde_json::from_str(
            r#"{
              "photos": [
                {
                  "image": {
                    "raw": {"url": "https://img9.doubanio.com/view/photo/raw/public/portrait.jpg", "width": 800, "height": 1200}
                  }
                },
                {
                  "image": {
                    "raw": {"url": "https://img9.doubanio.com/view/photo/raw/public/too_small.jpg", "width": 500, "height": 280}
                  }
                },
                {
                  "image": {
                    "large": {"url": "https://img9.doubanio.com/view/photo/l/public/still_l.jpg", "width": 1280, "height": 720},
                    "raw": {"url": "https://img9.doubanio.com/view/photo/raw/public/still_raw.jpg", "width": 1920, "height": 1080}
                  }
                }
              ]
            }"#,
        )
        .unwrap();
        assert_eq!(
            pick_backdrop_url(&payload).as_deref(),
            Some("https://img9.doubanio.com/view/photo/raw/public/still_raw.jpg")
        );

        let large_only: Value = serde_json::from_str(
            r#"{
              "photos": [
                {
                  "image": {
                    "large": {"url": "https://img1.doubanio.com/view/photo/l/public/still_large.jpg", "width": 1000, "height": 560}
                  }
                }
              ]
            }"#,
        )
        .unwrap();
        assert_eq!(
            pick_backdrop_url(&large_only).as_deref(),
            Some("https://img1.doubanio.com/view/photo/l/public/still_large.jpg")
        );

        let zero_raw_dim: Value = serde_json::from_str(
            r#"{
              "photos": [
                {
                  "image": {
                    "raw": {"url": "", "width": 0, "height": 0},
                    "large": {"url": "https://qnmob3-sign.doubanio.com/view/photo/l_ratio_poster/public/still.jpg"},
                    "normal": {"width": 1280, "height": 720}
                  }
                }
              ]
            }"#,
        )
        .unwrap();
        assert_eq!(
            pick_backdrop_url(&zero_raw_dim).as_deref(),
            Some("https://qnmob3-sign.doubanio.com/view/photo/l_ratio_poster/public/still.jpg")
        );
    }

    #[tokio::test]
    async fn backdrop_pages_once_for_hd_and_coalesces_concurrent_lookups() {
        const HD: &str = "https://img9.doubanio.com/view/photo/l/public/p2397722198.jpg";
        let srv = serve(|req| {
            assert_eq!(req.uri.path(), "/movie/4934987/photos");
            let small = json!({"image":{"raw":null,"large":{"width":600,"height":457,"url":"https://img/s.jpg"}}});
            let photos = match req.uri.query().unwrap() {
                "type=S&start=0&count=15&items_only=1" => vec![small; 15],
                "type=S&start=15&count=50&items_only=1" => {
                    let mut photos = vec![small; 50];
                    photos[5] = json!({"image":{"large":{"width":827,"height":472,"url":"https://img/m.jpg"}}});
                    photos[21] = json!({"image":{"raw":null,"large":{"width":1600,"height":900,"url":HD}}});
                    photos
                }
                _ => return axum::http::StatusCode::BAD_REQUEST.into_response(),
            };
            axum::Json(json!({"total": 290, "photos": photos})).into_response()
        }).await;
        let site = Douban::new();
        let lookup = || site.fetch_backdrop_url_with_base(&srv.url, "4934987");
        let (first, concurrent) = tokio::join!(lookup(), lookup());
        assert_eq!(first.unwrap().as_deref(), Some(HD));
        assert_eq!(concurrent.unwrap().as_deref(), Some(HD));
        assert_eq!(lookup().await.unwrap().as_deref(), Some(HD));
        assert_eq!(srv.hits.lock().unwrap().len(), 2);
    }

    #[tokio::test]
    async fn backdrop_paginates_on_redirected_tv_route_and_preserves_signed_large_url() {
        const SIGNED: &str = "https://qnmob3-sign.doubanio.com/view/photo/l_ratio_poster/public/p.jpg?sa_cv=fixture&imageView2/2/q/80";
        let srv = serve(|req| {
            match (req.uri.path(), req.uri.query().unwrap()) {
                ("/movie/series/photos", "type=S&start=0&count=15&items_only=1") => (
                    axum::http::StatusCode::MOVED_PERMANENTLY,
                    [("location", "/tv/series/photos?type=S&start=0&count=15&items_only=1")],
                ).into_response(),
                ("/tv/series/photos", "type=S&start=0&count=15&items_only=1") => {
                    axum::Json(json!({"total": 344, "photos": [{}, {}]})).into_response()
                }
                ("/tv/series/photos", "type=S&start=2&count=50&items_only=1") => {
                    axum::Json(json!({"photos": [{"image": {
                        "raw": null, "large": {"width": 1600, "height": 900, "url": SIGNED}
                    }}]})).into_response()
                }
                _ => axum::http::StatusCode::BAD_REQUEST.into_response(),
            }
        }).await;
        let site = Douban::new();
        let url = site.fetch_backdrop_url_with_base(&srv.url, "series").await.unwrap();
        assert_eq!(url.as_deref(), Some(SIGNED));
        assert_eq!(srv.hits.lock().unwrap().len(), 3);
    }

    #[tokio::test]
    async fn backdrop_bounds_pages_and_only_briefly_caches_misses() {
        let srv = serve(|req| {
            let first = req.uri.query() == Some("type=S&start=0&count=15&items_only=1");
            let page = match req.uri.path() {
                "/movie/no-total/photos" => json!({"photos":vec![json!({}); if first { 15 } else { 50 }]}),
                "/movie/short/photos" => json!({"photos":[{}]}),
                "/movie/complete/photos" => json!({"total":15,"photos":vec![json!({}); 15]}),
                "/movie/empty/photos" => json!({"total":290,"photos":[]}),
                _ => return axum::http::StatusCode::BAD_REQUEST.into_response(),
            };
            axum::Json(page).into_response()
        }).await;
        let site = Douban::new();
        for (id, expected) in [("no-total", 3), ("short", 1), ("complete", 1), ("empty", 1)] {
            let before = srv.hits.lock().unwrap().len();
            for _ in 0..2 {
                assert_eq!(site.fetch_backdrop_url_with_base(&srv.url, id).await.unwrap(), None);
            }
            assert_eq!(srv.hits.lock().unwrap().len() - before, expected, "{id}");
            let state = backdrop_cache().state.lock().unwrap();
            let entry = &state.entries[&format!("{}::backdrop::{id}", srv.url)];
            assert_eq!(entry.expires_at - entry.inserted_at, Duration::from_secs(60));
        }
    }

    #[tokio::test]
    async fn backdrop_retries_after_a_failed_follow_up_without_caching_errors() {
        let attempts = AtomicUsize::new(0);
        let srv = serve(move |req| {
            if req.uri.query() == Some("type=S&start=0&count=15&items_only=1") {
                return axum::Json(json!({"photos":vec![json!({}); 15]})).into_response();
            }
            if attempts.fetch_add(1, Ordering::SeqCst) == 0 {
                return axum::http::StatusCode::SERVICE_UNAVAILABLE.into_response();
            }
            axum::Json(json!({"photos":[{"image":{"large":{
                "width": 1000, "height": 560, "url":"https://img/retry.jpg"
            }}}]})).into_response()
        }).await;
        let site = Douban::new();
        let lookup = || site.fetch_backdrop_url_with_base(&srv.url, "retry");
        let (first, concurrent) = tokio::join!(lookup(), lookup());
        assert!(first.unwrap_err().contains("503"));
        assert!(concurrent.unwrap_err().contains("503"));
        assert_eq!(lookup().await.unwrap().as_deref(), Some("https://img/retry.jpg"));
        assert_eq!(srv.hits.lock().unwrap().len(), 4);
    }

    #[tokio::test]
    async fn backdrop_falls_back_to_tv_and_uses_cache() {
        let srv = serve(|req| {
            let path = req.uri.path();
            if path == "/movie/36675942/photos" {
                axum::http::StatusCode::NOT_FOUND.into_response()
            } else if path == "/tv/36675942/photos" {
                axum::Json(serde_json::json!({
                    "photos": [{
                        "image": {
                            "raw": {
                                "url": "https://img2.doubanio.com/view/photo/raw/public/tv_still.jpg",
                                "width": 1600,
                                "height": 900
                            }
                        }
                    }]
                }))
                .into_response()
            } else {
                axum::http::StatusCode::INTERNAL_SERVER_ERROR.into_response()
            }
        })
        .await;

        let site = Douban::new();
        let first = site
            .fetch_backdrop_url_with_base(&srv.url, "36675942")
            .await
            .unwrap();
        assert_eq!(
            first.as_deref(),
            Some("https://img2.doubanio.com/view/photo/raw/public/tv_still.jpg")
        );
        assert_eq!(srv.hits.lock().unwrap().len(), 2);

        // 第二次命中 60 分钟缓存，不再发请求
        let second = site
            .fetch_backdrop_url_with_base(&srv.url, "36675942")
            .await
            .unwrap();
        assert_eq!(second, first);
        assert_eq!(srv.hits.lock().unwrap().len(), 2);
    }

    #[tokio::test]
    async fn ttl_cache_dedups_concurrent_requests_and_evicts_over_capacity() {
        let cache = Arc::new(TtlInflightCache::<String>::new(|_| Duration::from_secs(60), 2));
        let calls = Arc::new(AtomicUsize::new(0));

        let mut handles = Vec::new();
        for _ in 0..6 {
            let c = cache.clone();
            let n = calls.clone();
            handles.push(tokio::spawn(async move {
                c.get_or_fetch("k1".to_string(), || async move {
                    n.fetch_add(1, Ordering::SeqCst);
                    tokio::time::sleep(Duration::from_millis(40)).await;
                    Ok("v1".to_string())
                })
                .await
            }));
        }
        for h in handles {
            assert_eq!(h.await.unwrap().unwrap(), "v1");
        }
        assert_eq!(calls.load(Ordering::SeqCst), 1, "同键并发请求应合并为 1 次回源");

        let _ = cache.get_or_fetch("k2".to_string(), || async { Ok("v2".to_string()) }).await.unwrap();
        let _ = cache.get_or_fetch("k3".to_string(), || async { Ok("v3".to_string()) }).await.unwrap();
        assert_eq!(cache.state.lock().unwrap().entries.len(), 2);
        assert!(!cache.state.lock().unwrap().entries.contains_key("k1"));
    }

    #[test]
    /// ext 的 `q` 值扫描（`榜单` 等）
    fn q_value_scans_bare_keys() {
        assert_eq!(q_value("", "榜单"), None);
        assert_eq!(q_value("榜单=movie_top250", "榜单").as_deref(), Some("movie_top250"));
        assert_eq!(
            q_value(r#"{"q":"a=1&榜单=tv_global_best_weekly&b=2"}"#, "榜单").as_deref(),
            Some("tv_global_best_weekly")
        );
        assert_eq!(q_value(r#"{"tags":"动画"}"#, "tags").as_deref(), Some("动画"));
        assert_eq!(q_value("榜单=", "榜单"), None, "空值视作没给");
    }

    #[tokio::test]
    async fn clear_cache_evicts_list_entries_and_forces_refetch_without_touching_backdrops() {
        let hits = Arc::new(AtomicUsize::new(0));
        let hits_for_srv = hits.clone();
        let srv = serve(move |req| {
            let n = hits_for_srv.fetch_add(1, Ordering::SeqCst) + 1;
            if req.uri.path() == "/list" {
                axum::Json(json!({
                    "generation": n,
                    "subject_collection_items": [{
                        "id": format!("{n}"),
                        "title": format!("第{n}批"),
                        "pic": {"normal": "https://img9.doubanio.com/view/photo/s_ratio_poster/public/p1.jpg"}
                    }]
                }))
                .into_response()
            } else if req.uri.path() == "/movie/991001/photos" {
                axum::Json(json!({
                    "photos": [{
                        "image": {
                            "raw": {
                                "url": "https://img9.doubanio.com/view/photo/raw/public/still_keep.jpg",
                                "width": 1920,
                                "height": 1080
                            }
                        }
                    }]
                }))
                .into_response()
            } else {
                axum::http::StatusCode::NOT_FOUND.into_response()
            }
        })
        .await;

        let site = Douban::new();
        let list_url = format!("{}/list", srv.url);

        // 先填充列表缓存与剧照缓存
        let first = site.get_json_cached(&list_url).await.unwrap();
        let cached = site.get_json_cached(&list_url).await.unwrap();
        assert_eq!(first["generation"], cached["generation"]);
        let backdrop_first = site
            .fetch_backdrop_url_with_base(&srv.url, "991001")
            .await
            .unwrap();
        assert_eq!(
            backdrop_first.as_deref(),
            Some("https://img9.doubanio.com/view/photo/raw/public/still_keep.jpg")
        );
        let hits_before_clear = hits.load(Ordering::SeqCst);
        assert_eq!(hits_before_clear, 2);

        // 通过非 test 路径暴露的 clear_cache / commands::clear_douban_cache 清理列表缓存
        let cmd_res = crate::commands::clear_douban_cache().unwrap();
        assert_eq!(cmd_res["ok"], json!(true));

        // 列表缓存被清空，再次拉取必须回源拿到新数据
        let refetched = site.get_json_cached(&list_url).await.unwrap();
        assert_ne!(refetched["generation"], first["generation"]);
        assert_eq!(hits.load(Ordering::SeqCst), hits_before_clear + 1);

        // 剧照缓存不受影响，不再重复回源
        let backdrop_after = site
            .fetch_backdrop_url_with_base(&srv.url, "991001")
            .await
            .unwrap();
        assert_eq!(backdrop_after, backdrop_first);
        assert_eq!(hits.load(Ordering::SeqCst), hits_before_clear + 1);
    }

    // ── 真网络（CSP_LIVE=1 + --ignored）──
    #[tokio::test]
    #[ignore = "真网络：CSP_LIVE=1 cargo test --lib csp_live_douban -- --ignored --nocapture"]
    async fn csp_live_douban_home_and_all_categories() {
        assert_eq!(
            std::env::var("CSP_LIVE").ok().as_deref(),
            Some("1"),
            "★ 真网络用例：必须显式给 CSP_LIVE=1"
        );
        let s = Douban::new();
        let home = s.home("").await.expect("home 应成功");
        eprintln!(
            "[LIVE] home: 分类 {} 个，预取 {} 条（首={}）",
            home.categories.len(),
            home.items.len(),
            home.items.first().map(|i| i.title.clone()).unwrap_or_default()
        );
        assert_eq!(home.categories.len(), 12);
        let mut ok = 0;
        for c in &home.categories {
            match s.list(&c.id, 1, "").await {
                Ok(l) => {
                    ok += 1;
                    eprintln!("[LIVE] list({:>14} / {}): {} 条 首={}", c.id, c.name, l.items.len(), l.items[0].title);
                }
                Err(e) => eprintln!("[LIVE] list({}) 如实失败：{e}", c.id),
            }
        }
        eprintln!("[LIVE] 八分类通了 {ok}/8");
        assert!(ok >= 6, "★ 至少 6 个分类要能真取到数据（实测 8/8）");
    }
}
