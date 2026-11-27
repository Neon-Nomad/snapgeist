//! Platform-independent disk topology: geometry, device identity, volume-to-disk
//! extents and boot-sector classification. Windows queries fill these types; the
//! engine's capture/restore planning consumes them, so the planning rules are
//! testable without elevated access to real devices.
use crate::{DiskError, Result};
use serde::{Deserialize, Serialize};

/// Capacity and logical sector size reported by the storage stack (never inferred from partitions).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiskGeometry {
    pub length_bytes: u64,
    pub logical_sector_size: u32,
}

impl DiskGeometry {
    pub fn validate(&self) -> Result<()> {
        if !matches!(self.logical_sector_size, 512 | 4096) {
            return Err(DiskError::VolumeError(format!("Unsupported logical sector size {} bytes", self.logical_sector_size)));
        }
        if self.length_bytes == 0 || self.length_bytes % self.logical_sector_size as u64 != 0 {
            return Err(DiskError::VolumeError(format!("Disk length {} is not a whole number of {}-byte sectors", self.length_bytes, self.logical_sector_size)));
        }
        Ok(())
    }
}

/// Stable identity of a physical disk, compared again on the open write handle
/// immediately before a destructive restore. Drive letters are never part of identity.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiskIdentity {
    pub disk_number: u32,
    pub geometry: DiskGeometry,
    pub vendor: Option<String>,
    pub product: Option<String>,
    pub serial: Option<String>,
    /// "GPT", "MBR" or "RAW"; `None` when the handle lacked read access to the layout.
    pub partition_style: Option<String>,
    /// GPT disk GUID or MBR signature (hex).
    pub layout_signature: Option<String>,
}

impl DiskIdentity {
    /// Errors unless `current` describes exactly the same device and layout as `self`.
    pub fn ensure_unchanged(&self, current: &DiskIdentity) -> Result<()> {
        if self != current {
            return Err(DiskError::VolumeError(format!(
                "SAFETY BLOCK: destination disk identity changed between preflight and write (expected {self:?}, found {current:?}); nothing was written."
            )));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VolumeExtent {
    pub disk_number: u32,
    pub offset_bytes: u64,
    pub length_bytes: u64,
}

/// A Windows volume, identified by its `\\?\Volume{GUID}\` path rather than a drive letter.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VolumeRecord {
    pub guid_path: String,
    pub mount_points: Vec<String>,
    /// File system reported by Windows for the mounted volume (`None` if unrecognized/RAW).
    pub filesystem: Option<String>,
    pub extents: Vec<VolumeExtent>,
}

impl VolumeRecord {
    pub fn touches_disk(&self, disk_number: u32) -> bool { self.extents.iter().any(|e| e.disk_number == disk_number) }
}

/// On-disk signature of a partition's first sector, read from the raw partition
/// (not the volume device, which would present decrypted BitLocker contents).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum BootSectorKind { Ntfs, Refs, Fat, ExFat, BitLocker, Blank, Unknown }

pub fn classify_boot_sector(sector: &[u8]) -> BootSectorKind {
    if sector.len() < 512 { return BootSectorKind::Unknown; }
    if sector[..512].iter().all(|&b| b == 0) { return BootSectorKind::Blank; }
    let oem = &sector[3..11];
    if oem == b"-FVE-FS-" { return BootSectorKind::BitLocker; }
    if oem == b"NTFS    " { return BootSectorKind::Ntfs; }
    if oem == b"EXFAT   " { return BootSectorKind::ExFat; }
    if &sector[3..7] == b"ReFS" { return BootSectorKind::Refs; }
    if &sector[82..87] == b"FAT32" || &sector[54..57] == b"FAT" { return BootSectorKind::Fat; }
    BootSectorKind::Unknown
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sector_with(at: usize, bytes: &[u8]) -> Vec<u8> { let mut s = vec![0xEBu8; 512]; s[at..at + bytes.len()].copy_from_slice(bytes); s }

    #[test]
    fn boot_sectors_are_classified_including_bitlocker() {
        assert_eq!(classify_boot_sector(&sector_with(3, b"NTFS    ")), BootSectorKind::Ntfs);
        assert_eq!(classify_boot_sector(&sector_with(3, b"-FVE-FS-")), BootSectorKind::BitLocker);
        assert_eq!(classify_boot_sector(&sector_with(82, b"FAT32   ")), BootSectorKind::Fat);
        assert_eq!(classify_boot_sector(&sector_with(3, b"EXFAT   ")), BootSectorKind::ExFat);
        assert_eq!(classify_boot_sector(&sector_with(3, b"ReFS\0\0\0\0")), BootSectorKind::Refs);
        assert_eq!(classify_boot_sector(&[0u8; 512]), BootSectorKind::Blank);
        assert_eq!(classify_boot_sector(&[0x11u8; 512]), BootSectorKind::Unknown);
        assert_eq!(classify_boot_sector(&[0u8; 100]), BootSectorKind::Unknown);
    }

    #[test]
    fn geometry_requires_supported_whole_sectors() {
        assert!(DiskGeometry { length_bytes: 1 << 20, logical_sector_size: 512 }.validate().is_ok());
        assert!(DiskGeometry { length_bytes: 1 << 20, logical_sector_size: 4096 }.validate().is_ok());
        assert!(DiskGeometry { length_bytes: (1 << 20) + 512, logical_sector_size: 4096 }.validate().is_err());
        assert!(DiskGeometry { length_bytes: 1 << 20, logical_sector_size: 520 }.validate().is_err());
        assert!(DiskGeometry { length_bytes: 0, logical_sector_size: 512 }.validate().is_err());
    }

    #[test]
    fn identity_change_is_a_safety_block() {
        let a = DiskIdentity { disk_number: 3, geometry: DiskGeometry { length_bytes: 1 << 30, logical_sector_size: 512 }, vendor: None, product: Some("Virtual Disk".into()), serial: Some("ABC".into()), partition_style: Some("GPT".into()), layout_signature: Some("guid".into()) };
        assert!(a.ensure_unchanged(&a.clone()).is_ok());
        let mut swapped = a.clone(); swapped.serial = Some("XYZ".into());
        assert!(a.ensure_unchanged(&swapped).is_err());
        let mut resized = a.clone(); resized.geometry.length_bytes += 512;
        assert!(a.ensure_unchanged(&resized).is_err());
    }
}
