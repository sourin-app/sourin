use super::*;
use crate::csp::shared::b64_encode;
use serde_json::json;

const CURRENT: &str = "https://cdn.example.test/Film.m3u8?a=A+B&b=%2F";
const LEGACY: &str = "<script>var vid='12';var vfrom='3';var vpart='2';var now='https://cdn.example.test/legacy.mp4';</script>";

fn page() -> reqwest::Url {
    reqwest::Url::parse("https://catalogue.example.test/watch/12-3-2.html").unwrap()
}

fn player() -> Value {
    json!({
        "id": "12", "sid": 3, "nid": 2, "flag": "play", "points": 0, "trysee": 0,
        "encrypt": 0, "url": CURRENT, "url_next": "https://cdn.example.test/next.mp4",
        "from": "line", "vod_data": {"url": "https://cdn.example.test/other.mp4"}
    })
}

fn script(data: &Value) -> String {
    format!(r#"<script type="text/javascript">var player_aaaa={data};</script>"#)
}

fn escape_ascii(text: &str) -> String {
    text.bytes().map(|b| format!("%{b:02X}")).collect()
}

#[test]
fn current_url_uses_the_declared_encoding_exactly_once() {
    let escaped = escape_ascii(CURRENT);
    for (mode, value) in [(0, CURRENT.to_owned()), (1, escaped.clone()), (2, b64_encode(escaped.as_bytes()))] {
        let mut data = player();
        data["encrypt"] = json!(mode);
        data["url"] = json!(value);
        let html = script(&data).replace(";</script>", "</script>");
        assert_eq!(current_media(&page(), &html).as_deref(), Some(CURRENT));
        for required in 0..=2 {
            assert_eq!(current_media_with_encoding(&page(), &html, Some(required)).as_deref(),
                (required == mode).then_some(CURRENT));
        }
    }
    let mut data = player();
    data["encrypt"] = json!(1);
    data["url"] = json!(format!("{}%u4E2D{}", escape_ascii("https://cdn.example.test/"), escape_ascii(".mp4")));
    assert_eq!(current_media(&page(), &script(&data)).as_deref(), Some("https://cdn.example.test/%E4%B8%AD.mp4"));
}

#[test]
fn route_identity_and_unrestricted_play_fields_are_required() {
    for key in ["id", "sid", "nid", "flag", "points", "trysee", "encrypt", "url"] {
        let mut data = player();
        data.as_object_mut().unwrap().remove(key);
        assert!(current_media(&page(), &script(&data)).is_none(), "missing {key}");
        data[key] = Value::Null;
        assert!(current_media(&page(), &script(&data)).is_none(), "null {key}");
    }
    for (key, value) in [("id", json!(13)), ("sid", json!("2")), ("nid", json!(3)), ("nid", json!("02")),
                         ("flag", json!("down")), ("points", json!(1)), ("trysee", json!(10)), ("encrypt", json!("0"))] {
        let mut data = player();
        data[key] = value;
        assert!(current_media(&page(), &script(&data)).is_none(), "invalid {key}");
    }
    let mut data = player();
    data["nid"] = json!(0);
    let zero = page().join("12-3-0.html").unwrap();
    assert!(current_media(&zero, &script(&data)).is_none());
}

#[test]
fn accepts_only_same_episode_link_current_metadata() {
    let mut data = player();
    data["link_current"] = json!("/watch/12-3-2.html");
    assert_eq!(current_media(&page(), &script(&data)).as_deref(), Some(CURRENT));

    for value in [
        json!("/watch/12-3-3.html"),
        json!("https://catalogue.example.test/watch/12-3-2.html"),
        json!("//catalogue.example.test/watch/12-3-2.html"),
        json!("/watch/12-3-2.html?redirect=1"),
        json!("/watch/12-3-2.html#fragment"),
        json!("/watch/13-3-2.html"),
        json!(null),
        json!(12),
    ] {
        let mut invalid = player();
        invalid["link_current"] = value.clone();
        assert!(current_media(&page(), &script(&invalid)).is_none(), "{value}");
    }

    let duplicate = script(&data).replacen('{', "{\"link_current\":\"/watch/12-3-3.html\",", 1);
    assert!(current_media(&page(), &duplicate).is_none());
    data["requires_login"] = json!(false);
    assert!(current_media(&page(), &script(&data)).is_none());
}

#[test]
fn never_substitutes_next_or_nested_media_for_invalid_current_url() {
    for raw in ["", "https://localhost/a.mp4", "https://cdn.example.test/?name=a.mp4",
                "https://cdn.example.test/a.mp4#part", "https://cdn.example.test/a.mp4|header",
                "https://cdn.example.test/a\n.mp4", "file:///a.mp4"] {
        let mut data = player();
        data["url"] = json!(raw);
        assert!(current_media(&page(), &script(&data)).is_none());
    }
}

#[test]
fn rejects_partial_escape_unsupported_and_noncanonical_encodings() {
    let encoded = b64_encode(escape_ascii(CURRENT).as_bytes());
    for (mode, value) in [(1, CURRENT), (1, "%6G"), (1, "%uD800"), (1, "%u0068"), (2, "invalid!"),
                          (2, &b64_encode(CURRENT.as_bytes())), (2, &format!("{encoded}=")), (3, CURRENT)] {
        let mut data = player();
        data["encrypt"] = json!(mode);
        data["url"] = json!(value);
        assert!(current_media(&page(), &script(&data)).is_none());
    }
}

#[test]
fn rejects_duplicate_keys_dynamic_assignments_and_conflicting_blocks() {
    let html = script(&player());
    for key in ["url", "sid", "nid", "id", "flag", "encrypt", "points", "trysee"] {
        let duplicate = html.replacen('{', &format!("{{\"{key}\":{},", player()[key]), 1);
        assert!(current_media(&page(), &duplicate).is_none(), "duplicate {key}");
    }
    for invalid in [html.replace("var player_aaaa=", "window.player_aaaa="),
                    html.replace(";</script>", ";player_aaaa.url=resolve();</script>"),
                    html.replace("<script ", "<script src='external.js' "),
                    format!("{html}<script>player_aaaa.url=resolve();</script>"),
                    format!("{html}{html}"), format!("{html}{LEGACY}"), format!("{LEGACY}{html}"),
                    format!("<!--{html}-->"), format!("<template>{html}</template>")] {
        assert!(current_media(&page(), &invalid).is_none());
    }
}

#[test]
fn legacy_literals_remain_available_only_without_required_encoding() {
    assert_eq!(current_media(&page(), LEGACY).as_deref(), Some("https://cdn.example.test/legacy.mp4"));
    for mode in 0..=2 {
        assert!(current_media_with_encoding(&page(), LEGACY, Some(mode)).is_none());
    }
}

#[test]
fn local_callback_declarations_do_not_override_a_static_player() {
    let html = script(&player());
    let callback = "<script>ready(function () { onClick(function(e) { var vid = lookup(e); }); onChange(() => { var vid=getId(); }); });</script>";
    for doc in [format!("{callback}{html}"), format!("{html}{callback}")] {
        assert_eq!(current_media_with_encoding(&page(), &doc, Some(0)).as_deref(), Some(CURRENT));
    }
    let lexical = r#"<script>function f() {
        const vid = /vid=[/\\]+/.test("x");
        let vfrom = (12 / 3);
        var vpart = getPart();
        const now = getNow();
        if (vid == vfrom && vpart === now) {}
    }</script>"#;
    for doc in [format!("{lexical}{html}"), format!("{html}{lexical}")] {
        assert_eq!(current_media_with_encoding(&page(), &doc, Some(0)).as_deref(), Some(CURRENT));
    }
    for code in ["var vid=getId();", "if (ready) {var vid=getId();}", "function f(){vid=getId();}",
                 "function f(){var vid=getId();} var vid=getId();", "function f(){var vid=getId(); now=other();}",
                 "function f(){var vid=getId(); player_aaaa.url=other();}", "function f(){var vid=getId();",
                 "function f(){let vid=getId(); vid=other();}", "function f(){const now=getNow(); now+=other();}",
                 "function f(){var vid=getId(); const x=`${vid=other()}`;}",
                 "'function f(){';var vid=getId();'}'", "/* function f() { */var vid=getId();/* } */"] {
        assert!(current_media(&page(), &format!("{html}<script>{code}</script>")).is_none(), "{code}");
    }
    assert!(current_media(&page(), &format!("{LEGACY}{callback}")).is_none());
}

#[test]
fn unknown_access_fields_and_mixed_player_declarations_are_rejected() {
    let mut data = player();
    data["requires_login"] = json!(true);
    assert!(current_media(&page(), &script(&data)).is_none());
    let mixed = LEGACY.replace("var now=", "var player_aaaa='other';var now=");
    assert!(current_media(&page(), &mixed).is_none());
}
