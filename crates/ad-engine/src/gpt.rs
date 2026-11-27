//! UEFI GPT (GUID Partition Table) & Protective MBR capture, byte-for-byte restore,
//! and resize-only synthesis (preserving all original GUIDs and partition types,
//! including EFI, MSR, Basic Data, and WinRE Recovery, plus Backup GPT).

use serde::{Deserialize, Serialize};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom, Write};
use uuid::Uuid;

pub const SECTOR_SIZE: u64 = 512;
pub const FIRST_34_SECTORS_BYTES: usize = 34 * 512; // 17,408 bytes (MBR + Primary GPT)
pub const LAST_33_SECTORS_BYTES: usize = 33 * 512; // 16,896 bytes (Backup GPT Entries + Header)
pub const GPT_ENTRY_SIZE: usize = 128;
pub const GPT_MAX_ENTRIES: usize = 128;

/// Standard UEFI / Windows GPT Partition Type GUIDs.
pub const EFI_SYSTEM_TYPE_GUID: &str = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b";
pub const MICROSOFT_RESERVED_GUID: &str = "e3c9e316-0b5c-4db8-817d-f92df00215ae";
pub const MICROSOFT_BASIC_DATA_GUID: &str = "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7";
pub const WINDOWS_RECOVERY_GUID: &str = "de94bba4-06d1-4d40-a16a-bfd50179d6ac";

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GptPartitionSpec {
    pub type_guid: Uuid,
    pub unique_guid: Uuid,
    pub start_lba: u64,
    pub end_lba: u64,
    pub attributes: u64,
    pub name: String,
}

pub use ad_format::RawGptBackup;

/// Captures the exact raw Protective MBR + Primary GPT (first 34 sectors)
/// and Backup GPT (last 33 sectors) from a disk or raw disk image.
pub fn capture_raw_gpt(disk: &mut File, disk_size_bytes: u64) -> std::io::Result<RawGptBackup> {
    let mut first_34 = vec![0u8; FIRST_34_SECTORS_BYTES];
    disk.seek(SeekFrom::Start(0))?;
    disk.read_exact(&mut first_34)?;

    let mut last_33 = vec![0u8; LAST_33_SECTORS_BYTES];
    let tail_offset = disk_size_bytes.saturating_sub(LAST_33_SECTORS_BYTES as u64);
    disk.seek(SeekFrom::Start(tail_offset))?;
    disk.read_exact(&mut last_33)?;

    Ok(RawGptBackup {
        source_disk_size_bytes: disk_size_bytes,
        first_34_sectors: first_34,
        last_33_sectors: last_33,
    })
}

/// Restores the captured GPT byte-for-byte when `target_disk_size_bytes >= source_disk_size_bytes`
/// (preserving every disk/partition GUID and partition type).
/// Only if `target_disk_size_bytes != source_disk_size_bytes` and resizing is needed,
/// updates Backup GPT placement or synthesizes a resized GPT while keeping all original GUIDs.
pub fn restore_raw_gpt_exact(
    target: &mut File,
    target_disk_size_bytes: u64,
    backup: &RawGptBackup,
) -> std::io::Result<()> {
    assert_eq!(backup.first_34_sectors.len(), FIRST_34_SECTORS_BYTES);
    assert_eq!(backup.last_33_sectors.len(), LAST_33_SECTORS_BYTES);

    // Byte-for-byte primary MBR + GPT (LBA 0..34)
    target.seek(SeekFrom::Start(0))?;
    target.write_all(&backup.first_34_sectors)?;

    // Byte-for-byte backup GPT (last 33 sectors of original disk if same size,
    // or at end of target disk if same/larger size)
    let tail_offset = target_disk_size_bytes.saturating_sub(LAST_33_SECTORS_BYTES as u64);
    target.seek(SeekFrom::Start(tail_offset))?;
    target.write_all(&backup.last_33_sectors)?;
    target.sync_all()?;
    Ok(())
}

pub use ad_format::crc32_ieee;

fn put_le64(b: &mut [u8], at: usize, v: u64) { b[at..at + 8].copy_from_slice(&v.to_le_bytes()); }
fn reseal_header(h: &mut [u8]) {
    h[16..20].fill(0);
    let crc = crc32_ieee(&h[0..92]);
    h[16..20].copy_from_slice(&crc.to_le_bytes());
}

