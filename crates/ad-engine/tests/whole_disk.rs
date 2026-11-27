//! Whole-disk correctness and safety acceptance tests on file-backed GPT disk images.
//! Windows device queries are replaced by the facts they return (geometry, layout, volume
//! extents); every planning, capture and restore rule below is the production code path.
use ad_disk::topology::{classify_boot_sector, DiskGeometry, VolumeExtent, VolumeRecord};
use ad_disk::windows_vss::ClusterRun;
use ad_engine::disk_plan::{check_layout_matches_gpt, plan_disk_capture, plan_disk_restore, required_destination_bytes, CaptureMethod, LayoutPartition};
use ad_engine::gpt::{build_protective_mbr, build_resized_gpt_pair, relocate_gpt_for_disk, GptPartitionSpec, EFI_SYSTEM_TYPE_GUID, MICROSOFT_BASIC_DATA_GUID, MICROSOFT_RESERVED_GUID, WINDOWS_RECOVERY_GUID};
use ad_engine::{capture_disk_gpt_sectors, capture_partition, restore_whole_disk_bundle_with, save_whole_disk_bundle, verify_snapshot, CaptureSource, DiskRestoreOptions, EngineError};
use ad_format::{validate_captured_gpt, RawGptBackup, Repository, WholeDiskBundle, WholeDiskPartitionRecord};
use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use uuid::Uuid;

const MIB: u64 = 1 << 20;
const SECTOR: u64 = 512;

struct Sandbox(PathBuf);
impl Sandbox {
    fn new() -> Self { let p = std::env::temp_dir().join(format!("snapgeist-disk-{}", Uuid::new_v4())); fs::create_dir(&p).unwrap(); Self(p) }
    fn path(&self, name: &str) -> PathBuf { self.0.join(name) }
}
impl Drop for Sandbox {
    fn drop(&mut self) {
        assert!(self.0.starts_with(std::env::temp_dir()) && self.0.file_name().unwrap().to_str().unwrap().starts_with("snapgeist-disk-"));
        let _ = fs::remove_dir_all(&self.0);
    }
}

struct Part { type_guid: &'static str, first_lba: u64, last_lba: u64, seed: u8, signature: Option<(usize, &'static [u8])> }

/// Typical Windows layout: ESP (FAT32), MSR (17 sectors: not a 4 KiB multiple), C: (NTFS),
/// unlettered Recovery (NTFS); partitions end well before the disk does.
fn windows_like_parts() -> Vec<Part> {
    vec![
        Part { type_guid: EFI_SYSTEM_TYPE_GUID, first_lba: 2048, last_lba: 2048 + 1023, seed: 0x11, signature: Some((82, b"FAT32   ")) },
        Part { type_guid: MICROSOFT_RESERVED_GUID, first_lba: 3072, last_lba: 3072 + 16, seed: 0x22, signature: None },
        Part { type_guid: MICROSOFT_BASIC_DATA_GUID, first_lba: 4096, last_lba: 4096 + 4095, seed: 0x33, signature: Some((3, b"NTFS    ")) },
        Part { type_guid: WINDOWS_RECOVERY_GUID, first_lba: 8192, last_lba: 8192 + 2047, seed: 0x44, signature: Some((3, b"NTFS    ")) },
    ]
}

