//! Explicit native equivalents of reviewed reference scripts.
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