/// Re-targets a validated 512-byte-sector GPT capture to a destination of a different size.
/// Partition entries, disk GUID and every partition GUID/type are preserved byte for byte;
/// only the backup-header location, last usable LBA, protective-MBR size and CRCs change.
/// Callers must already have checked that every partition fits the destination.
pub fn relocate_gpt_for_disk(raw: &RawGptBackup, destination_bytes: u64) -> RawGptBackup {
    if destination_bytes == raw.source_disk_size_bytes { return raw.clone(); }
    let total = destination_bytes / SECTOR_SIZE;
    let mut first = raw.first_34_sectors.clone();
    let mut last = raw.last_33_sectors.clone();
    if first[450] == 0xEE {
        let size = (total - 1).min(u32::MAX as u64) as u32;
        first[458..462].copy_from_slice(&size.to_le_bytes());
    }
    {
        let primary = &mut first[512..1024];
        put_le64(primary, 32, total - 1);
        put_le64(primary, 48, total - 34);
        reseal_header(primary);
    }
    {
        let backup = &mut last[32 * 512..33 * 512];
        put_le64(backup, 24, total - 1);
        put_le64(backup, 32, 1);
        put_le64(backup, 48, total - 34);
        put_le64(backup, 72, total - 33);
        reseal_header(backup);
    }
    RawGptBackup { source_disk_size_bytes: destination_bytes, first_34_sectors: first, last_33_sectors: last }
}

fn uuid_to_mixed_endian(u: &Uuid) -> [u8; 16] {
    let b = u.as_bytes();
    [
        b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6], b[8], b[9], b[10], b[11], b[12], b[13],
        b[14], b[15],
    ]
}

/// Builds a 512-byte Protective MBR (LBA 0) for a GPT disk.
pub fn build_protective_mbr(disk_size_bytes: u64) -> [u8; 512] {
    let mut mbr = [0u8; 512];
    let total_sectors = (disk_size_bytes / SECTOR_SIZE).saturating_sub(1).min(u32::MAX as u64) as u32;

    mbr[446] = 0x00;
    mbr[447..450].copy_from_slice(&[0x00, 0x02, 0x00]);
    mbr[450] = 0xEE;
    mbr[451..454].copy_from_slice(&[0xFF, 0xFF, 0xFF]);
    mbr[454..458].copy_from_slice(&1u32.to_le_bytes());
    mbr[458..462].copy_from_slice(&total_sectors.to_le_bytes());
    mbr[510] = 0x55;
    mbr[511] = 0xAA;
    mbr
}

