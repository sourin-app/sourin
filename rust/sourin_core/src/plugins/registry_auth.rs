//! Per-registry credentials stored in platform keyring (never persisted to JSON).
use crate::csp::shared::b64_encode;
use reqwest::header::{HeaderValue, AUTHORIZATION};
use serde::{Deserialize, Serialize};

const SERVICE: &str = "dsh-media-client-plugin-registry";

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum AuthKind {
    #[default]
    None,
    GithubPat,
    BearerHeader,
    WebdavBasic,
}

impl AuthKind {
    pub(crate) fn from_str(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "" | "none" | "public" => Some(Self::None),
            "github_pat" | "github" | "pat" => Some(Self::GithubPat),
            "bearer_header" | "bearer" | "token" => Some(Self::BearerHeader),
            "webdav_basic" | "webdav" | "basic" => Some(Self::WebdavBasic),
            _ => None,
        }
    }

    pub(crate) fn is_private(&self) -> bool {
        !matches!(self, Self::None)
    }
}

#[derive(Clone, Debug)]
pub(crate) enum RegistryAuth {
    None,
    GithubPat(HeaderValue),
    BearerHeader(HeaderValue),
    WebdavBasic(HeaderValue),
}

impl RegistryAuth {
    pub(crate) fn kind(&self) -> AuthKind {
        match self {
            Self::None => AuthKind::None,
            Self::GithubPat(_) => AuthKind::GithubPat,
            Self::BearerHeader(_) => AuthKind::BearerHeader,
            Self::WebdavBasic(_) => AuthKind::WebdavBasic,
        }
    }

    pub(crate) fn is_private(&self) -> bool {
        !matches!(self, Self::None)
    }

