//! Windows whole-disk backup: real geometry, exact partition-to-volume mapping, one
//! verified shadow copy per mapped volume, and a final check that the disk's identity
//! and partition table did not change while it was being imaged.
use crate::disk_plan::{check_layout_matches_gpt, plan_disk_capture, CaptureMethod, LayoutPartition, PartitionCapturePlan};
use crate::gpt::capture_raw_gpt;
use crate::{capture_partition, refused, CaptureSource, Result};
use ad_disk::topology::classify_boot_sector;
use ad_disk::windows_topology::{disks_hosting_path, enumerate_volumes, query_disk_identity};
use ad_disk::windows_vss::native::{create_vss_shadow, delete_vss_shadow, query_cluster_size, query_drive_layout_ex, query_volume_bitmap};
use ad_format::{validate_captured_gpt, Repository, WholeDiskBundle, WholeDiskPartitionRecord};
use chrono::Utc;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::PathBuf;
use uuid::Uuid;

pub struct DiskBackupReport {
    pub bundle: WholeDiskBundle,
    pub plan: Vec<PartitionCapturePlan>,
}

fn same_volume(a: &str, b: &str) -> bool {
    a.trim_end_matches('\\').eq_ignore_ascii_case(b.trim_end_matches('\\'))
}

/// Reads the partition's first sector straight from the physical disk (not the volume device).
fn probe_partition(disk: &mut File, p: &LayoutPartition) -> Result<ad_disk::topology::BootSectorKind> {
    let mut sector = vec![0u8; 512];
    disk.seek(SeekFrom::Start(p.offset_bytes))?;
    disk.read_exact(&mut sector)?;
    Ok(classify_boot_sector(&sector))
}

/// Plans a whole-disk backup without reading partition contents (for review/reporting).
pub fn plan_physical_disk_backup(disk_number: u32) -> Result<Vec<PartitionCapturePlan>> {
    let disk_path = format!(r"\\.\PhysicalDrive{disk_number}");
    let identity = query_disk_identity(&disk_path)?;
    let layout = query_drive_layout_ex(&disk_path)?;
    let partitions = layout_partitions(&layout)?;
    let volumes = enumerate_volumes()?;
    let mut disk = File::open(&disk_path)?;
    plan_disk_capture(disk_number, &identity.geometry, &layout.style, &partitions, &volumes, &mut |p| probe_partition(&mut disk, p))
}

fn layout_partitions(layout: &ad_disk::windows_vss::NativeDriveLayout) -> Result<Vec<LayoutPartition>> {
    layout.partitions.iter().map(|p| {
        let guid = p.gpt_type_guid.as_deref().ok_or_else(|| refused(format!("Partition {} has no GPT type", p.partition_number)))?;
        Ok(LayoutPartition {
            partition_number: p.partition_number,
            offset_bytes: p.offset_bytes,
            length_bytes: p.length_bytes,
            gpt_type_guid: Uuid::parse_str(guid).map_err(|_| refused(format!("Partition {} has an invalid GPT type GUID", p.partition_number)))?,
        })
    }).collect()
}

