// ═══════════════════════════════════════════════════════════════════════
//  真网络度量：搜「老舅」到底出多少条、按源分布（对标原版 75 条）
// ═══════════════════════════════════════════════════════════════════════
//
// 跑法（需要本机真实数据目录；默认 ignored）：
// ```text
// set SOURIN_LIVE_SEARCH=1 && cargo test --lib live_search_count --release -- --ignored --nocapture
// 可选：SOURIN_DATA_DIR=<数据目录>（默认 %APPDATA%\app.sourin.player）
//       SOURIN_KW=老舅
// ```
//
// 判据（打印给人看，不是断言）：
//   · 每个源各出多少条（用来判断"聚合扇出是否覆盖到足够多的源"）
//   · 聚合那一路（`tvbox_agg`）出了多少条、耗时多少
//   · 总数与"原版 75 条"的差距
#[cfg(test)]
mod live_search_probe {    #[tokio::test]
    #[ignore = "真网络：需要本机数据目录与已启用源"]
    async fn live_search_count() {
        if std::env::var("SOURIN_LIVE_SEARCH").ok().as_deref() != Some("1") {
            eprintln!("[LIVE] 未设置 SOURIN_LIVE_SEARCH=1 ⇒ 跳过");
            return;
        }
        let kw = std::env::var("SOURIN_KW").unwrap_or_else(|_| "老舅".to_string());
        let dir = std::env::var("SOURIN_DATA_DIR").unwrap_or_else(|_| {
            let base = std::env::var("APPDATA").unwrap_or_default();
            format!("{base}\\app.sourin.player")
        });
        let st = crate::state::AppState::bootstrap(std::path::PathBuf::from(&dir))
            .await
            .expect("bootstrap");
        let manifests = st.registry.manifests();
        eprintln!("[LIVE] 数据目录={dir} 源数={} 关键词={kw}", manifests.len());
        let t0 = std::time::Instant::now();
        let res = st.registry.search_all(&kw, 1).await;
        let elapsed = t0.elapsed();
        // ★ 逐个源直测（绕过聚合）：谁有结果、谁 0 条、谁报错 —— 这是"75 个源"的对标表
        if std::env::var("SOURIN_LIVE_EACH").ok().as_deref() == Some("1") {
            let mut ok = 0;
            let mut empty = 0;
            let mut err = 0;
            for m in &manifests {
                if m.id == "tvbox_agg" {
                    continue;
                }
                let Some(p) = st.registry.get(&m.id) else { continue };
                let id = crate::model::MediaId {
                    provider: m.id.clone(),
                    native: String::new(),
                };
                let _ = id;
                match p.search(&kw, 1).await {
                    Ok(page) if !page.items.is_empty() => {
                        ok += 1;
                        eprintln!("[EACH] {:<28} {:>3} 条", m.id, page.items.len());
                    }
                    Ok(_) => {
                        empty += 1;
                        eprintln!("[EACH] {:<28}   0 条", m.id);
                    }
                    Err(e) => {
                        err += 1;
                        eprintln!(
                            "[EACH] {:<28} 错：{}",
                            m.id,
                            format!("{e}").chars().take(70).collect::<String>()
                        );
                    }
                }
            }
            eprintln!("[EACH] ★ 汇总：有结果 {ok} / 空 {empty} / 错 {err}");
        }
        // ★ 聚合的候选子站数（判断"扇出到底覆盖了多少源"）
        let kids = crate::tvbox_aggregate::enabled_children(&st.registry, &st.data_dir);
        eprintln!("[LIVE] ★ 聚合候选子站数 = {}", kids.len());
        // ? UI ?"????"? `tvbox_agg_channels` ??????????????????????
        if let Ok(v) = crate::tvbox_aggregate::command_channels(&st) {
            let items = v.get("items").and_then(|x| x.as_array()).cloned().unwrap_or_default();
            let named = items
                .iter()
                .filter(|i| i.get("name").and_then(|n| n.as_str()).map(|s| !s.trim().is_empty()).unwrap_or(false))
                .count();
            eprintln!("[LIVE] ? ????{} ?????? {} ??", items.len(), named);
            for i in items.iter().take(5) {
                eprintln!(
                    "[LIVE]    {} | {}",
                    i.get("id").and_then(|x| x.as_str()).unwrap_or(""),
                    i.get("name").and_then(|x| x.as_str()).unwrap_or("")
                );
            }
        }
        let mut total = 0usize;
        let mut per_child: std::collections::BTreeMap<String, usize> =
            std::collections::BTreeMap::new();
        for (pid, name, page) in &res.results {
            let n = page.items.len();
            total += n;
            eprintln!("[LIVE]   {pid:<28} {n} 条（{name}）");
            for it in &page.items {
                let child = it
                    .id
                    .native
                    .split_once("::")
                    .map(|(c, _)| c.to_string())
                    .unwrap_or_else(|| it.id.provider.clone());
                *per_child.entry(child).or_insert(0) += 1;
            }
        }
        eprintln!(
            "[LIVE] ★ 按源分组：{} 个**有结果的源**（原版「全部」是 75 个源）",
            per_child.len()
        );
        for (c, n) in &per_child {
            eprintln!("[LIVE]     {c:<28} {n}");
        }
        // ? kind ??????"75 ??"???????????
        let mut kinds: std::collections::BTreeMap<String, usize> = std::collections::BTreeMap::new();
        for m in &manifests {
            *kinds.entry(m.kind.clone()).or_insert(0) += 1;
        }
        eprintln!("[LIVE] ? ??????{:?}", kinds);
        let fails = crate::tvbox_aggregate::last_fanout_failures();
        // 各 kind / 可搜索能力的源数（判断"75 个源"里本机到底有多少可搜索源）
        {
            let mut kinds: std::collections::BTreeMap<String, (usize, usize)> =
                std::collections::BTreeMap::new();
            for m in &manifests {
                let e = kinds.entry(m.kind.clone()).or_insert((0, 0));
                e.0 += 1;
                if m.capabilities.search {
                    e.1 += 1;
                }
            }
            eprintln!("[LIVE] ★ 各类型源数（总数, 声明可搜索）：{kinds:?}");
            // 启用/停用与 broken 原因（判断"75 个源"里被谁关掉的）
            let mut en = 0usize;
            let mut dis = 0usize;
            let mut dis_samples: Vec<String> = Vec::new();
            for m in &manifests {
                if m.enabled.unwrap_or(true) {
                    en += 1;
                } else {
                    dis += 1;
                    if dis_samples.len() < 12 {
                        dis_samples.push(format!(
                            "{}[{}]{}{}",
                            m.id,
                            m.kind,
                            if m.working { "" } else { " broken" },
                            m.broken_reason
                                .as_deref()
                                .map(|r| format!(":{r}"))
                                .unwrap_or_default()
                        ));
                    }
                }
            }
            eprintln!("[LIVE] ★ 启用 {en} / 停用 {dis}；停用样本：{dis_samples:?}");
            // 打印**导入的采集站**（非 csp-* 的 tvbox 源）id + ext 摘要（用于手工 curl 对照）
            let mut shown2 = 0;
            for m in &manifests {
                if m.kind != "tvbox" || m.id.starts_with("csp-") || shown2 >= 15 {
                    continue;
                }
                shown2 += 1;
                let ext = m
                    .config
                    .iter()
                    .find(|f| f.key == "ext" || f.key == "api")
                    .map(|f| {
                        format!(
                            "{}={:?}",
                            f.key,
                            f.default
                                .as_ref()
                                .map(|d| {
                                    d.as_str()
                                        .map(|s| s.to_string())
                                        .unwrap_or_else(|| d.to_string())
                                        .chars()
                                        .take(80)
                                        .collect::<String>()
                                })
                        )
                    })
                    .unwrap_or_default();
                eprintln!("[LIVE]   采集站 {} | name={} | {ext}", m.id, m.name);
            }
        }
        eprintln!("[LIVE] ★ 上一个扇出里失败/超时的子站：{} 个", fails.len());
        let mut by_reason: std::collections::BTreeMap<String, usize> =
            std::collections::BTreeMap::new();
        for (_c, why) in &fails {
            let key: String = why.chars().take(60).collect();
            *by_reason.entry(key).or_insert(0) += 1;
        }
        for (why, n) in by_reason {
            eprintln!("[LIVE]     {n:>3} 个：{why}");
        }
        for (pid, why) in &res.skipped {
            eprintln!("[LIVE]   {pid:<28} 跳过：{}", &why[..why.len().min(90)]);
        }
        eprintln!(
            "[LIVE] 合计 {total} 条 / {} 个源有结果 / {} 个源跳过 / 耗时 {:?}",
            res.results.len(),
            res.skipped.len(),
            elapsed
        );

        /*
         * ★ 2026-10-29（Owner："右侧没有区分线路、重复集数一大把"）：
         * 把前几个条目的**详情**也打出来 —— 看 episodes 的 flag 分布与 id 形态。
         */
        let mut seen = 0;
        for (_pid, _name, page) in &res.results {
            for it in page.items.iter() {
                if seen >= 3 {
                    break;
                }
                seen += 1;
                match st.registry.route(&it.id) {
                    Some(p) => match p.detail(&it.id).await {
                        Ok(d) => {
                            let mut by_flag: std::collections::BTreeMap<String, usize> =
                                std::collections::BTreeMap::new();
                            for e in &d.episodes {
                                *by_flag.entry(e.flag.clone()).or_insert(0) += 1;
                            }
                            eprintln!(
                                "[LIVE]   详情 {:?} provider={} 集数={} 线路分布={:?}",
                                d.title,
                                it.id.provider,
                                d.episodes.len(),
                                by_flag
                            );
                            if let Some(e) = d.episodes.first() {
                                let head: String = e.id.chars().take(70).collect();
                                eprintln!("[LIVE]     首集 id={head}");
                            }
                        }
                        Err(e) => eprintln!("[LIVE]     detail 失败：{e}"),
                    },
                    None => eprintln!("[LIVE]     route 失败：{}", it.id.provider),
                }
            }
        }
        /*
         * ★ 2026-10-29（Owner："夸克的还是不能播放"）：
         * 从搜索结果里找**把分享页当剧集**的条目，直接把 resolve 那一步跑出来。
         * 只看前 12 个子站（每个子站取第一条），避免把 218 个详情全打一遍。
         */
        if std::env::var("SOURIN_LIVE_SHARE").ok().as_deref() == Some("1") {
            let mut tried_children: std::collections::BTreeSet<String> = std::collections::BTreeSet::new();
            let mut found_any = false;
            'outer: for (_pid, _name, page) in &res.results {
                for it in page.items.iter() {
                    let child = it
                        .id
                        .native
                        .split_once("::")
                        .map(|(c, _)| c.to_string())
                        .unwrap_or_else(|| it.id.provider.clone());
                    if tried_children.contains(&child) || tried_children.len() >= 12 {
                        continue;
                    }
                    tried_children.insert(child.clone());
                    let Some(p) = st.registry.route(&it.id) else { continue };
                    let Ok(d) = p.detail(&it.id).await else { continue };
                    for e in &d.episodes {
                        let probe = e.id.clone();
                        let href = if probe.contains("pan.quark.cn/s/") {
                            probe.split("pan.quark.cn/s/").nth(1).map(|s| s.split(|c: char| !c.is_ascii_alphanumeric()).next().unwrap_or("").to_string())
                        } else if probe.contains("drive.uc.cn/s/") {
                            probe.split("drive.uc.cn/s/").nth(1).map(|s| s.split(|c: char| !c.is_ascii_alphanumeric()).next().unwrap_or("").to_string())
                        } else {
                            None
                        };
                        if let Some(sid) = href.filter(|s| !s.is_empty()) {
                            found_any = true;
                            eprintln!("[LIVE] 分享页条目：child={child} 集={:?} share_id={sid}", e.title);
                            let (kind, drive) = if probe.contains("pan.quark.cn") {
                                (crate::pan::PanKind::Quark, crate::csp::pan_drive::PanDrive::with_spec("PanQuark", crate::csp::pan_drive::quark_spec()))
                            } else {
                                (crate::pan::PanKind::Uc, crate::csp::pan_drive::PanDrive::with_spec("PanUC", crate::csp::pan_drive::uc_spec()))
                            };
                            match drive.resolve_share_play(&sid, "").await {
                                Ok(p) => {
                                    eprintln!(
                                        "[LIVE]   ⇒ 解析成功 kind={:?} 直链={}",
                                        kind,
                                        p.url.chars().take(90).collect::<String>()
                                    );
                                    /*
                                     * ★ 关键分界：**拿到地址** ≠ **地址能播**。
                                     * 逐层加请求头，看哪一层才让 CDN 放行（mpv 能不能播就看这个）：
                                     *   ① 裸 GET（Range 0-1）   ② +UA   ③ +UA+Cookie(含 __puus)
                                     */
                                    if let Ok(c) = reqwest::Client::builder()
                                        .no_proxy()
                                        .timeout(std::time::Duration::from_secs(20))
                                        .build()
                                    {
                                        for mode in 0..3 {
                                            let mut rb = c
                                                .get(&p.url)
                                                .header("Range", "bytes=0-1")
                                                .header("Accept", "*/*");
                                            if mode >= 1 {
                                                rb = rb.header("User-Agent", "Mozilla/5.0");
                                            }
                                            if mode >= 2 {
                                                for (k, v) in &p.headers {
                                                    rb = rb.header(k, v);
                                                }
                                            }
                                            match rb.send().await {
                                                Ok(r) => {
                                                    let ct = r
                                                        .headers()
                                                        .get("content-type")
                                                        .and_then(|v| v.to_str().ok())
                                                        .unwrap_or("-")
                                                        .to_string();
                                                    let body = r.text().await.unwrap_or_default();
                                                    eprintln!(
                                                        "[LIVE]     GET mode={mode} status={} ct={ct} body={}",
                                                        if body.is_empty() { "-".to_string() } else { body.chars().take(120).collect::<String>() },
                                                        ""
                                                    );
                                                }
                                                Err(e) => {
                                                    eprintln!("[LIVE]     GET mode={mode} 失败：{e}")
                                                }
                                            }
                                        }
                                    }
                                }
                                Err(err) => eprintln!("[LIVE]   ⇒ 解析失败 kind={:?}：{err}", kind),
                            }
                            if tried_children.len() >= 3 {
                                break 'outer;
                            }
                        }
                    }
                }
            }
            if !found_any {
                eprintln!("[LIVE] 前 12 个子站里没有发现把分享页当剧集的条目");
            }
        }
        /*
         * ★★★ 2026-10-29：**端到端复现 Owner 的"夸克不能播放"**
         * ```text
         * 走真实链路：聚合搜索结果 → detail → 取那条"网盘分享页" → registry.resolve
         *   （= TvboxAggregate::resolve 剥 <child>:: 前缀 → CspProvider::resolve → 分享页兜底）
         * 再用返回的 headers 真发一次 Range GET：
         *   200 + video ⇒ 这条路真能播；403 XML ⇒ Cookie 丢了（前缀/头传递又断了）
         * ```
         */
        if std::env::var("SOURIN_LIVE_PLAY").ok().as_deref() == Some("1") {
            let mut done = false;
            'play: for (_pid, _name, page) in &res.results {
                for it in page.items.iter() {
                    if done {
                        break 'play;
                    }
                    let Some(p) = st.registry.route(&it.id) else { continue };
                    let Ok(d) = p.detail(&it.id).await else { continue };
                    for e in &d.episodes {
                        if !e.id.contains("pan.quark.cn/s/") && !e.id.contains("drive.uc.cn/s/") {
                            continue;
                        }
                        eprintln!("[PLAY] 命中分享页：{:?} 集={:?}", d.title, e.title);
                        let req = crate::model::PlayRequest {
                            source_code: None,
                            episode_id: Some(e.id.clone()),
                            quality: None,
                            flag: Some(e.flag.clone()),
                            episode_title: Some(e.title.clone()),
                            episode_order: Some(e.order),
                            ..Default::default()
                        };
                        match p.resolve(&it.id, &req).await {
                            Ok(list) => {
                                for c in &list {
                                    eprintln!(
                                        "[PLAY] 候选 url={} header_keys={:?}",
                                        c.url.chars().take(70).collect::<String>(),
                                        c.headers.iter().map(|(k, _)| k).collect::<Vec<_>>()
                                    );
                                    if let Ok(cl) = reqwest::Client::builder().no_proxy().build() {
                                        let mut rb = cl.get(&c.url).header("Range", "bytes=0-1");
                                        for (k, v) in &c.headers {
                                            rb = rb.header(k, v);
                                        }
                                        match rb.send().await {
                                            Ok(r) => eprintln!(
                                                "[PLAY] 直链 GET status={} ct={}",
                                                r.status(),
                                                r.headers()
                                                    .get("content-type")
                                                    .and_then(|v| v.to_str().ok())
                                                    .unwrap_or("-")
                                            ),
                                            Err(err) => eprintln!("[PLAY] 直链 GET 失败：{err}"),
                                        }
                                    }
                                }
                            }
                            Err(err) => eprintln!("[PLAY] resolve 失败：{err}"),
                        }
                        done = true;
                    }
                }
            }
            if !done {
                eprintln!("[PLAY] 搜索结果里没找到分享页条目（换关键词再试）");
            }
        }
    }
}

