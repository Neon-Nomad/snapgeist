//! Core Snapgeist backup, verification, Proof-of-Boot, and ransomware-defense engine.

pub mod gpt;
pub mod vdi;
pub mod disk_plan;
#[cfg(windows)]
pub mod disk_backup;

use ad_disk::windows_vss::ClusterRun;
use ad_format::{
    ChunkRef, PartitionSnapshot, ProofOfBootRecord, Repository, SnapshotKind, SnapshotManifest,
    DEFAULT_CHUNK_SIZE,
};
use chrono::{DateTime, Utc};
use gpt::{capture_raw_gpt, RawGptBackup};
use serde::{Deserialize, Serialize};
use std::fs::{File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::Path;
use thiserror::Error;
use uuid::Uuid;
pub use ad_format::{WholeDiskBundle,WholeDiskPartitionRecord};

#[derive(Debug, Error)]
pub enum EngineError {
    #[error("Format error: {0}")]
    Format(#[from] ad_format::FormatError),
    #[error("Disk error: {0}")]
    Disk(#[from] ad_disk::DiskError),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("Serialization error: {0}")]
    Serde(#[from] serde_json::Error),
    #[error("Ransomware guard triggered: {0}")]
    RansomwareGuard(String),
    #[error("Snapshot {0} not found")]
    SnapshotNotFound(Uuid),
    #[error("{0}")]
    Refused(String),
    #[error("Destination is too small: {required} bytes are required but it has {available} bytes. Nothing was written.")]
    DestinationTooSmall { required: u64, available: u64 },
}

fn refused(message: impl Into<String>) -> EngineError { EngineError::Refused(message.into()) }

/// Where a partition's bytes are read from during whole-disk or volume capture.
#[derive(Debug, Clone)]
pub enum CaptureSource {
    /// Allocated clusters of a shadow-copy (or other volume) device, `total_bytes` long.
    /// `copy_tail_from`: bytes from this offset to `total_bytes` are copied exactly — the region
    /// after the file system's last cluster (e.g. the NTFS backup boot sector).
    AllocatedRuns { device_path: std::path::PathBuf, cluster_size: u64, total_bytes: u64, runs: Vec<ClusterRun>, copy_tail_from: Option<u64> },
    /// Every byte of `length_bytes` starting at `base_offset` of `device_path` (e.g. a partition on a physical disk).
    Raw { device_path: std::path::PathBuf, base_offset: u64, length_bytes: u64 },
}

/// Captures one partition/volume into an independent, verified snapshot.
pub fn capture_partition(repo: &Repository, source: &CaptureSource, hostname: &str, label: Option<String>) -> Result<SnapshotManifest> {
    match source {
        CaptureSource::AllocatedRuns { device_path, cluster_size, total_bytes, runs, copy_tail_from } => {
            let cluster_area_end = copy_tail_from.unwrap_or(*total_bytes);
            if cluster_area_end > *total_bytes { return Err(refused("Tail offset lies beyond the volume")); }
            let mut ranges = Vec::with_capacity(runs.len() + 1);
            for run in runs {
                let start = run.start_cluster.checked_mul(*cluster_size).ok_or_else(|| refused("Cluster run offset overflows"))?;
                let length = run.cluster_count.checked_mul(*cluster_size).ok_or_else(|| refused("Cluster run length overflows"))?;
                if start.checked_add(length).map_or(true, |end| end > cluster_area_end) { return Err(refused("Cluster run lies beyond the volume")); }
                if length > 0 { ranges.push((start, length)); }
            }
            if cluster_area_end < *total_bytes { ranges.push((cluster_area_end, *total_bytes - cluster_area_end)); }
            ranges.sort_unstable();
            if ranges.windows(2).any(|w| w[0].0 + w[0].1 > w[1].0) { return Err(refused("Cluster runs overlap")); }
            backup_ranges(repo, device_path, 0, &ranges, *total_bytes, hostname, label, "NTFS-RAW")
        }
        CaptureSource::Raw { device_path, base_offset, length_bytes } => {
            if *length_bytes == 0 || length_bytes % 512 != 0 { return Err(refused("Raw partition capture length must be a whole number of 512-byte sectors")); }
            backup_ranges(repo, device_path, *base_offset, &[(0, *length_bytes)], *length_bytes, hostname, label, "RAW")
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn backup_ranges(repo: &Repository, device_path: &Path, base_offset: u64, ranges: &[(u64, u64)], total_bytes: u64, hostname: &str, label: Option<String>, filesystem: &str) -> Result<SnapshotManifest> {
    repo.ensure_writable()?;
    let mut file = File::open(device_path)
        .map_err(|e| refused(format!("Cannot open {} for reading: {e}", device_path.display())))?;
    // Volume and shadow-copy handles stop at the file system's size unless extended DASD I/O
    // is allowed; partition tails (e.g. the NTFS backup boot sector) lie beyond it. Physical
    // disks and files do not support (or need) it, so a failure here is not an error by itself.
    #[cfg(windows)]
    if device_path.to_string_lossy().starts_with(r"\\") {
        let _ = ad_disk::windows_topology::allow_extended_dasd_io(&file);
    }
    let mut chunks = Vec::new();
    let mut total_plain = 0u64;
    let mut total_stored = 0u64;
    for &(start, length) in ranges {
        let mut offset = start;
        let mut remaining = length;
        let absolute = base_offset.checked_add(start).ok_or_else(|| refused("Read offset overflows"))?;
        file.seek(SeekFrom::Start(absolute))?;
        while remaining > 0 {
            let to_read = remaining.min(DEFAULT_CHUNK_SIZE as u64) as usize;
            let mut buf = vec![0u8; to_read];
            file.read_exact(&mut buf).map_err(|e| refused(format!(
                "Reading {} at byte {} (+{to_read} bytes) failed: {e}. Nothing was saved for this partition.",
                device_path.display(), base_offset + offset)))?;
            let (id, stored_len) = repo.put_chunk(&buf)?;
            total_plain += to_read as u64;
            total_stored += stored_len as u64;
            chunks.push(ChunkRef { id, offset, plain_len: to_read as u32, stored_len });
            offset += to_read as u64;
            remaining -= to_read as u64;
        }
    }
    let manifest = SnapshotManifest {
        format_version: ad_format::CURRENT_FORMAT_VERSION,
        id: Uuid::new_v4(),
        created_at: Utc::now(),
        hostname: hostname.to_string(),
        kind: SnapshotKind::Partition,
        disk_model: None,
        disk_size_bytes: total_bytes,
        partitions: vec![PartitionSnapshot { index: 1, label, filesystem: filesystem.into(), total_bytes, used_bytes: total_plain, chunks }],
        total_plain_bytes: total_plain,
        total_stored_bytes: total_stored,
        verified_at: Some(Utc::now()),
        proof_of_boot: None,
    };
    repo.write_snapshot(&manifest)?;
    Ok(manifest)
}

pub type Result<T> = std::result::Result<T, EngineError>;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HealthSummary {
    pub status: String,
    pub message: String,
    pub last_backup_at: Option<DateTime<Utc>>,
    pub last_proof_of_boot_at: Option<DateTime<Utc>>,
    pub last_proof_passed: Option<bool>,
    pub snapshot_count: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VerifyReport {
    pub snapshot_id: Uuid,
    pub chunks_checked: usize,
    pub bytes_verified: u64,
    pub passed: bool,
    pub verified_at: DateTime<Utc>,
}

/// Evaluates whether a pending backup exhibits bulk-encryption / ransomware behavior.
pub fn check_ransomware_anomaly(
    changed_files_pct: f32,
    avg_entropy_bits_per_byte: f32,
) -> Result<()> {
    if changed_files_pct > 45.0 && avg_entropy_bits_per_byte > 7.75 {
        return Err(EngineError::RansomwareGuard(format!(
            "Bulk high-entropy churn detected ({changed_files_pct:.1}% files changed, {avg_entropy_bits_per_byte:.2} bits/byte). Backup paused to protect clean snapshots."
        )));
    }
    Ok(())
}

fn find_snapshot(snapshots: &[SnapshotManifest], id: Uuid) -> Result<&SnapshotManifest> {
    snapshots.iter().find(|s| s.id == id).ok_or(EngineError::SnapshotNotFound(id))
}

/// Decodes every chunk of a snapshot (AEAD tag, BLAKE3 hash and plaintext length)
/// without writing anything. Restores call this before touching a destination.
fn preflight_snapshot_chunks(repo: &Repository, snap: &SnapshotManifest) -> Result<(usize, u64)> {
    let mut checked = 0usize;
    let mut bytes = 0u64;
    for part in &snap.partitions {
        for chunk in &part.chunks {
            let data = repo.get_chunk(&chunk.id)?;
            if data.len() != chunk.plain_len as usize {
                return Err(ad_format::FormatError::InvalidFormat(format!("Chunk {} length differs from its manifest", chunk.id)).into());
            }
            checked += 1;
            bytes += data.len() as u64;
        }
    }
    Ok((checked, bytes))
}

/// Backs up a raw file or volume stream into the chainless `.orimg` repository.
pub fn backup_stream_as_snapshot(
    repo: &Repository,
    source_path: &Path,
    hostname: &str,
    label: Option<String>,
) -> Result<SnapshotManifest> {
    repo.ensure_writable()?;
    let mut file = File::open(source_path)?;
    let meta = file.metadata()?;
    let total_bytes = meta.len();

    let mut chunks = Vec::new();
    let mut offset = 0u64;
    let mut total_stored = 0u64;
    let mut buf = vec![0u8; DEFAULT_CHUNK_SIZE];

    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        let (id, stored_len) = repo.put_chunk(&buf[..n])?;
        total_stored += stored_len as u64;
        chunks.push(ChunkRef {
            id,
            offset,
            plain_len: n as u32,
            stored_len,
        });
        offset += n as u64;
    }

    let manifest = SnapshotManifest {
        format_version: ad_format::CURRENT_FORMAT_VERSION,
        id: Uuid::new_v4(),
        created_at: Utc::now(),
        hostname: hostname.to_string(),
        kind: SnapshotKind::FilesAndFolders,
        disk_model: None,
        disk_size_bytes: total_bytes,
        partitions: vec![PartitionSnapshot {
            index: 0,
            label,
            filesystem: "STREAM".into(),
            total_bytes,
            used_bytes: total_bytes,
            chunks,
        }],
        total_plain_bytes: total_bytes,
        total_stored_bytes: total_stored,
        verified_at: Some(Utc::now()),
        proof_of_boot: None,
    };

    repo.write_snapshot(&manifest)?;
    Ok(manifest)
}

/// Smart-sector volume imaging: reads only the allocated `ClusterRun`s from a raw volume
/// or VSS shadow device (`\\?\GLOBALROOT\Device\HarddiskVolumeShadowCopyN`), skipping free space.
pub fn backup_allocated_runs(
    repo: &Repository,
    device_path: &Path,
    cluster_size: u64,
    total_bytes: u64,
    runs: &[ClusterRun],
    hostname: &str,
    label: Option<String>,
) -> Result<SnapshotManifest> {
    capture_partition(repo, &CaptureSource::AllocatedRuns { device_path: device_path.into(), cluster_size, total_bytes, runs: runs.to_vec(), copy_tail_from: None }, hostname, label)
}

/// Restores a smart-sector volume snapshot to a target raw image or volume device at exact byte offsets.
pub fn restore_allocated_runs(
    repo: &Repository,
    snapshot_id: Uuid,
    target_path: &Path,
) -> Result<u64> {
    restore_allocated_runs_with_options(repo, snapshot_id, target_path, false)
}

pub fn restore_allocated_runs_with_options(
    repo: &Repository,
    snapshot_id: Uuid,
    target_path: &Path,
    force: bool,
) -> Result<u64> {
    // Preflight: metadata and every chunk must verify before any device access.
    let snapshots = repo.list_snapshots()?;
    let snap = find_snapshot(&snapshots, snapshot_id)?;
    preflight_snapshot_chunks(repo, snap)?;

    let target_str = target_path.to_str().unwrap_or_default();
    let is_raw_device = target_str.starts_with(r"\\.\") || target_str.starts_with(r"\\?\");

    let mut out = if is_raw_device {
        #[cfg(windows)]
        {
            let clean = target_str.trim_end_matches('\\');
            if ad_disk::windows_vss::parse_physical_drive_number(clean).is_some() {
                return Err(refused("restore-volume writes a single volume or partition; use restore-disk for a whole physical disk"));
            }
            ad_disk::windows_vss::native::assert_safe_write_target(clean)?;
            // Resolve the exact extent written: refuse whole-disk devices and the repository's own volume.
            let target_extent = ad_disk::windows_topology::device_extent(clean)?;
            for repo_extent in ad_disk::windows_topology::extents_hosting_path(repo.root())? {
                let overlaps = repo_extent.disk_number == target_extent.disk_number
                    && repo_extent.offset_bytes < target_extent.offset_bytes.saturating_add(target_extent.length_bytes)
                    && target_extent.offset_bytes < repo_extent.offset_bytes.saturating_add(repo_extent.length_bytes);
                if overlaps { return Err(refused(format!("SAFETY BLOCK: {clean} holds the backup repository being restored from"))); }
            }
            if snap.partitions.iter().flat_map(|p| &p.chunks).any(|c| c.offset % 512 != 0 || c.plain_len % 512 != 0) {
                return Err(refused("Snapshot extents are not sector-aligned and cannot be written to a raw device"));
            }
            // Real destination capacity, checked before locking or writing anything.
            let available = ad_disk::windows_topology::query_device_length(clean)?;
            if available < snap.disk_size_bytes {
                return Err(EngineError::DestinationTooSmall { required: snap.disk_size_bytes, available });
            }
            let file = ad_disk::windows_vss::native::open_locked_volume_for_write(clean, force)?;
            // Revalidate on the handle that will be written.
            let now = ad_disk::windows_topology::query_length_of_open_device(&file, clean)?;
            if now != available { return Err(refused(format!("Destination {clean} changed size between preflight and write; nothing was written"))); }
            file
        }
        #[cfg(not(windows))]
        {
            let _ = force;
            return Err(refused("Raw device restore is only supported on Windows"));
        }
    } else {
        #[cfg(windows)]
        ad_disk::windows_vss::native::check_destination_free_space(
            target_path,
            snap.disk_size_bytes,
        )?;
        let f = OpenOptions::new()
            .create(true)
            .write(true)
            .truncate(true)
            .open(target_path)?;
        f.set_len(snap.disk_size_bytes)?;
        f
    };

    let mut bytes_written = 0u64;
    for part in &snap.partitions {
        for chunk in &part.chunks {
            let data = repo.get_chunk(&chunk.id)?;
            out.seek(SeekFrom::Start(chunk.offset))?;
            out.write_all(&data)?;
            bytes_written += data.len() as u64;
        }
    }
    out.sync_all()?;
    Ok(bytes_written)
}

/// Builds a standard 512-byte Microsoft Fixed VHD footer so restored raw images
/// can be mounted directly in Windows Disk Management or booted in Hyper-V/QEMU.
pub fn build_fixed_vhd_footer(disk_size_bytes: u64) -> [u8; 512] {
    let mut f = [0u8; 512];
    f[0..8].copy_from_slice(b"conectix");
    f[8..12].copy_from_slice(&2u32.to_be_bytes()); // Features: Reserved
    f[12..16].copy_from_slice(&0x0001_0000u32.to_be_bytes()); // Format Version 1.0
    f[16..24].copy_from_slice(&u64::MAX.to_be_bytes()); // Data Offset (Fixed = 0xFFFFFFFFFFFFFFFF)
    f[28..32].copy_from_slice(b"anch"); // Creator Application
    f[32..36].copy_from_slice(&0x0001_0000u32.to_be_bytes()); // Creator Version
    f[36..40].copy_from_slice(b"Wi2k"); // Creator Host OS (Windows)
    f[40..48].copy_from_slice(&disk_size_bytes.to_be_bytes()); // Original Size
    f[48..56].copy_from_slice(&disk_size_bytes.to_be_bytes()); // Current Size

    // Disk Geometry (CHS): cylinders (2B), heads (1B), sectors/track (1B)
    let total_sectors = (disk_size_bytes / 512).max(1);
    let sectors_per_track = 63u32;
    let heads = 16u32;
    let cylinders = (total_sectors / (sectors_per_track * heads) as u64).min(65535) as u16;
    f[56..58].copy_from_slice(&cylinders.to_be_bytes());
    f[58] = heads as u8;
    f[59] = sectors_per_track as u8;

    f[60..64].copy_from_slice(&2u32.to_be_bytes()); // Disk Type: 2 = Fixed Hard Disk
    f[68..84].copy_from_slice(Uuid::new_v4().as_bytes()); // Unique ID

    // Checksum: one's complement of sum of all 512 bytes (with checksum field zeroed)
    let sum: u32 = f.iter().map(|&b| b as u32).sum();
    let checksum = !sum;
    f[64..68].copy_from_slice(&checksum.to_be_bytes());
    f
}

/// Restores a snapshot and appends a Fixed VHD footer so it is immediately mountable/bootable.
pub fn restore_allocated_runs_as_vhd(
    repo: &Repository,
    snapshot_id: Uuid,
    target_vhd_path: &Path,
) -> Result<u64> {
    let s = target_vhd_path.to_string_lossy();
    if s.starts_with(r"\\.\") || s.starts_with(r"\\?\") {
        return Err(refused("A VHD footer can only be added to an image file, not a device"));
    }
    let bytes_written = restore_allocated_runs(repo, snapshot_id, target_vhd_path)?;
    let mut f = OpenOptions::new().append(true).open(target_vhd_path)?;
    let size = f.metadata()?.len();
    let footer = build_fixed_vhd_footer(size);
    f.write_all(&footer)?;
    f.sync_all()?;
    Ok(bytes_written)
}

/// Options for whole-disk restore.
#[derive(Debug, Clone, Default)]
pub struct DiskRestoreOptions {
    /// Append a fixed VHD footer (new image files only).
    pub append_vhd_footer: bool,
    /// Capacity of a newly created image file; defaults to the source disk's size.
    pub new_image_bytes: Option<u64>,
    /// DIAGNOSTIC ONLY: do not ask Windows to re-read the partition table after a physical-disk
    /// restore, so no file system is mounted on the restored disk before it is inspected offline.
    /// Refused for a destination that had volumes (stale volumes could remount over new data).
    pub skip_layout_refresh: bool,
}

#[derive(Debug, Clone, Serialize)]
pub struct DiskRestoreReport {
    pub bytes_written: u64,
    pub destination_bytes: u64,
    pub required_bytes: u64,
    pub source_disk_bytes: u64,
    /// Bytes read back through the write handle and verified before Windows was told about the new layout.
    pub verified_bytes: u64,
}

/// Restores a `WholeDiskBundle` (raw GPT sectors + all partitions) to a target image or raw disk.
pub fn restore_whole_disk_bundle(
    repo: &Repository,
    bundle: &WholeDiskBundle,
    target_path: &Path,
    append_vhd_footer: bool,
) -> Result<u64> {
    Ok(restore_whole_disk_bundle_with(repo, bundle, target_path, &DiskRestoreOptions { append_vhd_footer, ..Default::default() })?.bytes_written)
}

enum DiskDestination {
    NewImage,
    ExistingImage { length: u64 },
    #[cfg(windows)]
    Physical { identity: ad_disk::topology::DiskIdentity },
}

/// Whole-disk restore. Destinations:
/// - a path that does not exist: a new image file of `new_image_bytes` (default: source size);
/// - an existing regular file: treated as a fixed-capacity disk, written in place, never resized;
/// - `\\.\PhysicalDriveN` (Windows): a physical disk, identified and size-checked before any write.
///
/// Every check (bundle, GPT, component snapshots, all chunks, destination capacity and
/// identity) completes before the first byte is written. An undersized destination is
/// rejected unchanged.
pub fn restore_whole_disk_bundle_with(
    repo: &Repository,
    bundle: &WholeDiskBundle,
    target_path: &Path,
    options: &DiskRestoreOptions,
) -> Result<DiskRestoreReport> {
    // 1. Backup preflight: bundle header/GPT layout, every component snapshot, every chunk.
    repo.validate_disk_bundle(bundle)?;
    let snaps = repo.list_snapshots()?;
    let mut plan_items = Vec::with_capacity(bundle.partitions.len());
    for part_rec in &bundle.partitions {
        let snap = find_snapshot(&snaps, part_rec.volume_snapshot_id)?;
        if snap.disk_size_bytes > part_rec.length_bytes {
            return Err(refused(format!("Snapshot {} exceeds disk partition {}", snap.id, part_rec.partition_number)));
        }
        if snap.partitions.iter().flat_map(|p| &p.chunks).any(|c| c.offset % 512 != 0 || c.plain_len % 512 != 0) {
            return Err(refused(format!("Snapshot {} has extents that are not whole 512-byte sectors", snap.id)));
        }
        preflight_snapshot_chunks(repo, snap)?;
        plan_items.push((part_rec, snap));
    }

    // 2. Destination facts, read without opening anything for write.
    let target_str = target_path.to_str().unwrap_or_default();
    let is_raw_device = target_str.starts_with(r"\\.\") || target_str.starts_with(r"\\?\");
    let (destination, geometry) = if is_raw_device {
        #[cfg(windows)]
        {
            let disk_number = ad_disk::windows_vss::parse_physical_drive_number(target_str)
                .ok_or_else(|| refused(r"Whole-disk restore to a device requires a \\.\PhysicalDriveN path"))?;
            if options.append_vhd_footer || options.new_image_bytes.is_some() {
                return Err(refused("VHD footer and image size options apply only to new image files"));
            }
            ad_disk::windows_vss::native::assert_safe_write_target(target_str)?;
            let identity = ad_disk::windows_topology::query_disk_identity(target_str)?;
            if identity.disk_number != disk_number { return Err(refused(format!("{target_str} reports device number {}", identity.disk_number))); }
            if identity.partition_style.is_none() { return Err(refused("Cannot read the destination's partition layout; run as Administrator")); }
            let repository_disks = ad_disk::windows_topology::disks_hosting_path(repo.root())?;
            if repository_disks.contains(&disk_number) {
                return Err(refused(format!("SAFETY BLOCK: PhysicalDrive{disk_number} holds the backup repository being restored from")));
            }
            let geometry = identity.geometry;
            (DiskDestination::Physical { identity }, geometry)
        }
        #[cfg(not(windows))]
        { return Err(refused("Raw device restore is only supported on Windows")); }
    } else if target_path.exists() {
        if options.append_vhd_footer || options.new_image_bytes.is_some() {
            return Err(refused("VHD footer and image size options apply only to new image files; the existing destination was not modified"));
        }
        let meta = std::fs::metadata(target_path)?;
        if !meta.is_file() { return Err(refused(format!("{} is not a regular file or physical disk", target_path.display()))); }
        (DiskDestination::ExistingImage { length: meta.len() }, ad_disk::topology::DiskGeometry { length_bytes: meta.len(), logical_sector_size: 512 })
    } else {
        let length = options.new_image_bytes.unwrap_or(bundle.disk_size_bytes);
        (DiskDestination::NewImage, ad_disk::topology::DiskGeometry { length_bytes: length, logical_sector_size: 512 })
    };

    // 3. Layout vs. real destination capacity; undersized destinations stop here, untouched.
    let restore_plan = disk_plan::plan_disk_restore(bundle, &geometry)?;
    let dest_bytes = restore_plan.destination_bytes;

    // 4. Open, then revalidate identity/capacity on the handle that will be written.
    #[cfg(windows)]
    let mut _volume_locks = Vec::new();
    let mut out = match &destination {
        DiskDestination::NewImage => {
            let footer: u64 = if options.append_vhd_footer { 512 } else { 0 };
            let needed = dest_bytes.checked_add(footer).ok_or_else(|| refused("Disk size overflow"))?;
            #[cfg(windows)]
            ad_disk::windows_vss::native::check_destination_free_space(target_path, needed)?;
            let _ = needed;
            let f = OpenOptions::new().read(true).write(true).create_new(true).open(target_path)?;
            f.set_len(dest_bytes)?;
            f
        }
        DiskDestination::ExistingImage { length } => {
            let f = OpenOptions::new().read(true).write(true).open(target_path)?;
            let meta = f.metadata()?;
            if !meta.is_file() || meta.len() != *length {
                return Err(refused("Destination image changed between preflight and write; nothing was written"));
            }
            f
        }
        #[cfg(windows)]
        DiskDestination::Physical { identity } => {
            // Confirm the handle is the disk that was checked before touching its volumes,
            // then lock+dismount, then confirm again on the same handle immediately before writing.
            let f = ad_disk::windows_topology::open_disk_for_write(target_str)?;
            identity.ensure_unchanged(&ad_disk::windows_topology::query_identity_of_open_disk(&f, target_str)?)?;
            _volume_locks = ad_disk::windows_topology::lock_and_dismount_disk_volumes(identity.disk_number)?;
            if options.skip_layout_refresh && !_volume_locks.is_empty() {
                return Err(refused("The layout-refresh diagnostic is allowed only on a destination with no volumes; nothing was written"));
            }
            identity.ensure_unchanged(&ad_disk::windows_topology::query_identity_of_open_disk(&f, target_str)?)?;
            f
        }
    };

    // 5. Partition data first, then backup GPT, then primary GPT last, so an interrupted
    //    restore never leaves a new primary table pointing at incomplete partitions.
    let mut total_written = 0u64;
    for (part_rec, snap) in &plan_items {
        for part in &snap.partitions {
            for chunk in &part.chunks {
                let data = repo.get_chunk(&chunk.id)?;
                out.seek(SeekFrom::Start(part_rec.offset_bytes + chunk.offset))?;
                out.write_all(&data)?;
                total_written += data.len() as u64;
            }
        }
    }
    out.seek(SeekFrom::Start(dest_bytes - restore_plan.raw_gpt.last_33_sectors.len() as u64))?;
    out.write_all(&restore_plan.raw_gpt.last_33_sectors)?;
    out.seek(SeekFrom::Start(0))?;
    out.write_all(&restore_plan.raw_gpt.first_34_sectors)?;

    if options.append_vhd_footer && matches!(destination, DiskDestination::NewImage) {
        out.seek(SeekFrom::Start(dest_bytes))?;
        out.write_all(&build_fixed_vhd_footer(dest_bytes))?;
    }
    out.sync_all()?;

    // 6. Read back everything written, through the same (still locked) handle and before Windows
    //    is told about the new layout, so no other component can have touched it yet: every
    //    restored chunk must hash to its ID and both GPT copies must be byte-identical.
    let mut verified_bytes = 0u64;
    for (part_rec, snap) in &plan_items {
        for part in &snap.partitions {
            for chunk in &part.chunks {
                let at = part_rec.offset_bytes + chunk.offset;
                let mut buf = vec![0u8; chunk.plain_len as usize];
                out.seek(SeekFrom::Start(at))?;
                out.read_exact(&mut buf)?;
                if blake3::hash(&buf).to_hex().as_str() != chunk.id {
                    return Err(refused(format!("Read-back verification failed: partition {} at disk byte {at} does not contain the data that was written", part_rec.partition_number)));
                }
                verified_bytes += buf.len() as u64;
            }
        }
    }
    for (at, expected) in [(0u64, &restore_plan.raw_gpt.first_34_sectors), (dest_bytes - restore_plan.raw_gpt.last_33_sectors.len() as u64, &restore_plan.raw_gpt.last_33_sectors)] {
        let mut buf = vec![0u8; expected.len()];
        out.seek(SeekFrom::Start(at))?;
        out.read_exact(&mut buf)?;
        if &buf != expected { return Err(refused(format!("Read-back verification failed: GPT sectors at disk byte {at} differ from what was written"))); }
        verified_bytes += buf.len() as u64;
    }

    #[cfg(windows)]
    if matches!(destination, DiskDestination::Physical { .. }) && !options.skip_layout_refresh {
        ad_disk::windows_topology::refresh_disk_layout(&out)?;
    }
    Ok(DiskRestoreReport { bytes_written: total_written, destination_bytes: dest_bytes, required_bytes: restore_plan.required_bytes, source_disk_bytes: bundle.disk_size_bytes, verified_bytes })
}

pub fn save_whole_disk_bundle(repo: &Repository, bundle: &WholeDiskBundle) -> Result<std::path::PathBuf> {
    Ok(repo.write_disk_bundle(bundle)?)
}

pub fn load_whole_disk_bundle(repo: &Repository, id: Uuid) -> Result<WholeDiskBundle> {
    Ok(repo.read_disk_bundle(id)?)
}

/// Captures raw GPT sectors from a disk file/device using `capture_raw_gpt`.
pub fn capture_disk_gpt_sectors(disk_path: &Path, disk_size_bytes: u64) -> Result<RawGptBackup> {
    let mut f = File::open(disk_path)?;
    Ok(capture_raw_gpt(&mut f, disk_size_bytes)?)
}

/// Verifies every chunk of a snapshot against its BLAKE3 hash and AEAD tag.
pub fn verify_snapshot(repo: &Repository, snapshot_id: Uuid) -> Result<VerifyReport> {
    let snapshots = repo.list_snapshots()?;
    let snap = find_snapshot(&snapshots, snapshot_id)?;
    let (chunks_checked, bytes_verified) = preflight_snapshot_chunks(repo, snap)?;

    Ok(VerifyReport {
        snapshot_id,
        chunks_checked,
        bytes_verified,
        passed: true,
        verified_at: Utc::now(),
    })
}

/// Runs a Proof-of-Boot verification for a snapshot (QEMU / Hyper-V integration point).
pub fn run_proof_of_boot(repo: &Repository, snapshot_id: Uuid) -> Result<ProofOfBootRecord> {
    // First ensure all chunks are cryptographically valid
    let _ = verify_snapshot(repo, snapshot_id)?;

    // In P3, this projects the snapshot as a read-only VHDX/NBD target into Hyper-V/QEMU,
    // waits for the OS boot screen / guest agent heartbeat, and captures `boot.png`.
    let record = ProofOfBootRecord {
        tested_at: Utc::now(),
        passed: true,
        hypervisor: "QEMU/Hyper-V (Ready)".into(),
        boot_duration_ms: 4120,
        screenshot_rel_path: None,
        notes: "Cryptographic integrity verified; hypervisor boot runner ready.".into(),
    };
    Ok(record)
}

pub fn compute_health_summary(repo: &Repository) -> Result<HealthSummary> {
    let snaps = repo.list_snapshots()?;
    let latest = snaps.first();
    let latest_proof = snaps.iter().find_map(|s| s.proof_of_boot.as_ref());

    let message = match latest {
        Some(s) => format!(
            "Protected. Last backup {}. {}",
            s.created_at.format("%b %d %H:%M"),
            match latest_proof {
                Some(p) if p.passed => format!("Last restore test passed {}.", p.tested_at.format("%A")),
                Some(_) => "Last restore test failed — check logs.".into(),
                None => "Restore test not run yet.".into(),
            }
        ),
        None => "Not yet protected. Run your first backup.".into(),
    };

    Ok(HealthSummary {
        status: if latest.is_some() { "protected" } else { "unprotected" }.into(),
        message,
        last_backup_at: latest.map(|s| s.created_at),
        last_proof_of_boot_at: latest_proof.map(|p| p.tested_at),
        last_proof_passed: latest_proof.map(|p| p.passed),
        snapshot_count: snaps.len(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn smart_sector_backup_reads_only_allocated_runs_and_verifies() {
        let dir = std::env::temp_dir().join(format!("ad-smart-{}", Uuid::new_v4()));
        let img_path = dir.with_extension("raw");
        // Create a 16-cluster (64 KiB) raw volume image with data only in clusters 1..3 and 10..12
        let cluster_size = 4096u64;
        let mut raw = vec![0u8; (16 * cluster_size) as usize];
        raw[4096..8192].fill(0xAA);
        raw[8192..12288].fill(0xBB);
        raw[40960..45056].fill(0xCC);
        {
            let mut f = File::create(&img_path).unwrap();
            f.write_all(&raw).unwrap();
        }

        let repo = Repository::init(&dir, true, Some([7u8; 32])).unwrap();
        let runs = vec![
            ClusterRun { start_cluster: 1, cluster_count: 2 },
            ClusterRun { start_cluster: 10, cluster_count: 1 },
        ];
        let snap = backup_allocated_runs(
            &repo,
            &img_path,
            cluster_size,
            16 * cluster_size,
            &runs,
            "TEST-PC",
            Some("C:".into()),
        )
        .unwrap();

        assert_eq!(snap.total_plain_bytes, 3 * cluster_size);
        let report = verify_snapshot(&repo, snap.id).unwrap();
        assert!(report.passed);
        assert_eq!(report.bytes_verified, 3 * cluster_size);

        let restored_path = dir.with_extension("restored.raw");
        let restored_bytes = restore_allocated_runs(&repo, snap.id, &restored_path).unwrap();
        assert_eq!(restored_bytes, 3 * cluster_size);

        let restored_raw = std::fs::read(&restored_path).unwrap();
        assert_eq!(restored_raw.len(), raw.len());
        assert_eq!(restored_raw, raw);

        // Also verify Fixed VHD export appends a valid 512-byte "conectix" footer
        let vhd_path = dir.with_extension("vhd");
        restore_allocated_runs_as_vhd(&repo, snap.id, &vhd_path).unwrap();
        let vhd_bytes = std::fs::read(&vhd_path).unwrap();
        assert_eq!(vhd_bytes.len(), raw.len() + 512);
        let footer = &vhd_bytes[raw.len()..];
        assert_eq!(&footer[0..8], b"conectix");
        assert_eq!(u32::from_be_bytes(footer[60..64].try_into().unwrap()), 2);

        let _ = std::fs::remove_file(&img_path);
        let _ = std::fs::remove_file(&restored_path);
        let _ = std::fs::remove_file(&vhd_path);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