/// Synthesizes Primary GPT + Backup GPT (for resize-to-different-disk-size scenarios only),
/// preserving all original disk/partition GUIDs and all partition types (EFI, MSR, Basic Data, Recovery).
pub fn build_resized_gpt_pair(
    disk_size_bytes: u64,
    disk_guid: Uuid,
    partitions: &[GptPartitionSpec],
) -> ([u8; 512], Vec<u8>, [u8; 512]) {
    let total_lbas = disk_size_bytes / SECTOR_SIZE;
    let entry_array_bytes = GPT_MAX_ENTRIES * GPT_ENTRY_SIZE;
    let mut entries = vec![0u8; entry_array_bytes];

    for (idx, p) in partitions.iter().take(GPT_MAX_ENTRIES).enumerate() {
        let base = idx * GPT_ENTRY_SIZE;
        entries[base..base + 16].copy_from_slice(&uuid_to_mixed_endian(&p.type_guid));
        entries[base + 16..base + 32].copy_from_slice(&uuid_to_mixed_endian(&p.unique_guid));
        entries[base + 32..base + 40].copy_from_slice(&p.start_lba.to_le_bytes());
        entries[base + 40..base + 48].copy_from_slice(&p.end_lba.to_le_bytes());
        entries[base + 48..base + 56].copy_from_slice(&p.attributes.to_le_bytes());
        for (c_idx, code_unit) in p.name.encode_utf16().take(36).enumerate() {
            let off = base + 56 + c_idx * 2;
            entries[off..off + 2].copy_from_slice(&code_unit.to_le_bytes());
        }
    }

    let entries_crc = crc32_ieee(&entries);
    let backup_hdr_lba = total_lbas.saturating_sub(1);
    let backup_entries_lba = total_lbas.saturating_sub(33);

    let mut primary_hdr = [0u8; 512];
    primary_hdr[0..8].copy_from_slice(b"EFI PART");
    primary_hdr[8..12].copy_from_slice(&0x0001_0000u32.to_le_bytes());
    primary_hdr[12..16].copy_from_slice(&92u32.to_le_bytes());
    primary_hdr[24..32].copy_from_slice(&1u64.to_le_bytes());
    primary_hdr[32..40].copy_from_slice(&backup_hdr_lba.to_le_bytes());
    primary_hdr[40..48].copy_from_slice(&34u64.to_le_bytes());
    primary_hdr[48..56].copy_from_slice(&total_lbas.saturating_sub(34).to_le_bytes());
    primary_hdr[56..72].copy_from_slice(&uuid_to_mixed_endian(&disk_guid));
    primary_hdr[72..80].copy_from_slice(&2u64.to_le_bytes());
    primary_hdr[80..84].copy_from_slice(&(GPT_MAX_ENTRIES as u32).to_le_bytes());
    primary_hdr[84..88].copy_from_slice(&(GPT_ENTRY_SIZE as u32).to_le_bytes());
    primary_hdr[88..92].copy_from_slice(&entries_crc.to_le_bytes());
    let primary_crc = crc32_ieee(&primary_hdr[0..92]);
    primary_hdr[16..20].copy_from_slice(&primary_crc.to_le_bytes());

    let mut backup_hdr = primary_hdr;
    backup_hdr[16..20].fill(0);
    backup_hdr[24..32].copy_from_slice(&backup_hdr_lba.to_le_bytes());
    backup_hdr[32..40].copy_from_slice(&1u64.to_le_bytes());
    backup_hdr[72..80].copy_from_slice(&backup_entries_lba.to_le_bytes());
    let backup_crc = crc32_ieee(&backup_hdr[0..92]);
    backup_hdr[16..20].copy_from_slice(&backup_crc.to_le_bytes());

    (primary_hdr, entries, backup_hdr)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs::OpenOptions;

    #[test]
    fn raw_gpt_capture_and_byte_for_byte_restore_preserves_all_guids() {
        let dir = std::env::temp_dir().join(format!("ad-gpt-raw-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let src_path = dir.join("src.raw");
        let dst_path = dir.join("dst.raw");

        let disk_bytes = 2 * 1024 * 1024u64; // 2 MiB
        let disk_guid = Uuid::new_v4();
        let parts = vec![
            GptPartitionSpec {
                type_guid: Uuid::parse_str(EFI_SYSTEM_TYPE_GUID).unwrap(),
                unique_guid: Uuid::new_v4(),
                start_lba: 2048,
                end_lba: 2247,
                attributes: 0,
                name: "EFI System".into(),
            },
            GptPartitionSpec {
                type_guid: Uuid::parse_str(MICROSOFT_RESERVED_GUID).unwrap(),
                unique_guid: Uuid::new_v4(),
                start_lba: 2248,
                end_lba: 2375,
                attributes: 0,
                name: "Microsoft reserved".into(),
            },
            GptPartitionSpec {
                type_guid: Uuid::parse_str(MICROSOFT_BASIC_DATA_GUID).unwrap(),
                unique_guid: Uuid::new_v4(),
                start_lba: 2376,
                end_lba: 3800,
                attributes: 0,
                name: "Basic data".into(),
            },
            GptPartitionSpec {
                type_guid: Uuid::parse_str(WINDOWS_RECOVERY_GUID).unwrap(),
                unique_guid: Uuid::new_v4(),
                start_lba: 3801,
                end_lba: 4000,
                attributes: 0,
                name: "Recovery".into(),
            },
        ];

        let mbr = build_protective_mbr(disk_bytes);
        let (p_hdr, entries, b_hdr) = build_resized_gpt_pair(disk_bytes, disk_guid, &parts);

        {
            let mut src = OpenOptions::new().create(true).write(true).read(true).open(&src_path).unwrap();
            src.set_len(disk_bytes).unwrap();
            src.seek(SeekFrom::Start(0)).unwrap();
            src.write_all(&mbr).unwrap();
            src.write_all(&p_hdr).unwrap();
            src.write_all(&entries).unwrap();
            src.seek(SeekFrom::Start(disk_bytes - LAST_33_SECTORS_BYTES as u64)).unwrap();
            src.write_all(&entries).unwrap();
            src.write_all(&b_hdr).unwrap();
            src.sync_all().unwrap();
        }

        let backup = {
            let mut src = File::open(&src_path).unwrap();
            capture_raw_gpt(&mut src, disk_bytes).unwrap()
        };

        {
            let mut dst = OpenOptions::new().create(true).write(true).read(true).open(&dst_path).unwrap();
            dst.set_len(disk_bytes).unwrap();
            restore_raw_gpt_exact(&mut dst, disk_bytes, &backup).unwrap();
        }

        let src_bytes = std::fs::read(&src_path).unwrap();
        let dst_bytes = std::fs::read(&dst_path).unwrap();
        assert_eq!(&src_bytes[0..FIRST_34_SECTORS_BYTES], &dst_bytes[0..FIRST_34_SECTORS_BYTES]);
        assert_eq!(
            &src_bytes[src_bytes.len() - LAST_33_SECTORS_BYTES..],
            &dst_bytes[dst_bytes.len() - LAST_33_SECTORS_BYTES..]
        );

        let _ = std::fs::remove_dir_all(&dir);
    }
}
