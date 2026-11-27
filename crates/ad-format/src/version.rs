//! Version/algorithm gates shared by every native repository operation.
use crate::{FormatError, RepoConfig, Result};
use serde_json::Value;
use std::{fs, path::Path};

pub const FORMAT_ID: &str = "snapgeist.adimg";
pub const CURRENT_FORMAT_VERSION: u32 = 2;
pub const LEGACY_FORMAT_VERSION: u32 = 1;
pub(crate) fn legacy_record_version() -> u32 { LEGACY_FORMAT_VERSION }

pub(crate) fn record_version(value: &Value, repository_version: u32) -> Result<u32> {
    let version = match value.get("format_version") {
        None if repository_version == LEGACY_FORMAT_VERSION => LEGACY_FORMAT_VERSION,
        Some(value) => value.as_u64().and_then(|v| u32::try_from(v).ok())
            .ok_or_else(|| FormatError::InvalidFormat("Record format_version must be an unsigned integer".into()))?,
        None => return Err(FormatError::InvalidFormat("Record format_version is required".into())),
    };
    if version != repository_version {
        return Err(FormatError::InvalidFormat(format!("Record format version {version} does not match repository version {repository_version}")));
    }
    Ok(version)
}

pub(crate) fn load_config(root: &Path) -> Result<RepoConfig> {
    let path = root.join("repo.json");
    if !path.exists() { return Err(FormatError::NotInitialized(root.into())); }
    let value: Value = serde_json::from_slice(&fs::read(path)?)?;
    let version = value.get("format_version").and_then(Value::as_u64)
        .ok_or_else(|| FormatError::InvalidFormat("Native repository format_version is required and must be an unsigned integer".into()))?;
    if version != LEGACY_FORMAT_VERSION as u64 && version != CURRENT_FORMAT_VERSION as u64 {
        return Err(FormatError::InvalidFormat(format!("Unsupported repository format version {version}")));
    }
    if (version == CURRENT_FORMAT_VERSION as u64 && value.get("format_id").and_then(Value::as_str) != Some(FORMAT_ID)) ||
        (version == LEGACY_FORMAT_VERSION as u64 && value.get("format_id").is_some()) {
        return Err(FormatError::InvalidFormat("Unrecognized native repository format identifier".into()));
    }
    if ["formatVersion","repoId","chunkSize","kdfSaltHex"].iter().any(|key| value.get(key).is_some()) {
        return Err(FormatError::InvalidFormat("Node prototype repositories are not the native Rust format".into()));
    }
    // Only interpret algorithm-specific payload fields after accepting the version.
    let config: RepoConfig = serde_json::from_value(value)?;
    if config.compression != "zstd-3" || config.chunk_size == 0 || config.chunk_size > 64 * 1024 * 1024 {
        return Err(FormatError::InvalidFormat("Unsupported compression or chunk size".into()));
    }
    match (config.encrypted, config.kdf.as_deref(), config.kdf_salt_hex.as_deref()) {
        (false, None, None) | (true, Some("raw-key"), None) => {},
        (true, Some("argon2id"), Some(salt)) if salt.len() == 32 && salt.bytes().all(|b| b.is_ascii_hexdigit()) => {},
        _ => return Err(FormatError::InvalidFormat("Unsupported encryption/KDF configuration".into())),
    }
    Ok(config)
}

pub(crate) fn ensure_empty_root(root: &Path) -> Result<()> {
    if root.exists() && fs::read_dir(root)?.next().is_some() { return Err(FormatError::AlreadyInitialized(root.into())); }
    Ok(())
}

pub(crate) fn validate_chunk_id(id: &str) -> Result<()> {
    if id.len() != 64 || !id.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)) {
        return Err(FormatError::InvalidFormat("Chunk ID must be 64 lowercase hexadecimal characters".into()));
    }
    Ok(())
}
