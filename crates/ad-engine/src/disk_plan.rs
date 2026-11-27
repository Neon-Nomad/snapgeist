//! Whole-disk capture and restore planning. Pure functions over real device facts
//! (geometry, partition layout, volume extents, boot-sector signatures) so every
//! safety rule is unit-testable without privileged access to physical disks.
//!
//! Capture rule: each partition is mapped to the Windows volume whose single disk extent
//! matches it exactly; nothing is chosen by drive letter or partition size. Restore rule:
//! the destination's real capacity is checked against the complete layout before any write.
use crate::gpt::{relocate_gpt_for_disk, EFI_SYSTEM_TYPE_GUID, MICROSOFT_RESERVED_GUID};
use crate::{EngineError, Result};
use ad_disk::topology::{BootSectorKind, DiskGeometry, VolumeRecord};
use ad_format::{validate_captured_gpt, GptEntry, RawGptBackup, WholeDiskBundle};
use std::collections::HashMap;
use uuid::Uuid;

/// The whole-disk v2 encoding stores 512-byte-sector GPT captures only.
pub const BUNDLE_SECTOR_BYTES: u64 = 512;

fn refused(message: impl Into<String>) -> EngineError { EngineError::Refused(message.into()) }

/// A partition as reported by `IOCTL_DISK_GET_DRIVE_LAYOUT_EX`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LayoutPartition {
    pub partition_number: u32,
    pub offset_bytes: u64,
    pub length_bytes: u64,
    pub gpt_type_guid: Uuid,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CaptureMethod {
    /// VSS shadow of exactly this volume (by `\\?\Volume{GUID}\` path), allocated clusters only.
    ShadowCopy { volume_guid_path: String },
    /// Exact copy of every partition byte, used only where no file system is writing it
    /// or for the small EFI system partition, which VSS cannot shadow.
    RawCopy { reason: String },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PartitionCapturePlan {
    pub partition: LayoutPartition,
    pub method: CaptureMethod,
}

fn checked_end(offset: u64, length: u64) -> Result<u64> {
    offset.checked_add(length).ok_or_else(|| refused("Partition extent overflows"))
}

/// Checks the reported partitions against the disk's real capacity and sector size.
pub fn validate_layout_against_geometry(geometry: &DiskGeometry, partitions: &[LayoutPartition]) -> Result<()> {
    geometry.validate()?;
    if geometry.logical_sector_size as u64 != BUNDLE_SECTOR_BYTES {
        return Err(refused(format!(
            "Disk uses {}-byte logical sectors (4Kn). The whole-disk format stores 512-byte-sector GPT captures only; refusing before reading any partition.",
            geometry.logical_sector_size)));
    }
    if geometry.length_bytes < 68 * BUNDLE_SECTOR_BYTES { return Err(refused("Disk is too small to hold a GPT")); }
    let usable_end = geometry.length_bytes - 33 * BUNDLE_SECTOR_BYTES;
    let mut extents = Vec::with_capacity(partitions.len());
    for p in partitions {
        let end = checked_end(p.offset_bytes, p.length_bytes)?;
        if p.length_bytes == 0 || p.offset_bytes % BUNDLE_SECTOR_BYTES != 0 || p.length_bytes % BUNDLE_SECTOR_BYTES != 0 {
            return Err(refused(format!("Partition {} is not aligned to whole 512-byte sectors", p.partition_number)));
        }
        if p.offset_bytes < 34 * BUNDLE_SECTOR_BYTES || end > usable_end {
            return Err(refused(format!("Partition {} ({}..{}) lies outside the disk's usable range (disk is {} bytes)", p.partition_number, p.offset_bytes, end, geometry.length_bytes)));
        }
        extents.push((p.offset_bytes, end));
    }
    extents.sort_unstable();
    if extents.windows(2).any(|w| w[0].1 > w[1].0) { return Err(refused("Partitions overlap")); }
    Ok(())
}

/// The layout Windows reports must be the layout in the captured GPT sectors.
pub fn check_layout_matches_gpt(entries: &[GptEntry], partitions: &[LayoutPartition]) -> Result<()> {
    if entries.len() != partitions.len() {
        return Err(refused(format!("Captured GPT has {} partitions but Windows reports {}", entries.len(), partitions.len())));
    }
    for p in partitions {
        let entry = entries.iter().find(|e| e.offset_bytes() == p.offset_bytes && e.length_bytes() == p.length_bytes)
            .ok_or_else(|| refused(format!("Partition {} reported by Windows is not in the captured GPT", p.partition_number)))?;
        if entry.type_guid != p.gpt_type_guid { return Err(refused(format!("Partition {} type differs from the captured GPT", p.partition_number))); }
    }
    Ok(())
}

/// Decides how to capture every partition of `disk_number`, or refuses the whole disk.
/// `probe` reads a partition's first raw sector (not through its volume).
pub fn plan_disk_capture(
    disk_number: u32,
    geometry: &DiskGeometry,
    partition_style: &str,
    partitions: &[LayoutPartition],
    volumes: &[VolumeRecord],
    probe: &mut dyn FnMut(&LayoutPartition) -> Result<BootSectorKind>,
) -> Result<Vec<PartitionCapturePlan>> {
    if partition_style != "GPT" { return Err(refused(format!("Whole-disk backup supports GPT disks only; disk {disk_number} is {partition_style}"))); }
    validate_layout_against_geometry(geometry, partitions)?;
    let esp = Uuid::parse_str(EFI_SYSTEM_TYPE_GUID).unwrap();
    let msr = Uuid::parse_str(MICROSOFT_RESERVED_GUID).unwrap();

    // Map volumes to partitions by exact extent; anything else is ambiguous.
    let mut by_partition: HashMap<u32, &VolumeRecord> = HashMap::new();
    for volume in volumes.iter().filter(|v| v.touches_disk(disk_number)) {
        if volume.extents.len() != 1 {
            return Err(refused(format!("Volume {} spans {} disk extents (dynamic, spanned, mirrored or Storage Spaces); this is not supported", volume.guid_path, volume.extents.len())));
        }
        let extent = &volume.extents[0];
        let mut matches = partitions.iter().filter(|p| p.offset_bytes == extent.offset_bytes && p.length_bytes == extent.length_bytes);
        let partition = matches.next().ok_or_else(|| refused(format!(
            "Volume {} occupies bytes {}..+{} of disk {}, which is not exactly one partition; volume mapping is ambiguous",
            volume.guid_path, extent.offset_bytes, extent.length_bytes, disk_number)))?;
        if by_partition.insert(partition.partition_number, volume).is_some() {
            return Err(refused(format!("More than one volume claims partition {}", partition.partition_number)));
        }
    }

    let mut plan = Vec::with_capacity(partitions.len());
    for p in partitions {
        let kind = probe(p)?;
        let n = p.partition_number;
        if kind == BootSectorKind::BitLocker {
            return Err(refused(format!(
                "Partition {n} is BitLocker-encrypted. Encrypted partitions are not captured yet (a shadow copy would store decrypted data; a raw copy of a live volume is not consistent). Nothing was backed up.")));
        }
        let volume = by_partition.get(&n);
        let filesystem = volume.and_then(|v| v.filesystem.as_deref()).map(str::to_ascii_uppercase);
        let method = match (volume, filesystem.as_deref(), kind) {
            (Some(v), Some("NTFS"), BootSectorKind::Ntfs) | (Some(v), Some("REFS"), BootSectorKind::Refs) =>
                CaptureMethod::ShadowCopy { volume_guid_path: v.guid_path.clone() },
            (Some(_), Some("FAT" | "FAT32" | "EXFAT") | None, BootSectorKind::Fat | BootSectorKind::ExFat) if p.gpt_type_guid == esp =>
                CaptureMethod::RawCopy { reason: "EFI system partition (FAT cannot be shadow-copied; small and rarely written)".into() },
            (Some(v), Some(fs @ ("FAT" | "FAT32" | "EXFAT")), _) =>
                return Err(refused(format!("Partition {n} holds a mounted {fs} data volume ({}), which cannot be captured consistently", v.mount_points.join(", ")))),
            (Some(_), None, BootSectorKind::Blank | BootSectorKind::Unknown) =>
                CaptureMethod::RawCopy { reason: "volume has no mounted file system".into() },
            (Some(v), fs, kind) =>
                return Err(refused(format!("Partition {n}: Windows reports file system {fs:?} for {} but its first sector is {kind:?}; refusing an ambiguous capture", v.guid_path))),
            (None, _, BootSectorKind::Fat | BootSectorKind::ExFat) if p.gpt_type_guid == esp =>
                CaptureMethod::RawCopy { reason: "EFI system partition (FAT cannot be shadow-copied; small and rarely written)".into() },
            (None, _, kind @ (BootSectorKind::Ntfs | BootSectorKind::Refs | BootSectorKind::Fat | BootSectorKind::ExFat)) =>
                return Err(refused(format!("Partition {n} contains a {kind:?} file system but no Windows volume maps to it exactly; cannot confirm it is not in use, so the volume mapping is ambiguous"))),
            (None, _, _) if p.gpt_type_guid == msr =>
                CaptureMethod::RawCopy { reason: "Microsoft reserved partition (no file system)".into() },
            (None, _, _) =>
                CaptureMethod::RawCopy { reason: "no file system and no Windows volume on this partition".into() },
        };
        plan.push(PartitionCapturePlan { partition: p.clone(), method });
    }
    Ok(plan)
}

#[derive(Debug, Clone)]
pub struct DiskRestorePlan {
    /// GPT sectors to write, re-targeted to the destination's capacity.
    pub raw_gpt: RawGptBackup,
    pub destination_bytes: u64,
    pub required_bytes: u64,
}

/// Smallest destination that holds every captured partition plus both GPT copies.
pub fn required_destination_bytes(raw: &RawGptBackup) -> Result<u64> {
    let entries = validate_captured_gpt(raw)?;
    let first_usable = u64::from_le_bytes(raw.first_34_sectors[512 + 40..512 + 48].try_into().unwrap());
    let needed_last_usable = entries.iter().map(|e| e.last_lba).max().unwrap_or(0).max(first_usable);
    let sectors = needed_last_usable.checked_add(34).ok_or_else(|| refused("Disk size overflow"))?.max(68);
    sectors.checked_mul(BUNDLE_SECTOR_BYTES).ok_or_else(|| refused("Disk size overflow"))
}

/// Validates a destination of the given real geometry for `bundle`, before any write.
pub fn plan_disk_restore(bundle: &WholeDiskBundle, destination: &DiskGeometry) -> Result<DiskRestorePlan> {
    destination.validate()?;
    if destination.logical_sector_size as u64 != BUNDLE_SECTOR_BYTES {
        return Err(refused(format!("Destination uses {}-byte logical sectors; this backup's GPT uses 512-byte sectors. Nothing was written.", destination.logical_sector_size)));
    }
    let required = required_destination_bytes(&bundle.raw_gpt)?;
    if destination.length_bytes < required {
        return Err(EngineError::DestinationTooSmall { required, available: destination.length_bytes });
    }
    let raw_gpt = relocate_gpt_for_disk(&bundle.raw_gpt, destination.length_bytes);
    let before = validate_captured_gpt(&bundle.raw_gpt)?;
    let after = validate_captured_gpt(&raw_gpt)?;
    if before != after { return Err(refused("Internal error: re-targeted GPT changed partition entries")); }
    Ok(DiskRestorePlan { raw_gpt, destination_bytes: destination.length_bytes, required_bytes: required })
}