// ???????????????????????????????????????????????????????????????????????
//  ?????**????**????????????????? ext ??
// ???????????????????????????????????????????????????????????????????????
//
// ???
// ```text
// set SOURIN_LIVE_IMPORT=1 && cargo test --lib live_reimport_subscription --release -- --ignored --nocapture
// ???SOURIN_SUB=<?? JSON ??>??? <repo>/.probe/ref-subscription.json?
//       SOURIN_DATA_DIR=<????>??? %APPDATA%\app.sourin.player?
// ```
//
// ???????`2026-10-29-ext-sources-dropped-on-probe-failure` ???"????? ext"?
// ?**??????????????** ?? ? 5 ? App ??? builtin ? ext ???
// ???????????????**????**???????imported/skipped/probeFailed??
#[cfg(test)]
mod live_reimport {
    #[tokio::test]
    #[ignore = "??? + ?????????"]
    async fn live_reimport_subscription() {
        if std::env::var("SOURIN_LIVE_IMPORT").ok().as_deref() != Some("1") {
            eprintln!("[IMPORT] ??? SOURIN_LIVE_IMPORT=1 ? ??");
            return;
        }
        let dir = std::env::var("SOURIN_DATA_DIR").unwrap_or_else(|_| {
            let base = std::env::var("APPDATA").unwrap_or_default();
            format!("{base}\\app.sourin.player")
        });
        let sub = std::env::var("SOURIN_SUB").unwrap_or_else(|_| {
            format!("{}/../../.probe/ref-subscription.json", env!("CARGO_MANIFEST_DIR"))
        });
        let text = std::fs::read_to_string(&sub).expect("?????");
        eprintln!("[IMPORT] ????={dir} ??={sub} ??={}", text.len());
        let st = crate::state::AppState::bootstrap(std::path::PathBuf::from(&dir))
            .await
            .expect("bootstrap");
        match crate::tvbox::import_tvbox_config(&st, &text).await {
            Ok(rep) => {
                let imported = rep.get("imported").and_then(|v| v.as_array()).map(|a| a.len()).unwrap_or(0);
                let skipped = rep.get("skipped").and_then(|v| v.as_array()).map(|a| a.len()).unwrap_or(0);
                let lives = rep.get("liveImported").and_then(|v| v.as_array()).map(|a| a.len()).unwrap_or(0);
                eprintln!("[IMPORT] ???imported={imported} liveImported={lives} skipped={skipped}");
                if let Some(arr) = rep.get("skipped").and_then(|v| v.as_array()) {
                    for s in arr.iter().take(12) {
                        eprintln!(
                            "[IMPORT]   skipped: {} | {}",
                            s.get("name").and_then(|v| v.as_str()).unwrap_or("?"),
                            s.get("reason").and_then(|v| v.as_str()).unwrap_or("?").chars().take(80).collect::<String>()
                        );
                    }
                }
                if let Some(arr) = rep.get("imported").and_then(|v| v.as_array()) {
                    for s in arr.iter().take(6) {
                        eprintln!(
                            "[IMPORT]   imported: {} | probeFailed={} extLen={}",
                            s.get("name").and_then(|v| v.as_str()).unwrap_or("?"),
                            s.get("probeFailed").map(|v| v.to_string()).unwrap_or_else(|| "-".into()),
                            s.get("extLen").map(|v| v.to_string()).unwrap_or_else(|| "-".into())
                        );
                    }
                }
            }
            Err(e) => eprintln!("[IMPORT] ?????{e}"),
        }
    }
}


