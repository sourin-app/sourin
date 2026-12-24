//! Explicit native equivalents of reviewed reference scripts.

pub(crate) fn native_api_at(_raw: &str, _config_url: &str) -> Option<&'static str> {
    None
}

#[allow(dead_code)]
pub(crate) fn native_api(_raw: &str) -> Option<&'static str> {
    None
}
