//! Read the current user's Windows manual proxy without changing OS settings.
//! PAC scripts are not executed. Environment overrides are handled by ProxyStore.

use std::ffi::c_void;

#[repr(C)]
#[derive(Default)]
struct IeProxyConfig {
    auto_detect: i32,
    auto_config_url: *mut u16,
    proxy: *mut u16,
    proxy_bypass: *mut u16,
}

#[link(name = "winhttp")]
extern "system" {
    fn WinHttpGetIEProxyConfigForCurrentUser(config: *mut IeProxyConfig) -> i32;
}

#[link(name = "kernel32")]
extern "system" {
    fn GlobalFree(memory: *mut c_void) -> *mut c_void;
}

impl Drop for IeProxyConfig {
    fn drop(&mut self) {
        for pointer in [self.auto_config_url, self.proxy, self.proxy_bypass] {
            if !pointer.is_null() {
                // WinHTTP owns the allocation contract, and gives each field a
                // separate GlobalAlloc buffer to be released by the caller.
                unsafe {
                    GlobalFree(pointer.cast());
                }
            }
        }
    }
}

pub(super) fn manual_proxy() -> Option<String> {
    let mut config = IeProxyConfig::default();
    // The returned configuration describes the current user, including whether
    // a manual proxy is enabled. Disabled/PAC-only settings have no proxy string.
    if unsafe { WinHttpGetIEProxyConfigForCurrentUser(&mut config) } == 0 || config.proxy.is_null()
    {
        return None;
    }
    let mut length = 0;
    // WinHTTP returns a NUL-terminated UTF-16 string. Bound the amount inspected
    // and reject invalid UTF-16 rather than turning it into a different endpoint.
    while length < 32_768 && unsafe { *config.proxy.add(length) } != 0 {
        length += 1;
    }
    if length == 32_768 {
        return None;
    }
    let text =
        String::from_utf16(unsafe { std::slice::from_raw_parts(config.proxy, length) }).ok()?;
    parse_manual_proxy(&text)
}

fn endpoint(raw: &str, default_scheme: &str) -> Option<String> {
    let raw = raw.trim();
    if raw.is_empty() {
        return None;
    }
    let url = if raw.contains("://") {
        raw.to_owned()
    } else {
        format!("{default_scheme}://{raw}")
    };
    super::validate_proxy_url(&url).ok()
}

fn parse_manual_proxy(raw: &str) -> Option<String> {
    if !raw.contains('=') && !raw.contains(';') {
        return endpoint(raw, "http");
    }
    let mut https = None;
    let mut http = None;
    let mut socks = None;
    for entry in raw
        .split(';')
        .map(str::trim)
        .filter(|entry| !entry.is_empty())
    {
        let (protocol, server) = entry.split_once('=')?;
        let (slot, scheme) = match protocol.trim().to_ascii_lowercase().as_str() {
            "https" => (&mut https, "http"),
            "http" => (&mut http, "http"),
            "socks" => (&mut socks, "socks5h"),
            _ => continue,
        };
        if slot.is_some() {
            return None;
        }
        *slot = Some(endpoint(server, scheme)?);
    }
    // Match the existing HTTPS-first environment preference. Windows' `https=`
    // denotes the destination protocol, not a TLS connection to the proxy.
    https.or(http).or(socks)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn windows_manual_endpoints_are_normalized_without_credentials() {
        assert_eq!(
            parse_manual_proxy(" 127.0.0.1:7890 ").as_deref(),
            Some("http://127.0.0.1:7890")
        );
        assert_eq!(
            parse_manual_proxy("[::1]:7890").as_deref(),
            Some("http://[::1]:7890")
        );
        assert_eq!(
            parse_manual_proxy("https://proxy.example:443").as_deref(),
            Some("https://proxy.example:443")
        );
        for raw in [
            "",
            "http://user:password@localhost:7890",
            "localhost:7890/path",
            "localhost:7890?secret=x",
            "file://localhost",
            "localhost:7890#fragment",
        ] {
            assert_eq!(parse_manual_proxy(raw), None, "invalid manual proxy: {raw}");
        }
    }

    #[test]
    fn windows_protocol_selection_keeps_https_http_and_remote_dns_socks() {
        assert_eq!(
            parse_manual_proxy("http=localhost:8080; HTTPS = localhost:8443;ftp=localhost:21")
                .as_deref(),
            Some("http://localhost:8443")
        );
        assert_eq!(
            parse_manual_proxy("http=localhost:8080").as_deref(),
            Some("http://localhost:8080")
        );
        assert_eq!(
            parse_manual_proxy("socks=localhost:1080").as_deref(),
            Some("socks5h://localhost:1080")
        );
        for raw in [
            "ftp=localhost:21",
            "http=localhost:1;http=localhost:2",
            "https=;http=localhost:2",
            "http=localhost:2;malformed",
        ] {
            assert_eq!(parse_manual_proxy(raw), None);
        }
    }
}