// ???????????????????????????????????????????????????????????????????????
//  ????????????????????Owner ?????????????
// ???????????????????????????????????????????????????????????????????????
// ???SOURIN_LIVE_SOLO=1 cargo test --lib live_set_solo --release -- --ignored --nocapture
#[cfg(test)]
mod live_solo {
    #[tokio::test]
    #[ignore = "?????????"]
    async fn live_set_solo() {
        if std::env::var("SOURIN_LIVE_SOLO").ok().as_deref() != Some("1") {
            eprintln!("[SOLO] ??? SOURIN_LIVE_SOLO=1 ? ??");
            return;
        }
        let dir = std::env::var("SOURIN_DATA_DIR").unwrap_or_else(|_| {
            let base = std::env::var("APPDATA").unwrap_or_default();
            format!("{base}\\app.sourin.player")
        });
        let st = crate::state::AppState::bootstrap(std::path::PathBuf::from(&dir))
            .await
            .expect("bootstrap");
        let before = st.registry.manifests().len();
        let args = serde_json::json!({ "solo": true });
        match crate::tvbox_aggregate::command_set(&st, &args) {
            Ok(v) => {
                eprintln!("[SOLO] ???? solo={:?} ??? {before} ?", v.get("solo"));
                // ??????list_providers ?????
                match crate::commands::list_providers(&st) {
                    Ok(list) => {
                        eprintln!("[SOLO] list_providers ?? {} ??{:?}", list.len(),
                            list.iter().map(|m| m.id.clone()).collect::<Vec<_>>());
                        assert_eq!(list.len(), 1, "?? solo ???????????");
                        assert_eq!(list[0].id, crate::tvbox_aggregate::AGGREGATE_ID);
                    }
                    Err(e) => eprintln!("[SOLO] list_providers ???{e}"),
                }
                // ???????????
                let kids = crate::tvbox_aggregate::enabled_children(&st.registry, &st.data_dir).len();
                eprintln!("[SOLO] ???????? {kids} ??solo ??????");
                assert!(kids > 10, "?? solo ??????????????????");
            }
            Err(e) => eprintln!("[SOLO] ?????{e}"),
        }
    }
}

