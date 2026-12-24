use super::{build_site_provider, collect_sites, parse_loose_json, ProbeOk, SiteJob};
fn cfg_with(sites: &str) -> serde_json::Value {
    parse_loose_json(&format!("{{\"sites\":[{sites}]}}")).expect("测试配置必须是合法 JSON")
}

// ── ① 已实现的类：进 jobs ──────────────────────────────────────────────
#[test]
fn implemented_csp_goes_into_jobs_not_skipped() {
    let cfg = cfg_with(
        r#"{"key":"bili1","name":"目录合集","type":3,"api":"csp_AppRJ",
            "ext":{"json":"https://x/cover.png","cookie":"http://127.0.0.1:9978/file/c.txt"}}"#,
    );
    let (jobs, skipped, _) = collect_sites(&cfg, "");

    assert_eq!(
        jobs.len(),
        1,
        "csp_AppRJ 必须进 jobs，实际 skipped={skipped:?}"
    );
    let j = &jobs[0];
    assert_eq!(j.csp.as_deref(), Some("AppRJ"), "必须标出 csp 类名");
    assert_eq!(
        j.api, "csp_AppRJ",
        "★ api 必须保持原样（不能被当成相对 URL 补全）"
    );
    assert_eq!(j.kind, Some(3));
    assert!(
        skipped.is_empty(),
        "★ 已实现的类绝不能出现在 skipped 里（那是「假装不支持」）"
    );
    // ext 原样透传：对象里的每个键都在，且仍是合法 JSON
    let ext = parse_loose_json(&j.ext).expect("ext 归一后必须仍是 JSON");
    assert_eq!(ext["cookie"], "http://127.0.0.1:9978/file/c.txt");
    assert_eq!(ext["json"], "https://x/cover.png");
}

#[test]
fn implemented_csp_api_survives_base_url_resolution() {
    // 配置是从链接导入的（base_url 非空）—— csp api 仍然必须原样
    let cfg = cfg_with(r#"{"key":"b","name":"目录","type":3,"api":"csp_AppRJ","ext":{"url":"https://catalogue.invalid"}}"#);
    let (jobs, _, _) = collect_sites(&cfg, "https://cfg.example.com/tvbox/cfg.json");
    assert_eq!(
        jobs[0].api, "csp_AppRJ",
        "★ 带 base_url 时也不许补成 https://cfg.example.com/.../csp_AppRJ"
    );
    assert_eq!(jobs[0].csp.as_deref(), Some("AppRJ"));
}

// ── ② 没实现的类：进 skipped，reason 逐字 ─────────────────────────────
#[test]
fn unimplemented_csp_is_skipped_with_exact_reason() {
    let cfg = cfg_with(
        /*
         * ★★★ 2026-10-28 修（这次真的被咬到了，而且是**第 4 次**）：
         * ```text
         * 这里原来写死 `csp_XBPQ` 当"未实现的类"的样本。
         * 本批把 XBPQ 实现了（register_site! 之后 `is_implemented` 为真）
         * ⇒ 这条判据立刻红 —— 而代码一行没错，是**样本过期**。
         * 同类事故在 `unimplemented_sample()` 的注释里已经记过一次
         * （"写死类名的判据会随别人推进而失效，失效方式是红，容易被误读成回归"）。
         * ⇒ 现在改用**合成类名**：它永远不会被实现，
         *   判据只测"未实现 ⇒ 进 skipped + 文案逐字"，与"谁实现了什么"彻底解耦。
         * ```
         */
        r#"{"key":"p1","name":"木偶","type":3,"api":"csp_NotAClassForTest",
            "ext":{"site":["https://example.invalid"]}},
           {"key":"p2","name":"短剧","type":3,"api":"csp_NotAClassForTest"}"#,
    );
    let (jobs, skipped, _) = collect_sites(&cfg, "");
    assert!(jobs.is_empty(), "没实现的类不许进 jobs，实际 {jobs:?}");
    assert_eq!(skipped.len(), 2);

    let reasons: Vec<String> = skipped
        .iter()
        .map(|s| s["reason"].as_str().unwrap_or("").to_string())
        .collect();
    assert!(
        reasons.contains(&"csp_NotAClassForTest 尚未实现".to_string()),
        "★ 文案必须是「csp_<类名> 尚未实现」，实际 {reasons:?}"
    );
    assert!(
        reasons.contains(&"csp_NotAClassForTest 尚未实现".to_string()),
        "实际 {reasons:?}"
    );
    // stage 仍是 "type"：与既有 skipped 结构一致（UI 按 stage 分组）
    assert_eq!(skipped[0]["stage"], "type");
    assert_eq!(skipped[0]["type"], 3);
}

