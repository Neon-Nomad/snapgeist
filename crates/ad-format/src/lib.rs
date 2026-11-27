//! Snapgeist `.orimg` open, chainless, content-addressed snapshot format.
//!
//! Design goals:
//! - **Chainless**: Every snapshot is an independent manifest pointing to BLAKE3-addressed chunks.
//!   Deleting any snapshot never invalidates any other snapshot.
//! - **Encrypted & Authenticated**: Optional XChaCha20-Poly1305 AEAD per chunk with Zstd compression.
//! - **Verifiable**: Every chunk and manifest is integrity-checked on read and during scheduled audits.

use argon2::Argon2;
use blake3::Hash;
use chacha20poly1305::{
    aead::{Aead, KeyInit},
    XChaCha20Poly1305, XNonce,
};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use thiserror::Error;
use uuid::Uuid;

mod version;
pub use version::{CURRENT_FORMAT_VERSION, FORMAT_ID, LEGACY_FORMAT_VERSION};
mod records;
pub use records::{RawGptBackup,WholeDiskBundle,WholeDiskPartitionRecord};
mod gpt_layout;
pub use gpt_layout::{crc32_ieee,validate_captured_gpt,GptEntry};

pub const DEFAULT_CHUNK_SIZE: usize = 4 * 1024 * 1024; // 4 MiB

#[derive(Debug, Error)]
pub enum FormatError {
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("Serialization error: {0}")]
    Serde(#[from] serde_json::Error),
    #[error("Encryption/decryption failed")]
    Crypto,
    #[error("Chunk hash mismatch: expected {expected}, got {actual}")]
    HashMismatch { expected: String, actual: String },
    #[error("Repository not initialized at {0}")]
    NotInitialized(PathBuf),
    #[error("Invalid or unsupported format: {0}")]
    InvalidFormat(String),
    #[error("Refusing to initialize an existing repository or nonempty directory: {0}")]
    AlreadyInitialized(PathBuf),
    #[error("Legacy version-1 repositories are read-only recovery sources; create a new version-2 repository for backups")]
    ReadOnlyLegacy,
}

pub type Result<T> = std::result::Result<T, FormatError>;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct RepoConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub format_id: Option<String>,
    pub format_version: u32,
    pub repo_id: Uuid,
    pub created_at: DateTime<Utc>,
    pub chunk_size: usize,
    pub compression: String,
    pub encrypted: bool,
    #[serde(default)]
    pub kdf: Option<String>,
    #[serde(default)]
    pub kdf_salt_hex: Option<String>,
}

/// Derives a 32-byte encryption key from a user passphrase and 16-byte salt using Argon2id.
pub fn derive_key_argon2id(passphrase: &str, salt: &[u8]) -> Result<[u8; 32]> {
    let mut key = [0u8; 32];
    Argon2::default()
        .hash_password_into(passphrase.as_bytes(), salt, &mut key)
        .map_err(|_| FormatError::Crypto)?;
    Ok(key)
}