#[cfg(test)]
mod live_full_vod_audit {
    use std::sync::Arc;
    use std::time::Duration;

    const VOD_KEYWORDS: &[&str] = &[
        // 国产剧 / 古装 / 悬疑 (8)
        "庆余年",
        "狂飙",
        "漫长的季节",
        "唐朝诡事录",
        "繁花",
        "白夜追凶",
        "甄嬛传",
        "藏海花",
        // 电影：新片 / 经典 / 动作 / 科幻 (8)
        "流浪地球",
        "周处除三害",
        "飞驰人生2",
        "让子弹飞",
        "星际穿越",
        "抓娃娃",
        "默杀",
        "肖申克的救赎",
        // 动漫 / 番剧 (6)
        "凡人修仙传",
        "哪吒之魔童降世",
        "仙逆",
        "斗破苍穹",
        "葬送的芙莉莲",
        "间谍过家家",
        // 综艺 / 纪录片 (2)
        "舌尖上的中国",
        "歌手",
    ];

    const SHORT_KEYWORDS: &[&str] = &["总裁", "赘婿", "闪婚", "神医", "重生", "庆余年"];
    const AUDIO_KEYWORDS: &[&str] = &["周杰伦", "凡人修仙传", "斗破苍穹", "戏曲", "相声", "庆余年"];