/// Writes a GPT disk image with distinct, position-dependent data in every partition.
fn make_disk(path: &Path, size: u64, parts: &[Part]) -> Vec<LayoutPartition> {
    let specs: Vec<_> = parts.iter().map(|p| GptPartitionSpec { type_guid: Uuid::parse_str(p.type_guid).unwrap(), unique_guid: Uuid::new_v4(), start_lba: p.first_lba, end_lba: p.last_lba, attributes: 0, name: "test".into() }).collect();
    let (header, entries, backup) = build_resized_gpt_pair(size, Uuid::new_v4(), &specs);
    let mut disk = vec![0u8; size as usize];
    disk[..512].copy_from_slice(&build_protective_mbr(size));
    disk[512..1024].copy_from_slice(&header);
    disk[1024..1024 + entries.len()].copy_from_slice(&entries);
    let tail = (size - 33 * SECTOR) as usize;
    disk[tail..tail + entries.len()].copy_from_slice(&entries);
    disk[(size - SECTOR) as usize..].copy_from_slice(&backup);
    for p in parts {
        let (start, end) = ((p.first_lba * SECTOR) as usize, ((p.last_lba + 1) * SECTOR) as usize);
        for (i, b) in disk[start..end].iter_mut().enumerate() { *b = p.seed ^ (i as u8).wrapping_mul(31) ^ ((i >> 9) as u8); }
        // Leave some whole clusters zero so allocated-cluster capture skips them.
        if end - start >= 64 * 1024 { disk[start + 32 * 1024..start + 40 * 1024].fill(0); }
        if let Some((at, sig)) = p.signature { disk[start + at..start + at + sig.len()].copy_from_slice(sig); }
        // Backup boot sector in the partition's last sector.
        if let Some((at, sig)) = p.signature { disk[end - 512 + at..end - 512 + at + sig.len()].copy_from_slice(sig); }
    }
    fs::write(path, disk).unwrap();
    parts.iter().map(|p| LayoutPartition { partition_number: 0, offset_bytes: p.first_lba * SECTOR, length_bytes: (p.last_lba - p.first_lba + 1) * SECTOR, gpt_type_guid: Uuid::parse_str(p.type_guid).unwrap() })
        .enumerate().map(|(i, mut l)| { l.partition_number = i as u32 + 1; l }).collect()
}