/// Generates a random 16-byte salt encoded as lowercase hex.
pub fn generate_salt_hex() -> String {
    let bytes = Uuid::new_v4().into_bytes();
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Decodes a 32-char hex salt string into 16 bytes.
pub fn decode_salt_hex(hex_str: &str) -> Result<Vec<u8>> {
    if hex_str.len() % 2 != 0 || !hex_str.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(FormatError::Crypto);
    }
    (0..hex_str.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex_str[i..i + 2], 16).map_err(|_| FormatError::Crypto))
        .collect()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChunkRef {
    /// BLAKE3 hex digest of the plaintext chunk.
    pub id: String,
    /// Logical byte offset in the partition or file stream.
    pub offset: u64,
    /// Plaintext length in bytes.
    pub plain_len: u32,
    /// Stored (compressed + encrypted) length in bytes.
    pub stored_len: u32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PartitionSnapshot {
    pub index: u32,
    pub label: Option<String>,
    pub filesystem: String,
    pub total_bytes: u64,
    pub used_bytes: u64,
    pub chunks: Vec<ChunkRef>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum SnapshotKind {
    WholeDisk,
    Partition,
    FilesAndFolders,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ProofOfBootRecord {
    pub tested_at: DateTime<Utc>,
    pub passed: bool,
    pub hypervisor: String,
    pub boot_duration_ms: u64,
    pub screenshot_rel_path: Option<String>,
    pub notes: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SnapshotManifest {
    #[serde(default="version::legacy_record_version")]
    pub format_version: u32,
    pub id: Uuid,
    pub created_at: DateTime<Utc>,
    pub hostname: String,
    pub kind: SnapshotKind,
    pub disk_model: Option<String>,
    pub disk_size_bytes: u64,
    pub partitions: Vec<PartitionSnapshot>,
    pub total_plain_bytes: u64,
    pub total_stored_bytes: u64,
    pub verified_at: Option<DateTime<Utc>>,
    pub proof_of_boot: Option<ProofOfBootRecord>,
}

/// Content-addressed `.orimg` repository handle.
pub struct Repository {
    root: PathBuf,
    config: RepoConfig,
    key: Option<[u8; 32]>,
}

impl Repository {
    pub fn init(root: impl AsRef<Path>, encrypted: bool, key: Option<[u8; 32]>) -> Result<Self> {
        Self::init_with_salt(root, encrypted, key, None)
    }

    pub fn init_with_passphrase(root: impl AsRef<Path>, passphrase: &str) -> Result<Self> {
        version::ensure_empty_root(root.as_ref())?;
        let salt_hex = generate_salt_hex();
        let salt = decode_salt_hex(&salt_hex)?;
        let key = derive_key_argon2id(passphrase, &salt)?;
        Self::init_with_salt(root, true, Some(key), Some(salt_hex))
    }

    fn init_with_salt(
        root: impl AsRef<Path>,
        encrypted: bool,
        key: Option<[u8; 32]>,
        kdf_salt_hex: Option<String>,
    ) -> Result<Self> {
        let root = root.as_ref().to_path_buf();
        version::ensure_empty_root(&root)?;
        if encrypted && key.is_none() { return Err(FormatError::Crypto); }
        fs::create_dir_all(root.join("chunks"))?;
        fs::create_dir_all(root.join("snapshots"))?;
        fs::create_dir_all(root.join("proofs"))?;
        fs::create_dir_all(root.join("locks"))?;

        let config = RepoConfig {
            format_id: Some(FORMAT_ID.into()),
            format_version: CURRENT_FORMAT_VERSION,
            repo_id: Uuid::new_v4(),
            created_at: Utc::now(),
            chunk_size: DEFAULT_CHUNK_SIZE,
            compression: "zstd-3".to_string(),
            encrypted,
            kdf: encrypted.then(|| {
                if kdf_salt_hex.is_some() {
                    "argon2id".to_string()
                } else {
                    "raw-key".to_string()
                }
            }),
            kdf_salt_hex,
        };
        let cfg_bytes = serde_json::to_vec_pretty(&config)?;
        use std::io::Write;
        let mut file = fs::OpenOptions::new().write(true).create_new(true).open(root.join("repo.json"))?;
        file.write_all(&cfg_bytes)?;
        file.sync_all()?;

        Ok(Self { root, config, key })
    }

    pub fn open_with_passphrase(root: impl AsRef<Path>, passphrase: &str) -> Result<Self> {
        let root = root.as_ref().to_path_buf();
        let config = version::load_config(&root)?;
        let key = if config.encrypted {
            if config.kdf.as_deref() != Some("argon2id") { return Err(FormatError::Crypto); }
            let salt_hex = config.kdf_salt_hex.as_deref().ok_or(FormatError::Crypto)?;
            let salt = decode_salt_hex(salt_hex)?;
            Some(derive_key_argon2id(passphrase, &salt)?)
        } else {
            None
        };
        Ok(Self { root, config, key })
    }

    pub fn open(root: impl AsRef<Path>, key: Option<[u8; 32]>) -> Result<Self> {
        let root = root.as_ref().to_path_buf();
        let config = version::load_config(&root)?;
        Ok(Self { root, config, key })
    }

    pub fn config(&self) -> &RepoConfig {
        &self.config
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    fn check_current(&self) -> Result<()> {
        if version::load_config(&self.root)? != self.config {
            return Err(FormatError::InvalidFormat("Repository metadata changed after opening; reopen it".into()));
        }
        Ok(())
    }

    pub fn ensure_writable(&self) -> Result<()> {
        self.check_current()?;
        if self.config.format_version != CURRENT_FORMAT_VERSION { return Err(FormatError::ReadOnlyLegacy); }
        if self.config.encrypted && self.key.is_none() { return Err(FormatError::Crypto); }
        Ok(())
    }

    pub fn validate_snapshot(&self, snapshot:&SnapshotManifest) -> Result<()> {
        self.check_current()?;
        if snapshot.format_version != self.config.format_version { return Err(FormatError::InvalidFormat("Snapshot format version does not match repository".into())); }
        if snapshot.partitions.len()>1 { return Err(FormatError::InvalidFormat("Multi-volume snapshots require a whole-disk bundle".into())); }
        let mut plain=0u64; let mut stored=0u64;
        for partition in &snapshot.partitions {
            if partition.total_bytes>snapshot.disk_size_bytes { return Err(FormatError::InvalidFormat("Partition exceeds snapshot size".into())); }
            let mut previous_end=0u64; let mut used=0u64;
            for chunk in &partition.chunks {
                version::validate_chunk_id(&chunk.id)?;
                let end=chunk.offset.checked_add(chunk.plain_len as u64).ok_or_else(|| FormatError::InvalidFormat("Chunk extent overflow".into()))?;
                if chunk.plain_len==0 || chunk.plain_len as usize>self.config.chunk_size || chunk.offset<previous_end || end>partition.total_bytes { return Err(FormatError::InvalidFormat("Invalid snapshot chunk mapping".into())); }
                previous_end=end;
                used=used.checked_add(chunk.plain_len as u64).ok_or_else(|| FormatError::InvalidFormat("Plaintext size overflow".into()))?;
                stored=stored.checked_add(chunk.stored_len as u64).ok_or_else(|| FormatError::InvalidFormat("Stored size overflow".into()))?;
            }
            if used!=partition.used_bytes { return Err(FormatError::InvalidFormat("Partition used size differs from its chunks".into())); }
            plain=plain.checked_add(used).ok_or_else(|| FormatError::InvalidFormat("Snapshot size overflow".into()))?;
        }
        if plain!=snapshot.total_plain_bytes || stored!=snapshot.total_stored_bytes { return Err(FormatError::InvalidFormat("Snapshot byte totals differ from its chunks".into())); }
        Ok(())
    }

    pub fn validate_disk_bundle(&self,bundle:&WholeDiskBundle)->Result<()> {
        self.check_current()?;
        if bundle.format_version!=self.config.format_version { return Err(FormatError::InvalidFormat("Disk bundle format version does not match repository".into())); }
        if bundle.disk_size_bytes<68*512 || bundle.disk_size_bytes%512!=0 || bundle.raw_gpt.source_disk_size_bytes!=bundle.disk_size_bytes || bundle.raw_gpt.first_34_sectors.len()!=34*512 || bundle.raw_gpt.last_33_sectors.len()!=33*512 { return Err(FormatError::InvalidFormat("Invalid or unsupported captured GPT geometry".into())); }
        let mut numbers=HashSet::new(); let mut extents=Vec::new();
        for partition in &bundle.partitions {
            let end=partition.offset_bytes.checked_add(partition.length_bytes).ok_or_else(|| FormatError::InvalidFormat("Partition extent overflow".into()))?;
            if partition.partition_number==0 || partition.partition_number>128 || !numbers.insert(partition.partition_number) || partition.length_bytes==0 || partition.offset_bytes<34*512 || end>bundle.disk_size_bytes-33*512 || partition.offset_bytes%512!=0 || partition.length_bytes%512!=0 { return Err(FormatError::InvalidFormat("Invalid disk partition extent/number".into())); }
            if let Some(guid)=&partition.gpt_type_guid { Uuid::parse_str(guid).map_err(|_| FormatError::InvalidFormat("Invalid partition type GUID".into()))?; }
            extents.push((partition.offset_bytes,end));
        }
        extents.sort_unstable();
        if extents.windows(2).any(|w| w[0].1>w[1].0) { return Err(FormatError::InvalidFormat("Overlapping disk partitions".into())); }
        // The captured GPT is written verbatim on restore, so every non-empty entry must
        // correspond to exactly one partition record (matched by extent, not Windows numbering).
        let entries=validate_captured_gpt(&bundle.raw_gpt)?;
        if entries.len()!=bundle.partitions.len() { return Err(FormatError::InvalidFormat("Captured GPT partitions differ from the bundle's partition records".into())); }
        for partition in &bundle.partitions {
            let entry=entries.iter().find(|e| e.offset_bytes()==partition.offset_bytes && e.length_bytes()==partition.length_bytes)
                .ok_or_else(|| FormatError::InvalidFormat(format!("Partition {} does not match any captured GPT entry",partition.partition_number)))?;
            if let Some(guid)=&partition.gpt_type_guid {
                if Uuid::parse_str(guid).ok()!=Some(entry.type_guid) { return Err(FormatError::InvalidFormat(format!("Partition {} type differs from its captured GPT entry",partition.partition_number))); }
            }
        }
        Ok(())
    }

    fn decode_record<T:serde::de::DeserializeOwned>(&self,path:&Path)->Result<T> {
        self.check_current()?;
        let value:serde_json::Value=serde_json::from_slice(&fs::read(path)?)?;
        version::record_version(&value,self.config.format_version)?;
        Ok(serde_json::from_value(value)?)
    }

    fn publish_record<T:Serialize>(&self,path:&Path,record:&T)->Result<PathBuf> {
        use std::io::Write;
        if path.exists() { return Err(FormatError::InvalidFormat("Refusing to overwrite an existing immutable record".into())); }
        let temporary=path.with_extension(format!("{}.tmp",Uuid::new_v4()));
        let result=(||->Result<()> {
            let mut file=fs::OpenOptions::new().write(true).create_new(true).open(&temporary)?;
            file.write_all(&serde_json::to_vec_pretty(record)?)?; file.sync_all()?; drop(file);
            fs::rename(&temporary,path)?; Ok(())
        })();
        if result.is_err() { let _=fs::remove_file(&temporary); }
        result?; Ok(path.into())
    }

    pub fn write_disk_bundle(&self,bundle:&WholeDiskBundle)->Result<PathBuf> {
        self.ensure_writable()?; self.validate_disk_bundle(bundle)?;
        let snapshots=self.list_snapshots()?;
        for partition in &bundle.partitions {
            let snapshot=snapshots.iter().find(|s|s.id==partition.volume_snapshot_id).ok_or_else(|| FormatError::InvalidFormat("Disk bundle references a missing snapshot".into()))?;
            if snapshot.disk_size_bytes>partition.length_bytes { return Err(FormatError::InvalidFormat("Component snapshot exceeds disk partition".into())); }
        }
        let dir=self.root.join("disks"); fs::create_dir_all(&dir)?;
        self.publish_record(&dir.join(format!("{}.addisk.json",bundle.id)),bundle)
    }

    pub fn read_disk_bundle(&self,id:Uuid)->Result<WholeDiskBundle> {
        let bundle:WholeDiskBundle=self.decode_record(&self.root.join("disks").join(format!("{id}.addisk.json")))?;
        self.validate_disk_bundle(&bundle)?;
        if bundle.id!=id { return Err(FormatError::InvalidFormat("Disk bundle ID differs from its filename".into())); }
        Ok(bundle)
    }

    pub fn list_disk_bundles(&self)->Result<Vec<WholeDiskBundle>> {
        self.check_current()?;
        let dir=self.root.join("disks"); if !dir.exists() { return Ok(Vec::new()); }
        let mut bundles=Vec::new();
        for entry in fs::read_dir(dir)? {
            let path=entry?.path();
            if path.extension().and_then(|s|s.to_str())==Some("json") {
                let bundle:WholeDiskBundle=self.decode_record(&path)?;
                self.validate_disk_bundle(&bundle)?;
                if path.file_name().and_then(|s|s.to_str())!=Some(format!("{}.addisk.json",bundle.id).as_str()) { return Err(FormatError::InvalidFormat("Disk bundle ID differs from its filename".into())); }
                bundles.push(bundle);
            }
        }
        Ok(bundles)
    }

    fn chunk_path(&self, hex_id: &str) -> PathBuf {
        let shard = &hex_id[..2.min(hex_id.len())];
        self.root.join("chunks").join(shard).join(hex_id)
    }

    /// Stores a plaintext chunk (deduplicated by BLAKE3), returning `(id, stored_len)`.
    pub fn put_chunk(&self, plaintext: &[u8]) -> Result<(String, u32)> {
        self.ensure_writable()?;
        if plaintext.len() > self.config.chunk_size { return Err(FormatError::InvalidFormat("Chunk exceeds the configured size".into())); }
        let hash: Hash = blake3::hash(plaintext);
        let hex_id = hash.to_hex().to_string();
        let path = self.chunk_path(&hex_id);

        if path.exists() {
            // Never let a new backup reference a deduplicated chunk that no longer decodes.
            let existing = self.get_chunk(&hex_id)?;
            if existing.len() != plaintext.len() { return Err(FormatError::InvalidFormat("Existing chunk length differs from new data".into())); }
            let meta = fs::metadata(&path)?;
            return Ok((hex_id, meta.len() as u32));
        }

        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }

        let compressed = zstd::bulk::compress(plaintext, 3)?;
        let payload = if self.config.encrypted {
            let key = self.key.ok_or(FormatError::Crypto)?;
            let cipher = XChaCha20Poly1305::new((&key).into());
            // Deterministic 24-byte nonce derived from BLAKE3(chunk_hash) for deduplicated AEAD
            let nonce_hash = blake3::keyed_hash(&key, hash.as_bytes());
            let nonce = XNonce::from_slice(&nonce_hash.as_bytes()[..24]);
            let mut out = Vec::with_capacity(24 + compressed.len() + 16);
            out.extend_from_slice(nonce.as_slice());
            let ct = cipher
                .encrypt(nonce, compressed.as_ref())
                .map_err(|_| FormatError::Crypto)?;
            out.extend_from_slice(&ct);
            out
        } else {
            compressed
        };

        let stored_len = payload.len() as u32;
        // Publish atomically so an interrupted write never leaves a partial chunk at its final name.
        let temporary = path.with_extension(format!("{}.tmp", Uuid::new_v4()));
        let result = (|| -> Result<()> {
            use std::io::Write;
            let mut file = fs::OpenOptions::new().write(true).create_new(true).open(&temporary)?;
            file.write_all(&payload)?; file.sync_all()?; drop(file);
            fs::rename(&temporary, &path)?; Ok(())
        })();
        if result.is_err() { let _ = fs::remove_file(&temporary); }
        result?;
        Ok((hex_id, stored_len))
    }

    /// Reads and verifies a chunk by its BLAKE3 hex ID.
    pub fn get_chunk(&self, hex_id: &str) -> Result<Vec<u8>> {
        self.check_current()?;
        version::validate_chunk_id(hex_id)?;
        let path = self.chunk_path(hex_id);
        let raw = fs::read(&path)?;

        let compressed = if self.config.encrypted {
            if raw.len() < 24 {
                return Err(FormatError::Crypto);
            }
            let key = self.key.ok_or(FormatError::Crypto)?;
            let cipher = XChaCha20Poly1305::new((&key).into());
            let nonce = XNonce::from_slice(&raw[..24]);
            cipher
                .decrypt(nonce, &raw[24..])
                .map_err(|_| FormatError::Crypto)?
        } else {
            raw
        };

        let plaintext = zstd::bulk::decompress(&compressed, self.config.chunk_size * 2)?;
        let actual = blake3::hash(&plaintext).to_hex().to_string();
        if actual != hex_id {
            return Err(FormatError::HashMismatch {
                expected: hex_id.to_string(),
                actual,
            });
        }
        Ok(plaintext)
    }

    pub fn write_snapshot(&self, manifest: &SnapshotManifest) -> Result<PathBuf> {
        self.ensure_writable()?;
        self.validate_snapshot(manifest)?;
        let filename = format!(
            "{}-{}.orsnap.json",
            manifest.created_at.format("%Y%m%dT%H%M%SZ"),
            manifest.id
        );
        let path = self.root.join("snapshots").join(filename);
        self.publish_record(&path,manifest)
    }

    pub fn list_snapshots(&self) -> Result<Vec<SnapshotManifest>> {
        self.check_current()?;
        let mut out = Vec::new();
        for entry in fs::read_dir(self.root.join("snapshots"))? {
            let entry = entry?;
            let path = entry.path();
            if path.extension().and_then(|s| s.to_str()) == Some("json") {
                let mut m: SnapshotManifest = self.decode_record(&path)?;
                self.validate_snapshot(&m)?;
                if self.config.format_version==LEGACY_FORMAT_VERSION { m.proof_of_boot=None; }
                out.push(m);
            }
        }
        let mut ids=HashSet::new();
        if out.iter().any(|s|!ids.insert(s.id)) { return Err(FormatError::InvalidFormat("Duplicate snapshot IDs".into())); }
        out.sort_by(|a, b| b.created_at.cmp(&a.created_at));
        Ok(out)
    }

    /// Chainless deletion: removes the specified snapshot and garbage-collects unreferenced chunks.
    pub fn delete_snapshot_and_gc(&self, id: Uuid) -> Result<usize> {
        self.ensure_writable()?;
        let snapshots=self.list_snapshots()?;
        if !snapshots.iter().any(|s|s.id==id) { return Err(FormatError::InvalidFormat(format!("Snapshot {id} not found; nothing was deleted"))); }
        let bundles=self.list_disk_bundles()?;
        for bundle in &bundles {
            for partition in &bundle.partitions {
                if !snapshots.iter().any(|s|s.id==partition.volume_snapshot_id) { return Err(FormatError::InvalidFormat("Retained disk bundle references a missing snapshot".into())); }
                if partition.volume_snapshot_id==id { return Err(FormatError::InvalidFormat("Snapshot is required by a retained whole-disk backup".into())); }
            }
        }
        for entry in fs::read_dir(self.root.join("snapshots"))? {
            let entry = entry?;
            let path = entry.path();
            if path.extension().and_then(|s| s.to_str()) == Some("json") {
                let m: SnapshotManifest = self.decode_record(&path)?;
                if m.id == id {
                    fs::remove_file(&path)?;
                    break;
                }
            }
        }

        let mut referenced = HashSet::new();
        for snap in self.list_snapshots()? {
            for part in snap.partitions {
                for chunk in part.chunks {
                    referenced.insert(chunk.id);
                }
            }
        }

        let mut removed = 0usize;
        let chunks_dir = self.root.join("chunks");
        if chunks_dir.exists() {
            for shard in fs::read_dir(chunks_dir)? {
                let shard = shard?;
                if shard.path().is_dir() {
                    for blob in fs::read_dir(shard.path())? {
                        let blob = blob?;
                        if let Some(name) = blob.file_name().to_str() {
                            if !referenced.contains(name) {
                                fs::remove_file(blob.path())?;
                                removed += 1;
                            }
                        }
                    }
                }
            }
        }
        Ok(removed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_encrypted_chunk_and_chainless_gc() {
        let dir = std::env::temp_dir().join(format!("orimg-test-{}", Uuid::new_v4()));
        let key = [42u8; 32];
        let repo = Repository::init(&dir, true, Some(key)).unwrap();

        let data = b"Snapgeist chainless backup block".repeat(100);
        let (cid, _) = repo.put_chunk(&data).unwrap();
        let recovered = repo.get_chunk(&cid).unwrap();
        assert_eq!(data.as_slice(), recovered.as_slice());

        let m1 = SnapshotManifest {
            format_version: CURRENT_FORMAT_VERSION,
            id: Uuid::new_v4(),
            created_at: Utc::now(),
            hostname: "TEST-PC".into(),
            kind: SnapshotKind::Partition,
            disk_model: Some("NVMe 1TB".into()),
            disk_size_bytes: data.len() as u64,
            partitions: vec![PartitionSnapshot {
                index: 1,
                label: Some("Windows".into()),
                filesystem: "NTFS".into(),
                total_bytes: data.len() as u64,
                used_bytes: data.len() as u64,
                chunks: vec![ChunkRef {
                    id: cid.clone(),
                    offset: 0,
                    plain_len: data.len() as u32,
                    stored_len: 100,
                }],
            }],
            total_plain_bytes: data.len() as u64,
            total_stored_bytes: 100,
            verified_at: None,
            proof_of_boot: None,
        };
        let mut m2 = m1.clone();
        m2.id = Uuid::new_v4();

        repo.write_snapshot(&m1).unwrap();
        repo.write_snapshot(&m2).unwrap();

        // Delete m1: chunk must still exist because m2 references it
        let removed_first = repo.delete_snapshot_and_gc(m1.id).unwrap();
        assert_eq!(removed_first, 0);
        assert_eq!(repo.get_chunk(&cid).unwrap(), data);

        // Delete m2: chunk is now unreferenced and collected
        let removed_second = repo.delete_snapshot_and_gc(m2.id).unwrap();
        assert_eq!(removed_second, 1);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn passphrase_kdf_repo_rejects_wrong_passphrase_and_insecure_test_key() {
        let dir = std::env::temp_dir().join(format!("adimg-kdf-{}", Uuid::new_v4()));
        let repo = Repository::init_with_passphrase(&dir, "correct-horse-battery-staple").unwrap();
        let secret = b"sensitive-windows-system-volume-sector-data".repeat(20);
        let (cid, _) = repo.put_chunk(&secret).unwrap();

        // Correct passphrase succeeds
        let ok_reader = Repository::open_with_passphrase(&dir, "correct-horse-battery-staple").unwrap();
        assert_eq!(ok_reader.get_chunk(&cid).unwrap(), secret);

        // Wrong passphrase fails
        let wrong_reader = Repository::open_with_passphrase(&dir, "wrong-password").unwrap();
        assert!(matches!(wrong_reader.get_chunk(&cid), Err(FormatError::Crypto)));

        // Built-in insecure test key CANNOT open a passphrase-protected repo
        let insecure_test_key = [0x4Fu8; 32];
        let test_key_reader = Repository::open(&dir, Some(insecure_test_key)).unwrap();
        assert!(matches!(test_key_reader.get_chunk(&cid), Err(FormatError::Crypto)));

        let _ = fs::remove_dir_all(&dir);
    }
}