    fn is_short_class(cls: &str) -> bool {
        matches!(
            cls,
            "Guoguo"
                | "ShortHaokan"
                | "ShortHema"
                | "ShortQimao"
                | "ShortWeiguan"
                | "ShortXingya"
        )
    }

    fn is_audio_or_vertical_class(cls: &str) -> bool {
        matches!(
            cls,
            "AppLY"
                | "Djuu"
                | "QingtingFM"
                | "Kuwo"
                | "TingHai"
                | "Yuetingba"
                | "TingBokan"
                | "TingJinxia"
                | "TingShijie"
                | "FirstAid"
                | "Douban"
                | "XBPQ"
        )
    }

    fn is_sports_or_live_class(cls: &str, kind: &str) -> bool {
        kind == "m3u_live"
            || matches!(
                cls,
                "ALLLive" | "Sports88" | "SportsFeiqiu" | "SportsGuazi" | "SportsKafei"
            )
    }

    fn is_fatal_network_or_auth_err(msg: &str) -> bool {
        let low = msg.to_ascii_lowercase();
        if low.contains("parse:") || msg.contains("反序列化") || msg.contains("不是合法 JSON") {
            return false;
        }
        low.contains("timed out")
            || low.contains("timeout")
            || low.contains("dns error")
            || low.contains("failed to lookup")
            || low.contains("connection refused")
            || low.contains("connection reset")
            || low.contains("error sending request")
            || low.contains("tls")
            || low.contains("certificate")
            || low.contains("unauthorized")
            || low.contains("http 403")
            || low.contains("http 404")
            || low.contains("http 50")
            || low.contains("http 52")
            || msg.contains("人机验证")
            || msg.contains("网页验证")
            || msg.contains("未登录")
            || msg.contains("需要登录")
            || msg.contains("还没有填")
            || msg.contains("尚未配置")
            || msg.contains("缺少")
            || msg.contains("全部失败")
            || msg.contains("超时")
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 16)]
    #[ignore = "真网络全源多影片 search -> detail -> resolve 巡检"]
    async fn live_full_popular_vod_audit() {
        if std::env::var("SOURIN_LIVE_AUDIT").ok().as_deref() != Some("1") {
            eprintln!("[AUDIT] 未设置 SOURIN_LIVE_AUDIT=1 ⇒ 跳过");
            return;
        }
        let dir = std::env::var("SOURIN_DATA_DIR").expect("必须显式指定隔离 SOURIN_DATA_DIR");
        assert!(
            dir.contains(".workspace"),
            "安全红线：SOURIN_DATA_DIR 必须位于 .workspace 隔离目录内，当前={dir}"
        );
        assert!(
            !dir.contains("/acceptance/"),
            "安全红线：严禁直接读写 acceptance 原目录，当前={dir}"
        );

        let filter = std::env::var("SOURIN_AUDIT_FILTER").ok().unwrap_or_default();
        let out_path = std::env::var("SOURIN_AUDIT_OUT").ok();

        let st = crate::state::AppState::bootstrap(std::path::PathBuf::from(&dir))
            .await
            .expect("bootstrap");

        let manifests = st.registry.manifests();
        eprintln!(
            "[AUDIT] 隔离目录={dir} 注册源总数={} filter={filter:?}",
            manifests.len()
        );

        let sem = Arc::new(tokio::sync::Semaphore::new(28));
        let mut tasks = Vec::new();
        let mut seen_csp_classes = std::collections::BTreeSet::new();

        for m in manifests {
            if m.id == crate::tvbox_aggregate::AGGREGATE_ID {
                continue;
            }
            let Some(p) = st.registry.get(&m.id) else {
                continue;
            };
            let cls = p.csp_class().unwrap_or("").to_string();
            if !cls.is_empty() {
                seen_csp_classes.insert(cls.clone());
            }
            if !filter.is_empty()
                && !m.id.contains(&filter)
                && !m.name.contains(&filter)
                && !cls.contains(&filter)
                && !m.kind.contains(&filter)
            {
                continue;
            }

            let sem_cl = sem.clone();
            tasks.push(tokio::spawn(async move {
                let _permit = sem_cl.acquire_owned().await.unwrap();
                let op_timeout = Duration::from_secs(9);
                let source_deadline = tokio::time::Instant::now() + Duration::from_secs(70);

                // 1. home / categories / list / live_channels 探测
                let mut home_summary;
                let mut seed_items: Vec<(String, crate::model::MediaItem)> = Vec::new();

                if is_sports_or_live_class(&cls, &m.kind) && m.capabilities.live && !m.capabilities.vod {
                    match tokio::time::timeout(op_timeout, p.live_channels()).await {
                        Ok(Ok(chs)) => {
                            home_summary = format!("live_channels_ok:{}", chs.len());
                            if let Some(first) = chs.first() {
                                let mid = crate::model::MediaId {
                                    provider: m.id.clone(),
                                    native: first.id.clone(),
                                };
                                let live_res = match tokio::time::timeout(
                                    op_timeout,
                                    p.resolve(&mid, &crate::model::PlayRequest::default()),
                                )
                                .await
                                {
                                    Ok(Ok(cs)) if !cs.is_empty() => {
                                        cs[0].url.chars().take(60).collect::<String>()
                                    }
                                    Ok(Ok(_)) => "empty".to_string(),
                                    Ok(Err(e)) => format!("err:{e}"),
                                    Err(_) => "timeout".to_string(),
                                };
                                home_summary.push_str(&format!(
                                    " sample={} resolve={}",
                                    first.name, live_res
                                ));
                            }
                        }
                        Ok(Err(e)) => home_summary = format!("live_channels_err:{e}"),
                        Err(_) => home_summary = "live_channels_timeout".to_string(),
                    }
                } else {
                    match tokio::time::timeout(op_timeout, p.home()).await {
                        Ok(Ok(secs)) => {
                            let mut item_cnt = 0usize;
                            let mut first_cat = None;
                            for s in &secs {
                                item_cnt += s.items.len();
                                for it in s.items.iter().take(2) {
                                    if seed_items.len() < 3 {
                                        seed_items.push((format!("home:{}", s.title), it.clone()));
                                    }
                                }
                                if first_cat.is_none() {
                                    if let crate::model::SectionSource::Category { category_id } = &s.source {
                                        if !category_id.is_empty() && category_id != "__emby_setup__" {
                                            first_cat = Some(category_id.clone());
                                        }
                                    }
                                }
                            }
                            home_summary = format!("home_ok:secs={},items={}", secs.len(), item_cnt);
                            if seed_items.is_empty() {
                                if first_cat.is_none() {
                                    if let Ok(Ok(cats)) = tokio::time::timeout(op_timeout, p.categories()).await {
                                        home_summary.push_str(&format!(",cats={}", cats.len()));
                                        if let Some(c) = cats.first() {
                                            first_cat = Some(c.id.clone());
                                        }
                                    }
                                }
                                if let Some(cid) = first_cat {
                                    let req = crate::provider::ListRequest {
                                        category_id: cid.clone(),
                                        page: 1,
                                        filters: Default::default(),
                                    };
                                    match tokio::time::timeout(op_timeout, p.list(req)).await {
                                        Ok(Ok(pg)) => {
                                            home_summary.push_str(&format!(",list({cid})={}", pg.items.len()));
                                            for it in pg.items.into_iter().take(3) {
                                                seed_items.push((format!("list:{cid}"), it));
                                            }
                                        }
                                        Ok(Err(e)) => {
                                            home_summary.push_str(&format!(",list_err({cid})={e}"));
                                        }
                                        Err(_) => {
                                            home_summary.push_str(&format!(",list_timeout({cid})"));
                                        }
                                    }
                                }
                            }
                        }
                        Ok(Err(e)) => home_summary = format!("home_err:{e}"),
                        Err(_) => home_summary = "home_timeout".to_string(),
                    }
                }

                // 2. 搜索测试（按类别选词表）
                let kws: &[&str] = if !m.capabilities.search {
                    &[]
                } else if is_short_class(&cls) {
                    SHORT_KEYWORDS
                } else if is_audio_or_vertical_class(&cls) {
                    AUDIO_KEYWORDS
                } else if is_sports_or_live_class(&cls, &m.kind) {
                    &["足球", "篮球"]
                } else {
                    VOD_KEYWORDS
                };

                let mut search_hits = 0usize;
                let mut search_zeros = 0usize;
                let mut search_errs = 0usize;
                let mut total_hit_items = 0usize;
                let mut kw_details: Vec<serde_json::Value> = Vec::new();
                let mut sample_pool: Vec<(String, crate::model::MediaItem)> = Vec::new();
                let mut consecutive_fatal_err = 0usize;
                let home_also_failed = home_summary.contains("_err:") || home_summary.contains("_timeout");

                for chunk in kws.chunks(4) {
                    if tokio::time::Instant::now() >= source_deadline {
                        break;
                    }
                    let mut chunk_handles = Vec::with_capacity(chunk.len());
                    for &kw in chunk {
                        let p_cl = p.clone();
                        chunk_handles.push(tokio::spawn(async move {
                            (kw, tokio::time::timeout(op_timeout, p_cl.search(kw, 1)).await)
                        }));
                    }
                    for h in chunk_handles {
                        let Ok((kw, res)) = h.await else { continue };
                        match res {
                            Ok(Ok(pg)) => {
                                consecutive_fatal_err = 0;
                                let cnt = pg.items.len();
                                if cnt > 0 {
                                    search_hits += 1;
                                    total_hit_items += cnt;
                                    if sample_pool.len() < 5 {
                                        if let Some(first) = pg.items.first() {
                                            if !sample_pool.iter().any(|(_, x)| x.id.native == first.id.native) {
                                                sample_pool.push((format!("kw:{kw}"), first.clone()));
                                            }
                                        }
                                    }
                                    kw_details.push(serde_json::json!({
                                        "kw": kw,
                                        "status": "hit",
                                        "count": cnt,
                                        "first_title": pg.items.first().map(|x| x.title.clone()).unwrap_or_default(),
                                        "first_id": pg.items.first().map(|x| x.id.native.clone()).unwrap_or_default(),
                                    }));
                                } else {
                                    search_zeros += 1;
                                    kw_details.push(serde_json::json!({
                                        "kw": kw,
                                        "status": "zero",
                                        "count": 0,
                                    }));
                                }
                            }
                            Ok(Err(e)) => {
                                search_errs += 1;
                                let emsg = e.to_string();
                                if is_fatal_network_or_auth_err(&emsg) {
                                    consecutive_fatal_err += 1;
                                } else {
                                    consecutive_fatal_err = 0;
                                }
                                kw_details.push(serde_json::json!({
                                    "kw": kw,
                                    "status": "err",
                                    "error": emsg,
                                }));
                            }
                            Err(_) => {
                                search_errs += 1;
                                consecutive_fatal_err += 1;
                                kw_details.push(serde_json::json!({
                                    "kw": kw,
                                    "status": "timeout",
                                    "error": "search 9s timeout",
                                }));
                            }
                        }
                    }

                    // 熔断死域名：前 4 个词 + home 全部网络死链/鉴权失败且无一次成功或 parse 错
                    if search_hits == 0
                        && search_zeros == 0
                        && consecutive_fatal_err >= 4
                        && (home_also_failed || seed_items.is_empty())
                    {
                        break;
                    }
                }

                // 合并抽样池：优先测搜索命中的多部影片，不足则用 home/list 条目补齐
                for s in seed_items {
                    if sample_pool.len() >= 5 {
                        break;
                    }
                    if !sample_pool.iter().any(|(_, x)| x.id.native == s.1.id.native) {
                        sample_pool.push(s);
                    }
                }

                // 3. 对最多 4 部代表性条目执行 detail -> resolve 全链路验证
                let mut detail_ok = 0usize;
                let mut detail_err = 0usize;
                let mut resolve_ok = 0usize;
                let mut resolve_err = 0usize;
                let mut chain_samples: Vec<serde_json::Value> = Vec::new();

                for (from_tag, item) in sample_pool.into_iter().take(4) {
                    if tokio::time::Instant::now() >= source_deadline {
                        break;
                    }
                    match tokio::time::timeout(op_timeout, p.detail(&item.id)).await {
                        Ok(Ok(d)) => {
                            if d.episodes.is_empty() {
                                detail_err += 1;
                                chain_samples.push(serde_json::json!({
                                    "from": from_tag,
                                    "item_id": item.id.native,
                                    "title": d.title,
                                    "detail": "empty_episodes",
                                }));
                                continue;
                            }
                            detail_ok += 1;
                            let mut flags: Vec<String> = Vec::new();
                            for ep in &d.episodes {
                                if !flags.contains(&ep.flag) && flags.len() < 6 {
                                    flags.push(ep.flag.clone());
                                }
                            }

                            // 选最多 2 集测 resolve（首集 + 若有不同线路或第 2 集则再测一集）
                            let mut eps_to_test = vec![d.episodes[0].clone()];
                            if let Some(alt) = d
                                .episodes
                                .iter()
                                .skip(1)
                                .find(|e| e.flag != d.episodes[0].flag)
                                .or_else(|| d.episodes.get(1))
                            {
                                eps_to_test.push(alt.clone());
                            }

                            let mut ep_results = Vec::new();
                            for ep in eps_to_test {
                                let req = crate::model::PlayRequest {
                                    source_code: if ep.flag.is_empty() {
                                        None
                                    } else {
                                        Some(ep.flag.clone())
                                    },
                                    episode_id: Some(ep.id.clone()),
                                    quality: None,
                                    flag: Some(ep.flag.clone()),
                                    episode_title: Some(ep.title.clone()),
                                    episode_order: Some(ep.order),
                                    ..Default::default()
                                };
                                match tokio::time::timeout(op_timeout, p.resolve(&item.id, &req)).await {
                                    Ok(Ok(cands)) if !cands.is_empty() => {
                                        resolve_ok += 1;
                                        let c0 = &cands[0];
                                        ep_results.push(serde_json::json!({
                                            "ep_title": ep.title,
                                            "ep_flag": ep.flag,
                                            "ep_id": ep.id.chars().take(120).collect::<String>(),
                                            "resolve": "ok",
                                            "cand_count": cands.len(),
                                            "url": c0.url.chars().take(160).collect::<String>(),
                                            "kind": format!("{:?}", c0.kind),
                                            "quality": c0.quality.clone(),
                                            "label": c0.label.clone(),
                                            "headers": c0.headers.iter().map(|(k, _)| k.clone()).collect::<Vec<_>>(),
                                        }));
                                    }
                                    Ok(Ok(_)) => {
                                        resolve_err += 1;
                                        ep_results.push(serde_json::json!({
                                            "ep_title": ep.title,
                                            "ep_flag": ep.flag,
                                            "ep_id": ep.id.chars().take(120).collect::<String>(),
                                            "resolve": "empty_candidates",
                                        }));
                                    }
                                    Ok(Err(e)) => {
                                        resolve_err += 1;
                                        ep_results.push(serde_json::json!({
                                            "ep_title": ep.title,
                                            "ep_flag": ep.flag,
                                            "ep_id": ep.id.chars().take(120).collect::<String>(),
                                            "resolve": "err",
                                            "error": e.to_string(),
                                        }));
                                    }
                                    Err(_) => {
                                        resolve_err += 1;
                                        ep_results.push(serde_json::json!({
                                            "ep_title": ep.title,
                                            "ep_flag": ep.flag,
                                            "ep_id": ep.id.chars().take(120).collect::<String>(),
                                            "resolve": "timeout",
                                        }));
                                    }
                                }
                            }

                            chain_samples.push(serde_json::json!({
                                "from": from_tag,
                                "item_id": item.id.native,
                                "title": d.title,
                                "ep_count": d.episodes.len(),
                                "flags": flags,
                                "resolves": ep_results,
                            }));
                        }
                        Ok(Err(e)) => {
                            detail_err += 1;
                            chain_samples.push(serde_json::json!({
                                "from": from_tag,
                                "item_id": item.id.native,
                                "title": item.title,
                                "detail": "err",
                                "error": e.to_string(),
                            }));
                        }
                        Err(_) => {
                            detail_err += 1;
                            chain_samples.push(serde_json::json!({
                                "from": from_tag,
                                "item_id": item.id.native,
                                "title": item.title,
                                "detail": "timeout",
                            }));
                        }
                    }
                }

                eprintln!(
                    "[AUDIT] {:<28} cls={:<14} name={:<18} | home={} | kw(hit={}/zero={}/err={},items={}) | detail(ok={}/err={}) | resolve(ok={}/err={})",
                    m.id,
                    if cls.is_empty() { &m.kind } else { &cls },
                    m.name,
                    home_summary.chars().take(48).collect::<String>(),
                    search_hits,
                    search_zeros,
                    search_errs,
                    total_hit_items,
                    detail_ok,
                    detail_err,
                    resolve_ok,
                    resolve_err
                );

                serde_json::json!({
                    "id": m.id,
                    "name": m.name,
                    "kind": m.kind,
                    "csp_class": cls,
                    "enabled": m.enabled,
                    "capabilities_search": m.capabilities.search,
                    "capabilities_vod": m.capabilities.vod,
                    "capabilities_live": m.capabilities.live,
                    "home_summary": home_summary,
                    "search_hits": search_hits,
                    "search_zeros": search_zeros,
                    "search_errs": search_errs,
                    "total_hit_items": total_hit_items,
                    "detail_ok": detail_ok,
                    "detail_err": detail_err,
                    "resolve_ok": resolve_ok,
                    "resolve_err": resolve_err,
                    "kw_details": kw_details,
                    "chain_samples": chain_samples,
                })
            }));
        }

        let mut reports = Vec::new();
        for t in tasks {
            if let Ok(v) = t.await {
                reports.push(v);
            }
        }

        // 4. 核对未在 registry 实例中出现的 needs_ext 已注册 CspSite 类
        let mut unmounted_classes = Vec::new();
        for class in crate::csp::implemented_classes() {
            if seen_csp_classes.contains(class) {
                continue;
            }
            if !filter.is_empty() && !class.contains(&filter) {
                continue;
            }
            let api = format!("csp_{class}");
            if let Some(site) = crate::csp::route(&api) {
                let needs = site.needs_ext();
                let probe = match site.home("").await {
                    Ok(h) => format!("home_ok:cats={},items={}", h.categories.len(), h.items.len()),
                    Err(e) => format!("home_err:{e}"),
                };
                let search_probe = if site.supports_search() {
                    match site.search("庆余年", 1, "").await {
                        Ok(l) => format!("search_ok:{}", l.items.len()),
                        Err(e) => format!("search_err:{e}"),
                    }
                } else {
                    "search_unsupported".to_string()
                };
                eprintln!(
                    "[AUDIT-UNMOUNTED] class={class:<14} needs_ext={needs} | {probe} | {search_probe}"
                );
                unmounted_classes.push(serde_json::json!({
                    "class": class,
                    "needs_ext": needs,
                    "home_probe": probe,
                    "search_probe": search_probe,
                }));
            }
        }

        if let Some(path) = out_path {
            let full = serde_json::json!({
                "vod_keywords": VOD_KEYWORDS,
                "short_keywords": SHORT_KEYWORDS,
                "audio_keywords": AUDIO_KEYWORDS,
                "mounted_count": reports.len(),
                "unmounted_count": unmounted_classes.len(),
                "mounted": reports,
                "unmounted": unmounted_classes,
            });
            std::fs::write(&path, serde_json::to_string_pretty(&full).unwrap())
                .expect("写入巡检报告失败");
            eprintln!("[AUDIT] 详细报告已写入 {path}");
        }
    }
}