    pub(crate) fn header_value(&self) -> Option<&HeaderValue> {
        match self {
            Self::None => None,
            Self::GithubPat(v) | Self::BearerHeader(v) | Self::WebdavBasic(v) => Some(v),
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct StoredSecret {
    kind: AuthKind,
    #[serde(default)]
    secret: String,
    #[serde(default)]
    username: String,
}

fn validate_secret(secret: &str) -> Result<&str, String> {
    let trimmed = secret.trim();
    if trimmed.is_empty() || trimmed.len() > 2048 || trimmed.chars().any(char::is_control) {
        return Err("请输入有效的访问凭据".into());
    }
    Ok(trimmed)
}

pub(crate) fn build_auth(
    kind: AuthKind,
    secret: Option<&str>,
    username: Option<&str>,
) -> Result<(RegistryAuth, Option<String>), String> {
    match kind {
        AuthKind::None => Ok((RegistryAuth::None, None)),
        AuthKind::GithubPat => {
            let token = validate_secret(secret.unwrap_or_default())?;
            if !token
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
            {
                return Err("请输入有效的 GitHub Token".into());
            }
            let mut val = HeaderValue::from_str(&format!("Bearer {token}"))
                .map_err(|_| "请输入有效的 GitHub Token")?;
            val.set_sensitive(true);
            let encoded = serde_json::to_string(&StoredSecret {
                kind: AuthKind::GithubPat,
                secret: token.to_owned(),
                username: String::new(),
            })
            .map_err(|_| "无法编码访问凭据")?;
            Ok((RegistryAuth::GithubPat(val), Some(encoded)))
        }
        AuthKind::BearerHeader => {
            let token = validate_secret(secret.unwrap_or_default())?;
            let raw_header = if token.to_ascii_lowercase().starts_with("bearer ") {
                token.to_owned()
            } else {
                format!("Bearer {token}")
            };
            let mut val =
                HeaderValue::from_str(&raw_header).map_err(|_| "请输入有效的访问令牌")?;
            val.set_sensitive(true);
            let encoded = serde_json::to_string(&StoredSecret {
                kind: AuthKind::BearerHeader,
                secret: token.to_owned(),
                username: String::new(),
            })
            .map_err(|_| "无法编码访问凭据")?;
            Ok((RegistryAuth::BearerHeader(val), Some(encoded)))
        }
        AuthKind::WebdavBasic => {
            let user = username.unwrap_or_default().trim();
            if user.is_empty() || user.contains(':') || user.chars().any(char::is_control) {
                return Err("请输入有效的 WebDAV 用户名".into());
            }
            let pass = validate_secret(secret.unwrap_or_default())?;
            let b64 = b64_encode(format!("{user}:{pass}").as_bytes());
            let mut val = HeaderValue::from_str(&format!("Basic {b64}"))
                .map_err(|_| "WebDAV 凭据格式不正确")?;
            val.set_sensitive(true);
            let encoded = serde_json::to_string(&StoredSecret {
                kind: AuthKind::WebdavBasic,
                secret: pass.to_owned(),
                username: user.to_owned(),
            })
            .map_err(|_| "无法编码访问凭据")?;
            Ok((RegistryAuth::WebdavBasic(val), Some(encoded)))
        }
    }
}

pub(crate) fn apply_header(
    req: reqwest::RequestBuilder,
    auth: &RegistryAuth,
) -> reqwest::RequestBuilder {
    match auth.header_value() {
        Some(v) => req.header(AUTHORIZATION, v.clone()),
        None => req,
    }
}

#[cfg(test)]
mod store {
    use std::collections::HashMap;
    use std::sync::{LazyLock, Mutex};

    static MEM: LazyLock<Mutex<HashMap<String, String>>> = LazyLock::new(Mutex::default);

    pub(super) fn save_raw(registry_id: &str, value: &str) -> Result<(), String> {
        MEM.lock()
            .unwrap_or_else(|e| e.into_inner())
            .insert(registry_id.to_owned(), value.to_owned());
        Ok(())
    }

    pub(super) fn load_raw(registry_id: &str) -> Result<Option<String>, String> {
        Ok(MEM
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .get(registry_id)
            .cloned())
    }

    pub(super) fn delete_raw(registry_id: &str) -> Result<(), String> {
        MEM.lock()
            .unwrap_or_else(|e| e.into_inner())
            .remove(registry_id);
        Ok(())
    }
}

#[cfg(not(test))]
mod store {
    use super::SERVICE;

    fn entry(registry_id: &str) -> Result<keyring::Entry, String> {
        let service = crate::credential_namespace::service_name(
            SERVICE,
            crate::credential_namespace::CredentialRole::PluginRegistry,
        )?;
        keyring::Entry::new(&service, &format!("registry-{registry_id}"))
            .map_err(|_| "无法打开系统凭据库".into())
    }

    pub(super) fn save_raw(registry_id: &str, value: &str) -> Result<(), String> {
        entry(registry_id)?
            .set_password(value)
            .map_err(|_| "无法保存市场源凭据，请检查系统凭据库".into())
    }

    pub(super) fn load_raw(registry_id: &str) -> Result<Option<String>, String> {
        match entry(registry_id)?.get_password() {
            Ok(v) => Ok(Some(v)),
            Err(keyring::Error::NoEntry) => Ok(None),
            Err(_) => Err("无法读取市场源凭据，请检查系统凭据库".into()),
        }
    }

    pub(super) fn delete_raw(registry_id: &str) -> Result<(), String> {
        crate::credential_namespace::deletion_result(entry(registry_id)?.delete_credential())
    }
}

pub(crate) fn save(registry_id: &str, encoded: &str) -> Result<(), String> {
    store::save_raw(registry_id, encoded)
}

pub(crate) fn delete(registry_id: &str) -> Result<(), String> {
    store::delete_raw(registry_id)
}

pub(crate) fn load(registry_id: &str) -> Result<RegistryAuth, String> {
    let Some(raw) = store::load_raw(registry_id)? else {
        return Ok(RegistryAuth::None);
    };
    let parsed: StoredSecret =
        serde_json::from_str(&raw).map_err(|_| "市场源凭据格式已损坏，请重新配置")?;
    let (auth, _) = build_auth(
        parsed.kind,
        Some(&parsed.secret),
        if parsed.username.is_empty() {
            None
        } else {
            Some(&parsed.username)
        },
    )?;
    Ok(auth)
}
