//! Cross-platform disk, partition, VSS, and SMART health abstraction.
//! Windows-first implementation with clean traits for Linux/macOS backends.

use serde::{Deserialize, Serialize};
use thiserror::Error;

pub mod topology;
pub mod windows_vss;
#[cfg(windows)]
pub mod windows_topology;

#[derive(Debug, Error)]
pub enum DiskError {
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("Platform operation unsupported: {0}")]
    Unsupported(&'static str),
    #[error("VSS snapshot failed: {0}")]
    VssFailed(String),
    #[error("Volume/disk operation failed: {0}")]
    VolumeError(String),
}

pub type Result<T> = std::result::Result<T, DiskError>;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub enum PartitionTable {
    Gpt,
    Mbr,
    Raw,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PartitionInfo {
    pub index: u32,
    pub drive_letter: Option<String>,
    pub label: Option<String>,
    pub filesystem: String,
    pub offset_bytes: u64,
    pub total_bytes: u64,
    pub used_bytes: u64,
    pub is_boot: bool,
    pub is_system: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SmartHealth {
    pub healthy: bool,
    pub temperature_c: Option<u32>,
    pub wear_level_pct: Option<u8>,
    pub power_on_hours: Option<u64>,
    pub summary: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DiskInfo {
    pub id: String,
    pub model: String,
    pub serial: Option<String>,
    pub size_bytes: u64,
    pub table: PartitionTable,
    pub partitions: Vec<PartitionInfo>,
    pub smart: SmartHealth,
}

/// Active Volume Shadow Copy handle (Windows VSS or Linux LVM/Btrfs/ZFS snapshot).
pub struct ShadowSnapshot {
    pub id: String,
    pub device_path: String,
    /// Volume the shadow was taken of, as reported by VSS (a `Volume{GUID}` path).
    pub original_volume: String,
}

pub trait DiskProvider: Send + Sync {
    fn list_disks(&self) -> Result<Vec<DiskInfo>>;
    fn create_shadow_snapshot(&self, volume: &str) -> Result<ShadowSnapshot>;
    fn release_shadow_snapshot(&self, snapshot: ShadowSnapshot) -> Result<()>;
}

/// Default provider returning simulated hardware when running without elevated raw-disk privileges.
pub struct MockDiskProvider;

impl DiskProvider for MockDiskProvider {
    fn list_disks(&self) -> Result<Vec<DiskInfo>> {
        Ok(vec![DiskInfo {
            id: r"\\.\PhysicalDrive0".into(),
            model: "NVMe Samsung SSD 990 PRO 2TB".into(),
            serial: Some("S6Z2NJ0T100001".into()),
            size_bytes: 2_000_398_934_016,
            table: PartitionTable::Gpt,
            partitions: vec![
                PartitionInfo {
                    index: 1,
                    drive_letter: None,
                    label: Some("EFI System".into()),
                    filesystem: "FAT32".into(),
                    offset_bytes: 1_048_576,
                    total_bytes: 272_629_760,
                    used_bytes: 42_000_000,
                    is_boot: true,
                    is_system: true,
                },
                PartitionInfo {
                    index: 2,
                    drive_letter: Some("C:".into()),
                    label: Some("Windows".into()),
                    filesystem: "NTFS".into(),
                    offset_bytes: 290_455_552,
                    total_bytes: 1_999_000_000_000,
                    used_bytes: 486_200_000_000,
                    is_boot: false,
                    is_system: true,
                },
            ],
            smart: SmartHealth {
                healthy: true,
                temperature_c: Some(38),
                wear_level_pct: Some(2),
                power_on_hours: Some(1420),
                summary: "Healthy (98% life remaining, 38°C)".into(),
            },
        }])
    }

    fn create_shadow_snapshot(&self, volume: &str) -> Result<ShadowSnapshot> {
        Ok(ShadowSnapshot {
            id: "mock-vss-001".into(),
            device_path: volume.to_string(),
            original_volume: volume.to_string(),
        })
    }

    fn release_shadow_snapshot(&self, _snapshot: ShadowSnapshot) -> Result<()> {
        Ok(())
    }
}