fn volume(guid: &str, mounts: &[&str], fs_name: &str, p: &LayoutPartition) -> VolumeRecord {
    VolumeRecord { guid_path: format!(r"\\?\Volume{{{guid}}}\"), mount_points: mounts.iter().map(|s| s.to_string()).collect(), filesystem: Some(fs_name.into()), extents: vec![VolumeExtent { disk_number: 0, offset_bytes: p.offset_bytes, length_bytes: p.length_bytes }] }
}

/// The volumes Windows would report: ESP (no letter), C:, and an unlettered recovery volume. MSR has none.
fn windows_like_volumes(layout: &[LayoutPartition]) -> Vec<VolumeRecord> {
    vec![
        volume("e5p00000-0000-0000-0000-000000000001", &[], "FAT32", &layout[0]),
        volume("c0000000-0000-0000-0000-000000000003", &["C:\\"], "NTFS", &layout[2]),
        volume("4ec00000-0000-0000-0000-000000000004", &[], "NTFS", &layout[3]),
    ]
}

fn read_at(path: &Path, offset: u64, len: u64) -> Vec<u8> {
    let mut f = File::open(path).unwrap(); f.seek(SeekFrom::Start(offset)).unwrap();
    let mut buf = vec![0u8; len as usize]; f.read_exact(&mut buf).unwrap(); buf
}

fn nonzero_cluster_runs(bytes: &[u8], cluster: usize) -> Vec<ClusterRun> {
    let mut runs: Vec<ClusterRun> = Vec::new();
    for (i, c) in bytes.chunks(cluster).enumerate() {
        if c.iter().any(|&b| b != 0) {
            match runs.last_mut() { Some(r) if r.start_cluster + r.cluster_count == i as u64 => r.cluster_count += 1, _ => runs.push(ClusterRun { start_cluster: i as u64, cluster_count: 1 }) }
        }
    }
    runs
}

/// Mirrors `disk_backup::backup_physical_disk` with files standing in for devices: shadow-copy
/// items read their *own* volume's device (a per-volume image), raw items read the disk.
fn capture_disk(sb: &Sandbox, repo: &Repository, disk: &Path, size: u64, layout: &[LayoutPartition], volumes: &[VolumeRecord]) -> ad_engine::Result<(WholeDiskBundle, Vec<CaptureMethod>)> {
    let geometry = DiskGeometry { length_bytes: size, logical_sector_size: 512 };
    let plan = plan_disk_capture(0, &geometry, "GPT", layout, volumes, &mut |p| Ok(classify_boot_sector(&read_at(disk, p.offset_bytes, 512))))?;
    let raw = capture_disk_gpt_sectors(disk, size)?;
    check_layout_matches_gpt(&validate_captured_gpt(&raw)?, layout)?;
    let mut records = Vec::new();
    for item in &plan {
        let p = &item.partition;
        let source = match &item.method {
            CaptureMethod::ShadowCopy { volume_guid_path } => {
                let device = sb.path(&format!("shadow-{}.img", volume_guid_path.len() + p.partition_number as usize));
                let bytes = read_at(disk, p.offset_bytes, p.length_bytes);
                fs::write(&device, &bytes).unwrap();
                // Like NTFS: the file system's clusters end before the partition does; the
                // remainder (backup boot sector) is copied exactly via `copy_tail_from`.
                let fs_bytes = p.length_bytes - 4096;
                CaptureSource::AllocatedRuns { device_path: device, cluster_size: 4096, total_bytes: p.length_bytes, runs: nonzero_cluster_runs(&bytes[..fs_bytes as usize], 4096), copy_tail_from: Some(fs_bytes) }
            }
            CaptureMethod::RawCopy { .. } => CaptureSource::Raw { device_path: disk.into(), base_offset: p.offset_bytes, length_bytes: p.length_bytes },
        };
        let snap = capture_partition(repo, &source, "TEST", None)?;
        records.push(WholeDiskPartitionRecord { partition_number: p.partition_number, offset_bytes: p.offset_bytes, length_bytes: p.length_bytes, gpt_type_guid: Some(p.gpt_type_guid.to_string()), volume_snapshot_id: snap.id });
    }
    let bundle = WholeDiskBundle { format_version: ad_format::CURRENT_FORMAT_VERSION, id: Uuid::new_v4(), created_at: chrono::Utc::now(), disk_size_bytes: size, raw_gpt: raw, partitions: records };
    save_whole_disk_bundle(repo, &bundle)?;
    Ok((bundle, plan.into_iter().map(|p| p.method).collect()))
}

struct Fixture { sb: Sandbox, repo: Repository, source: PathBuf, size: u64, layout: Vec<LayoutPartition>, bundle: WholeDiskBundle }

/// 8 MiB source disk whose last partition ends at ~5 MiB: ~3 MiB of trailing unallocated space.
fn fixture() -> Fixture {
    let sb = Sandbox::new();
    let repo = Repository::init(sb.path("repo"), true, Some([9; 32])).unwrap();
    let source = sb.path("source.img");
    let size = 8 * MIB;
    let layout = make_disk(&source, size, &windows_like_parts());
    let volumes = windows_like_volumes(&layout);
    let (bundle, _) = capture_disk(&sb, &repo, &source, size, &layout, &volumes).unwrap();
    Fixture { sb, repo, source, size, layout, bundle }
}

fn sha(bytes: &[u8]) -> blake3::Hash { blake3::hash(bytes) }

fn assert_partitions_match(source: &Path, restored: &Path, layout: &[LayoutPartition]) {
    for p in layout {
        assert_eq!(sha(&read_at(source, p.offset_bytes, p.length_bytes)), sha(&read_at(restored, p.offset_bytes, p.length_bytes)), "partition {} differs", p.partition_number);
    }
}

fn restored_gpt(path: &Path) -> RawGptBackup {
    let len = fs::metadata(path).unwrap().len();
    RawGptBackup { source_disk_size_bytes: len, first_34_sectors: read_at(path, 0, 34 * SECTOR), last_33_sectors: read_at(path, len - 33 * SECTOR, 33 * SECTOR) }
}

#[test]
fn trailing_unallocated_space_uses_real_disk_length() {
    let f = fixture();
    let last_end = f.layout.iter().map(|p| p.offset_bytes + p.length_bytes).max().unwrap();
    assert!(f.size - last_end > 2 * MIB, "fixture must have trailing unallocated space");
    assert_eq!(f.bundle.disk_size_bytes, f.size);
    // The removed inference (last partition end + 34 sectors) captures a backup GPT that does not exist.
    let inferred = capture_disk_gpt_sectors(&f.source, last_end + 34 * SECTOR).unwrap();
    assert!(validate_captured_gpt(&inferred).is_err());
    // Restoring to a new image of the source's size reproduces the source disk exactly.
    let out = f.sb.path("restored.img");
    restore_whole_disk_bundle_with(&f.repo, &f.bundle, &out, &DiskRestoreOptions::default()).unwrap();
    assert_eq!(sha(&fs::read(&f.source).unwrap()), sha(&fs::read(&out).unwrap()));
}

#[test]
fn undersized_destination_is_rejected_and_left_byte_for_byte_unchanged() {
    let f = fixture();
    let required = required_destination_bytes(&f.bundle.raw_gpt).unwrap();
    assert!(required < f.size);
    for size in [required - SECTOR, 34 * SECTOR, 1] {
        let dest = f.sb.path(&format!("small-{size}.img"));
        let original: Vec<u8> = (0..size).map(|i| (i % 251) as u8 ^ 0xA5).collect();
        fs::write(&dest, &original).unwrap();
        let error = restore_whole_disk_bundle_with(&f.repo, &f.bundle, &dest, &DiskRestoreOptions::default()).unwrap_err();
        if size % SECTOR == 0 { assert!(matches!(error, EngineError::DestinationTooSmall { .. }), "{error}"); }
        assert_eq!(sha(&fs::read(&dest).unwrap()), sha(&original), "rejected destination of {size} bytes was modified");
    }
    // A new image smaller than required is never created.
    let absent = f.sb.path("never.img");
    assert!(restore_whole_disk_bundle_with(&f.repo, &f.bundle, &absent, &DiskRestoreOptions { new_image_bytes: Some(required - SECTOR), ..Default::default() }).is_err());
    assert!(!absent.exists());
}

#[test]
fn destination_exactly_large_enough_restores_a_valid_disk() {
    let f = fixture();
    let required = required_destination_bytes(&f.bundle.raw_gpt).unwrap();
    let dest = f.sb.path("exact.img");
    fs::write(&dest, vec![0u8; required as usize]).unwrap();
    let report = restore_whole_disk_bundle_with(&f.repo, &f.bundle, &dest, &DiskRestoreOptions::default()).unwrap();
    assert_eq!((report.destination_bytes, report.required_bytes), (required, required));
    assert_eq!(fs::metadata(&dest).unwrap().len(), required, "existing destinations are never resized");
    let gpt = restored_gpt(&dest);
    assert_eq!(validate_captured_gpt(&gpt).unwrap(), validate_captured_gpt(&f.bundle.raw_gpt).unwrap());
    assert_eq!(&gpt.first_34_sectors[512 + 56..512 + 72], &f.bundle.raw_gpt.first_34_sectors[512 + 56..512 + 72], "disk GUID preserved");
    assert_partitions_match(&f.source, &dest, &f.layout);
}

#[test]
fn destination_larger_than_source_gets_its_backup_gpt_at_its_own_end() {
    let f = fixture();
    let dest = f.sb.path("larger.img");
    fs::write(&dest, vec![0u8; (f.size + 5 * MIB) as usize]).unwrap();
    restore_whole_disk_bundle_with(&f.repo, &f.bundle, &dest, &DiskRestoreOptions::default()).unwrap();
    let gpt = restored_gpt(&dest);
    assert_eq!(validate_captured_gpt(&gpt).unwrap(), validate_captured_gpt(&f.bundle.raw_gpt).unwrap());
    assert_eq!(&gpt.first_34_sectors[1024..], &f.bundle.raw_gpt.first_34_sectors[1024..], "partition entries preserved byte for byte");
    assert_partitions_match(&f.source, &dest, &f.layout);
    // New larger image via --target-size behaves the same way.
    let fresh = f.sb.path("larger-new.img");
    restore_whole_disk_bundle_with(&f.repo, &f.bundle, &fresh, &DiskRestoreOptions { new_image_bytes: Some(f.size * 2), ..Default::default() }).unwrap();
    assert!(validate_captured_gpt(&restored_gpt(&fresh)).is_ok());
    assert_partitions_match(&f.source, &fresh, &f.layout);
}

#[test]
fn multiple_partitions_keep_distinct_independently_verified_data() {
    let f = fixture();
    let mut chunk_sets = Vec::new();
    for record in &f.bundle.partitions {
        let report = verify_snapshot(&f.repo, record.volume_snapshot_id).unwrap();
        assert!(report.passed && report.chunks_checked > 0);
        let snap = f.repo.list_snapshots().unwrap().into_iter().find(|s| s.id == record.volume_snapshot_id).unwrap();
        chunk_sets.push(snap.partitions[0].chunks.iter().map(|c| c.id.clone()).collect::<HashSet<_>>());
    }
    for (i, a) in chunk_sets.iter().enumerate() { for b in &chunk_sets[i + 1..] { assert!(a.is_disjoint(b), "two partitions share data chunks"); } }
    let ids: HashSet<_> = f.bundle.partitions.iter().map(|r| r.volume_snapshot_id).collect();
    assert_eq!(ids.len(), f.bundle.partitions.len(), "each partition has its own snapshot");
    let out = f.sb.path("restored.img");
    restore_whole_disk_bundle_with(&f.repo, &f.bundle, &out, &DiskRestoreOptions::default()).unwrap();
    assert_partitions_match(&f.source, &out, &f.layout);
    // The 17-sector MSR (not a 4 KiB multiple) is restored completely, including its last sector.
    let msr = &f.layout[1];
    assert_eq!(msr.length_bytes % 4096, 512);
    assert_eq!(read_at(&f.source, msr.offset_bytes + msr.length_bytes - 512, 512), read_at(&out, msr.offset_bytes + msr.length_bytes - 512, 512));
}

#[test]
fn unlettered_recovery_partition_is_captured_from_its_own_volume() {
    let sb = Sandbox::new();
    let repo = Repository::init(sb.path("repo"), false, None).unwrap();
    let source = sb.path("source.img");
    let layout = make_disk(&source, 8 * MIB, &windows_like_parts());
    let volumes = windows_like_volumes(&layout);
    let (bundle, methods) = capture_disk(&sb, &repo, &source, 8 * MIB, &layout, &volumes).unwrap();
    assert!(matches!(&methods[0], CaptureMethod::RawCopy { reason } if reason.contains("EFI")));
    assert!(matches!(&methods[1], CaptureMethod::RawCopy { reason } if reason.contains("reserved")));
    assert_eq!(methods[2], CaptureMethod::ShadowCopy { volume_guid_path: volumes[1].guid_path.clone() });
    assert_eq!(methods[3], CaptureMethod::ShadowCopy { volume_guid_path: volumes[2].guid_path.clone() }, "recovery volume mapped by GUID, not letter");
    let out = sb.path("restored.img");
    restore_whole_disk_bundle_with(&repo, &bundle, &out, &DiskRestoreOptions::default()).unwrap();
    let (c, recovery) = (&layout[2], &layout[3]);
    assert_eq!(read_at(&out, recovery.offset_bytes, recovery.length_bytes), read_at(&source, recovery.offset_bytes, recovery.length_bytes));
    assert_ne!(read_at(&out, recovery.offset_bytes, 4096), read_at(&source, c.offset_bytes, 4096), "recovery must not receive C: data");
}

#[test]
fn unsupported_or_ambiguous_volume_mappings_are_refused_before_capture() {
    let sb = Sandbox::new();
    let disk = sb.path("source.img");
    let layout = make_disk(&disk, 8 * MIB, &windows_like_parts());
    let good = windows_like_volumes(&layout);
    let geometry = DiskGeometry { length_bytes: 8 * MIB, logical_sector_size: 512 };
    let mut probe = |p: &LayoutPartition| Ok(classify_boot_sector(&read_at(&disk, p.offset_bytes, 512)));
    assert!(plan_disk_capture(0, &geometry, "GPT", &layout, &good, &mut probe).is_ok());

    let mut cases: Vec<(&str, Vec<VolumeRecord>)> = Vec::new();
    let mut spanned = good.clone(); spanned[1].extents.push(VolumeExtent { disk_number: 1, offset_bytes: 0, length_bytes: MIB }); cases.push(("spans", spanned));
    let mut shifted = good.clone(); shifted[1].extents[0].offset_bytes += 4096; cases.push(("not exactly one partition", shifted));
    let mut shorter = good.clone(); shorter[1].extents[0].length_bytes -= 4096; cases.push(("not exactly one partition", shorter));
    let mut duplicate = good.clone(); let mut twin = duplicate[1].clone(); twin.guid_path = r"\\?\Volume{dddddddd-0000-0000-0000-000000000000}\".into(); duplicate.push(twin); cases.push(("More than one volume", duplicate));
    let mut fat_data = good.clone(); fat_data[1].filesystem = Some("FAT32".into()); cases.push(("FAT32 data volume", fat_data));
    let mut unknown_fs = good.clone(); unknown_fs[1].filesystem = None; cases.push(("ambiguous capture", unknown_fs));
    for (expected, volumes) in cases {
        let error = plan_disk_capture(0, &geometry, "GPT", &layout, &volumes, &mut probe).unwrap_err().to_string();
        assert!(error.contains(expected), "expected '{expected}' in: {error}");
    }

    // BitLocker partition: refused whether or not Windows reports a volume.
    let mut bitlocked = |p: &LayoutPartition| Ok(if p.partition_number == 3 { ad_disk::topology::BootSectorKind::BitLocker } else { classify_boot_sector(&read_at(&disk, p.offset_bytes, 512)) });
    assert!(plan_disk_capture(0, &geometry, "GPT", &layout, &good, &mut bitlocked).unwrap_err().to_string().contains("BitLocker"));
    // MBR disks, 4Kn disks, and partitions beyond the real capacity.
    assert!(plan_disk_capture(0, &geometry, "MBR", &layout, &good, &mut probe).unwrap_err().to_string().contains("GPT disks only"));
    let four_k = DiskGeometry { length_bytes: 8 * MIB, logical_sector_size: 4096 };
    assert!(plan_disk_capture(0, &four_k, "GPT", &layout, &good, &mut probe).unwrap_err().to_string().contains("4Kn"));
    let too_small = DiskGeometry { length_bytes: 5 * MIB, logical_sector_size: 512 };
    assert!(plan_disk_capture(0, &too_small, "GPT", &layout, &good, &mut probe).unwrap_err().to_string().contains("outside"));
    let mut huge = layout.clone(); huge[3].offset_bytes = u64::MAX - 511; huge[3].length_bytes = 1024;
    assert!(plan_disk_capture(0, &geometry, "GPT", &huge, &good, &mut probe).is_err(), "overflowing extent must be an error, not a panic");
    // Volumes on other disks are ignored rather than mis-mapped.
    let mut other_disk = good.clone(); other_disk[1].extents[0].disk_number = 7;
    let plan = plan_disk_capture(0, &geometry, "GPT", &layout, &other_disk, &mut probe).unwrap_err().to_string();
    assert!(plan.contains("ambiguous"), "an NTFS partition whose volume is elsewhere must not be raw-copied silently: {plan}");
}

#[test]
fn restore_refuses_4kn_destinations_and_layout_mismatches() {
    let f = fixture();
    let four_k = DiskGeometry { length_bytes: f.size, logical_sector_size: 4096 };
    assert!(plan_disk_restore(&f.bundle, &four_k).unwrap_err().to_string().contains("4096-byte"));
    let unaligned = DiskGeometry { length_bytes: f.size + 100, logical_sector_size: 512 };
    assert!(plan_disk_restore(&f.bundle, &unaligned).is_err());
    // Windows' reported layout must equal the captured GPT.
    let entries = validate_captured_gpt(&f.bundle.raw_gpt).unwrap();
    let mut wrong = f.layout.clone(); wrong[2].length_bytes -= 512;
    assert!(check_layout_matches_gpt(&entries, &wrong).is_err());
    assert!(check_layout_matches_gpt(&entries, &f.layout[..3]).is_err());
}

#[test]
fn gpt_relocation_preserves_entries_and_is_identity_at_the_same_size() {
    let f = fixture();
    let same = relocate_gpt_for_disk(&f.bundle.raw_gpt, f.size);
    assert_eq!(same.first_34_sectors, f.bundle.raw_gpt.first_34_sectors);
    assert_eq!(same.last_33_sectors, f.bundle.raw_gpt.last_33_sectors);
    for size in [required_destination_bytes(&f.bundle.raw_gpt).unwrap(), f.size * 3] {
        let moved = relocate_gpt_for_disk(&f.bundle.raw_gpt, size);
        assert_eq!(validate_captured_gpt(&moved).unwrap(), validate_captured_gpt(&f.bundle.raw_gpt).unwrap());
    }
}

#[test]
fn raw_capture_rejects_partial_sectors_and_overflowing_runs() {
    let sb = Sandbox::new();
    let repo = Repository::init(sb.path("repo"), false, None).unwrap();
    let device = sb.path("dev.img"); fs::write(&device, vec![1u8; 8192]).unwrap();
    assert!(capture_partition(&repo, &CaptureSource::Raw { device_path: device.clone(), base_offset: 0, length_bytes: 1000 }, "T", None).is_err());
    let overflow = CaptureSource::AllocatedRuns { device_path: device.clone(), cluster_size: 4096, total_bytes: 8192, runs: vec![ClusterRun { start_cluster: u64::MAX / 2, cluster_count: 4 }], copy_tail_from: None };
    assert!(capture_partition(&repo, &overflow, "T", None).is_err());
    let beyond = CaptureSource::AllocatedRuns { device_path: device, cluster_size: 4096, total_bytes: 8192, runs: vec![ClusterRun { start_cluster: 1, cluster_count: 2 }], copy_tail_from: None };
    assert!(capture_partition(&repo, &beyond, "T", None).is_err());
    assert!(repo.list_snapshots().unwrap().is_empty());
}

#[test]
fn partition_tails_after_the_last_cluster_are_restored_over_stale_data() {
    let f = fixture();
    let dest = f.sb.path("used.img");
    fs::write(&dest, vec![0x5Au8; f.size as usize]).unwrap();
    restore_whole_disk_bundle_with(&f.repo, &f.bundle, &dest, &DiskRestoreOptions::default()).unwrap();
    for p in &f.layout {
        let tail = p.offset_bytes + p.length_bytes - 4096;
        assert_eq!(read_at(&f.source, tail, 4096), read_at(&dest, tail, 4096), "partition {} tail (backup boot sector) not restored", p.partition_number);
        let first = read_at(&dest, p.offset_bytes, 512);
        assert_eq!(first, read_at(&f.source, p.offset_bytes, 512), "partition {} boot sector", p.partition_number);
    }
    // Shadow-copied partitions keep stale bytes only in free clusters; everything captured matches.
    let c = &f.layout[2];
    let src = read_at(&f.source, c.offset_bytes, c.length_bytes);
    let out = read_at(&dest, c.offset_bytes, c.length_bytes);
    for (i, (s, o)) in src.chunks(4096).zip(out.chunks(4096)).enumerate() {
        if s.iter().any(|&b| b != 0) { assert_eq!(s, o, "allocated cluster {i} differs"); }
    }
}

#[test]
fn read_failures_name_the_device_and_offset_and_save_nothing() {
    let sb = Sandbox::new();
    let repo = Repository::init(sb.path("repo"), false, None).unwrap();
    let device = sb.path("short.img"); fs::write(&device, vec![7u8; 8192]).unwrap();
    let error = capture_partition(&repo, &CaptureSource::Raw { device_path: device, base_offset: 4096, length_bytes: 8192 }, "T", None).unwrap_err().to_string();
    assert!(error.contains("short.img") && error.contains("at byte 4096") && error.contains("Nothing was saved"), "{error}");
    assert!(repo.list_snapshots().unwrap().is_empty());
}

#[test]
fn restore_reports_read_back_verification_of_every_written_byte() {
    let f = fixture();
    let out = f.sb.path("verified.img");
    let report = restore_whole_disk_bundle_with(&f.repo, &f.bundle, &out, &DiskRestoreOptions::default()).unwrap();
    assert_eq!(report.verified_bytes, report.bytes_written + 34 * SECTOR + 33 * SECTOR);
}

#[test]
fn raw_partition_snapshots_cover_every_byte_so_read_back_checks_the_whole_esp() {
    let f = fixture();
    let snapshots = f.repo.list_snapshots().unwrap();
    for (i, record) in f.bundle.partitions.iter().enumerate().take(2) {
        // ESP and MSR are raw copies: chunks must tile [0, length) with no gaps or overlaps.
        let snap = snapshots.iter().find(|s| s.id == record.volume_snapshot_id).unwrap();
        let mut expected = 0u64;
        for chunk in &snap.partitions[0].chunks {
            assert_eq!(chunk.offset, expected, "partition {i} has a gap or overlap at {expected}");
            expected += chunk.plain_len as u64;
        }
        assert_eq!(expected, record.length_bytes, "partition {i} snapshot does not cover the whole partition");
        // Each chunk ID is the BLAKE3 of the captured plaintext, which is what read-back compares against.
        for chunk in &snap.partitions[0].chunks {
            assert_eq!(blake3::hash(&f.repo.get_chunk(&chunk.id).unwrap()).to_hex().as_str(), chunk.id);
        }
    }
    let report = restore_whole_disk_bundle_with(&f.repo, &f.bundle, &f.sb.path("cover.img"), &DiskRestoreOptions::default()).unwrap();
    let esp = &f.bundle.partitions[0];
    assert!(report.verified_bytes >= esp.length_bytes);
    assert_eq!(report.verified_bytes, report.bytes_written + 67 * SECTOR);
}
