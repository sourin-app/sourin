//! Explicit native equivalents of reviewed reference scripts.

/// Only this pinned engine/rule pair describes the reviewed public charts.
/// Keep the original URLs for discovery identity, never for script execution.
pub(crate) fn douban_chart_pair(site: &serde_json::Value) -> Option<(&str, &str)> {
    let api = site.get("api")?.as_str()?;
    let ext = site.get("ext")?.as_str()?;
    (api == "https://raw.githubusercontent.com/qist/tvbox/94e797a1daf727c51a8a61c91388dd52a29f0057/lib/drpy2.min.js"
        && ext == "https://raw.githubusercontent.com/qist/tvbox/94e797a1daf727c51a8a61c91388dd52a29f0057/js/drpy.js"
        && crate::tvbox::site_type(site) == Some(3)
        && !crate::tvbox::is_pan_html(site))
        .then_some((api, ext))
}

pub(crate) fn native_api_at(raw: &str, config_url: &str) -> Option<&'static str> {
    native_api(raw).or_else(|| {
        let resolved = crate::tvbox::resolve_api(raw, config_url)?;
        native_api(&resolved)
    })
}

pub(crate) fn native_api(raw: &str) -> Option<&'static str> {
    let url = reqwest::Url::parse(raw).ok()?;
    if url.scheme() != "https"
        || url.port().is_some()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return None;
    }
    let path = match url.host_str()? {
        "raw.githubusercontent.com" => url.path(),
        "wget.la" => url.path().strip_prefix("/raw.githubusercontent.com")?,
        "gh-proxy.com" => url.path().strip_prefix("/https://raw.githubusercontent.com")?,
        _ => return None,
    };
    let decoded = urlencoding::decode(path).ok()?;
    // Native charts only. The script's msearch is not executed or advertised.
    if matches!(decoded.as_ref(),
        "/qist/tvbox/master/js/豆瓣.js" | "/qist/tvbox/refs/heads/master/js/豆瓣.js") {
        return Some("csp_Douban");
    }
    if matches!(decoded.as_ref(),
        "/tushen6/James/main/py/小苹果APP.py" | "/tushen6/James/refs/heads/main/py/小苹果APP.py") {
        return Some("csp_XpgApp");
    }
    if matches!(decoded.as_ref(),
        "/tushen6/James/main/py/hgtv.py" | "/tushen6/James/refs/heads/main/py/hgtv.py") {
        return Some("csp_Guoguo");
    }
    if matches!(
        decoded.as_ref(),
        "/tushen6/James/main/py/悦听吧.py"
            | "/tushen6/James/refs/heads/main/py/悦听吧.py"
            | "/DodgeZhang/tvbox/main/haitun/ext/悦听吧.py"
            | "/DodgeZhang/tvbox/refs/heads/main/haitun/ext/悦听吧.py"
    ) {
        return Some("csp_Yuetingba");
    }
    if matches!(
        decoded.as_ref(),
        "/DodgeZhang/tvbox/main/haitun/ext/星芽短剧.py"
            | "/DodgeZhang/tvbox/refs/heads/main/haitun/ext/星芽短剧.py"
    ) {
        return Some("csp_ShortXingya");
    }
    let path = path
        .strip_prefix("/tushen6/Tomorrow/master/")
        .or_else(|| path.strip_prefix("/tushen6/Tomorrow/refs/heads/master/"))?;
    match path {
        "JS/tinghai.js" => Some("csp_TingHai"),
        "py/kuwo.py" => Some("csp_Kuwo"),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reviewed_douban_script_routes_only_the_exact_repository_and_branch() {
        for url in [
            "https://raw.githubusercontent.com/qist/tvbox/master/js/豆瓣.js",
            "https://raw.githubusercontent.com/qist/tvbox/refs/heads/master/js/%E8%B1%86%E7%93%A3.js",
            "https://gh-proxy.com/https://raw.githubusercontent.com/qist/tvbox/master/js/豆瓣.js",
            "https://wget.la/raw.githubusercontent.com/qist/tvbox/master/js/豆瓣.js",
        ] {
            assert_eq!(native_api(url), Some("csp_Douban"));
        }
        let config = "https://raw.githubusercontent.com/qist/tvbox/master/config.json";
        assert_eq!(native_api_at("./js/豆瓣.js", config), Some("csp_Douban"));
        for url in [
            "http://raw.githubusercontent.com/qist/tvbox/master/js/豆瓣.js",
            "https://other.example/qist/tvbox/master/js/豆瓣.js",
            "https://raw.githubusercontent.com/other/tvbox/master/js/豆瓣.js",
            "https://raw.githubusercontent.com/qist/tvbox/main/js/豆瓣.js",
            "https://raw.githubusercontent.com/qist/tvbox/master/other/豆瓣.js",
            "https://raw.githubusercontent.com/qist/tvbox/master/js/豆瓣.js?ref=1",
            "https://raw.githubusercontent.com/qist/tvbox/master/js/豆瓣.js#x",
            "https://user@raw.githubusercontent.com/qist/tvbox/master/js/豆瓣.js",
            "https://raw.githubusercontent.com:8080/qist/tvbox/master/js/豆瓣.js",
            "豆瓣.js",
        ] {
            assert!(native_api_at(url, config).is_none());
        }
    }
}