/// Backs up every partition of `\\.\PhysicalDriveN` into one whole-disk bundle.
pub fn backup_physical_disk(repo: &Repository, disk_number: u32, hostname: &str, log: &mut dyn FnMut(&str)) -> Result<DiskBackupReport> {
    repo.ensure_writable()?;
    let disk_path = format!(r"\\.\PhysicalDrive{disk_number}");
    let identity = query_disk_identity(&disk_path)?;
    if identity.disk_number != disk_number { return Err(refused(format!("{disk_path} reports device number {}", identity.disk_number))); }
    if disks_hosting_path(repo.root())?.contains(&disk_number) {
        return Err(refused(format!("The backup repository is on PhysicalDrive{disk_number}, the disk being backed up; choose a repository on another disk")));
    }
    let layout = query_drive_layout_ex(&disk_path)?;
    if layout.style != "GPT" { return Err(refused(format!("Whole-disk backup supports GPT disks only; PhysicalDrive{disk_number} is {}", layout.style))); }
    let partitions = layout_partitions(&layout)?;
    let volumes = enumerate_volumes()?;
    let mut disk = File::open(&disk_path)?;
    let plan = plan_disk_capture(disk_number, &identity.geometry, &layout.style, &partitions, &volumes, &mut |p| probe_partition(&mut disk, p))?;

    // GPT captured at the device's real length, cross-checked with Windows' layout before imaging.
    let raw_gpt = capture_raw_gpt(&mut disk, identity.geometry.length_bytes)?;
    check_layout_matches_gpt(&validate_captured_gpt(&raw_gpt)?, &partitions)?;
    log(&format!("PhysicalDrive{disk_number}: {} bytes, {} partitions", identity.geometry.length_bytes, partitions.len()));

    let mut records = Vec::with_capacity(plan.len());
    for item in &plan {
        let p = &item.partition;
        let label = Some(format!("Partition{}", p.partition_number));
        let snapshot = match &item.method {
            CaptureMethod::ShadowCopy { volume_guid_path } => {
                log(&format!("Partition {}: shadow copy of {volume_guid_path}", p.partition_number));
                let shadow = create_vss_shadow(volume_guid_path)?;
                let result = (|| -> Result<_> {
                    if !same_volume(&shadow.original_volume, volume_guid_path) {
                        return Err(refused(format!("VSS returned a shadow of {} instead of {volume_guid_path}; nothing from it was stored", shadow.original_volume)));
                    }
                    let cluster_size = query_cluster_size(volume_guid_path)?;
                    let (total_clusters, runs) = query_volume_bitmap(&shadow.device_path)?;
                    let cluster_bytes = total_clusters.checked_mul(cluster_size).ok_or_else(|| refused("Volume size overflows"))?;
                    if cluster_bytes > p.length_bytes {
                        return Err(refused(format!("Volume {volume_guid_path} reports {cluster_bytes} bytes, larger than its partition ({})", p.length_bytes)));
                    }
                    // Capture the whole partition: allocated clusters, plus an exact copy (from the same
                    // shadow) of everything after the last cluster, such as the NTFS backup boot sector.
                    let tail = (cluster_bytes < p.length_bytes).then_some(cluster_bytes);
                    capture_partition(repo, &CaptureSource::AllocatedRuns { device_path: PathBuf::from(&shadow.device_path), cluster_size, total_bytes: p.length_bytes, runs, copy_tail_from: tail }, hostname, label.clone())
                })();
                let _ = delete_vss_shadow(&shadow.id);
                result?
            }
            CaptureMethod::RawCopy { reason } => {
                log(&format!("Partition {}: exact copy ({reason})", p.partition_number));
                capture_partition(repo, &CaptureSource::Raw { device_path: PathBuf::from(&disk_path), base_offset: p.offset_bytes, length_bytes: p.length_bytes }, hostname, label)?
            }
        };
        records.push(WholeDiskPartitionRecord {
            partition_number: p.partition_number,
            offset_bytes: p.offset_bytes,
            length_bytes: p.length_bytes,
            gpt_type_guid: Some(p.gpt_type_guid.to_string()),
            volume_snapshot_id: snapshot.id,
        });
    }

    // Nothing may have changed underneath the backup.
    let after = capture_raw_gpt(&mut disk, identity.geometry.length_bytes)?;
    if after.first_34_sectors != raw_gpt.first_34_sectors || after.last_33_sectors != raw_gpt.last_33_sectors {
        return Err(refused("The disk's partition table changed during backup; the bundle was not saved"));
    }
    identity.ensure_unchanged(&query_disk_identity(&disk_path)?)?;

    let bundle = WholeDiskBundle {
        format_version: ad_format::CURRENT_FORMAT_VERSION,
        id: Uuid::new_v4(),
        created_at: Utc::now(),
        disk_size_bytes: identity.geometry.length_bytes,
        raw_gpt,
        partitions: records,
    };
    repo.write_disk_bundle(&bundle)?;
    Ok(DiskBackupReport { bundle, plan })
}
