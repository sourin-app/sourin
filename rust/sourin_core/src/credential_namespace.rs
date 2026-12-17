//! A private data directory does not isolate the platform credential store.
//! Every credential family must honor the same explicitly configured namespace.

pub(crate) enum CredentialRole {
    Pan,
    Proxy,
    Sync,
    CredentialKey,
    GithubDiscovery,
    SiteAccount,
}

impl CredentialRole {
    fn suffix(&self) -> &'static str {
        match self {
            Self::Pan => "",
            Self::Proxy => "-proxy",
            Self::Sync => "-sync",
            Self::CredentialKey => "-credential-key",
            Self::GithubDiscovery => "-github-discovery",
            Self::SiteAccount => "-site-account",
        }
    }
}

pub(crate) fn service_name(legacy: &str, role: CredentialRole) -> Result<String, String> {
    match std::env::var("SOURIN_KEYRING_SERVICE") {
        Err(std::env::VarError::NotPresent) => Ok(legacy.to_owned()),
        Ok(value) if !value.trim().is_empty() && !value.chars().any(char::is_control) => {
            // Keep a valid pan override byte-for-byte compatible. Other roles
            // share its prefix while retaining independent credential entries.
            Ok(format!("{value}{}", role.suffix()))
        }
        _ => Err("凭据服务名无效".into()),
    }
}

pub(crate) fn deletion_result(result: keyring::Result<()>) -> Result<(), String> {
    match result {
        Ok(()) | Err(keyring::Error::NoEntry) => Ok(()),
        Err(_) => Err("删除系统凭据失败，请稍后重试".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn delete_accepts_only_success_or_missing_entry() {
        assert!(deletion_result(Ok(())).is_ok());
        assert!(deletion_result(Err(keyring::Error::NoEntry)).is_ok());
        let denied = keyring::Error::NoStorageAccess("private-marker".into());
        assert!(!deletion_result(Err(denied)).unwrap_err().contains("private-marker"));
    }
}