// ── ③ 非 csp 的 type:3：老路不变 ──────────────────────────────────────
#[test]
fn non_csp_type3_keeps_original_reason() {
    let cfg = cfg_with(
        r#"{"key":"j","name":"某JS源","type":3,"api":"https://x.example/a.js"},
           {"key":"d","name":"东篱","type":3,"api":"csp_DongLi"}"#,
    );
    let (jobs, skipped, _) = collect_sites(&cfg, "");
    assert!(jobs.is_empty(), "这两种都不支持，不许进 jobs");
    assert_eq!(skipped.len(), 2);
    // 不带 csp_ 前缀的 type:3 → 原有「需要 Java 运行时」文案
    let js_reason = skipped
        .iter()
        .find(|s| s["name"] == "某JS源")
        .and_then(|s| s["reason"].as_str())
        .unwrap_or("")
        .to_string();
    assert!(js_reason.contains("需要 Java 运行时"), "实际 {js_reason:?}");
    // csp_ 前缀但没实现 → 新文案（两条路不能混）
    let dong_reason = skipped
        .iter()
        .find(|s| s["name"] == "东篱")
        .and_then(|s| s["reason"].as_str())
        .unwrap_or("")
        .to_string();
    assert_eq!(dong_reason, "csp_DongLi 尚未实现");
}

// ── ④ 建 Provider 的分流（离线：不联网也不许走错分支）────────────────
#[test]
fn build_site_provider_dispatches_csp_to_rust_impl() {
    let cfg = cfg_with(r#"{"key":"b","name":"目录","type":3,"api":"csp_AppRJ","ext":{"url":"https://catalogue.invalid"}}"#);
    let (jobs, _, _) = collect_sites(&cfg, "");
    let job = &jobs[0];
    let ok = ProbeOk {
        classes: vec![crate::model::TvboxCategoryEntry {
            id: "4".to_string(),
            name: "游戏".to_string(),
            pid: None,
        }],
        total: 0,
    };
    let p = build_site_provider("lib-fixture", job, &ok, None, Vec::new()).expect("应能建 Provider");
    let m = p.manifest();
    assert_eq!(m.id, "lib-fixture");
    assert_eq!(m.kind, "tvbox");
    assert_eq!(m.name, "目录", "名称必须用配置里的，不许实现自己编");
    assert!(
        m.description.as_deref().unwrap_or("").contains("Rust 重写"),
        "描述要能看出这是 Rust 实现，实际 {:?}",
        m.description
    );
    // ★ 口径已变（2026-10-26）：`CspProvider::search` 已覆写、Bili 的 WBI 搜索真网络验过，
    //   所以"搜索没做就不许声明"这条过期了。现在要求：**能力位 = 该类自己的声明**。
    assert!(
        m.capabilities.search,
        "Bili 的搜索已实现并真网络验证 ⇒ manifest.capabilities.search 必须是 true"
    );
}

#[test]
fn build_site_provider_rejects_unimplemented_class() {
    // 手工造一个「没实现的类」的 job（正常 collect_sites 不会产生它）
    let job = SiteJob {
        searchable: None,
        index: 0,
        key: "x".to_string(),
        name: "木偶".to_string(),
        // 同上：用合成类名，别再用"当下恰好没实现"的真实类（会随进度过期）
        api: "csp_NotAClassForTest".to_string(),
        kind: Some(3),
        csp: Some("NotAClassForTest".to_string()),
        rule_url: None,
        ext: String::new(),
    };
    let ok = ProbeOk {
        classes: Vec::new(),
        total: 0,
    };
    let err = build_site_provider("x", &job, &ok, None, Vec::new())
        .map(|_| ())
        .expect_err("没实现的类不能建出 Provider");
    assert_eq!(err, "csp_NotAClassForTest 尚未实现");
}
