//! Structural validation of captured GPT sectors. Restores write these bytes
//! verbatim, so they must describe a standard 512-byte-sector GPT that agrees
//! with the bundle's partition records before any destination is touched.
use crate::{FormatError, RawGptBackup, Result};
use uuid::Uuid;

const SECTOR: u64 = 512;
const ENTRY_COUNT: usize = 128;
const ENTRY_SIZE: usize = 128;
const ENTRY_ARRAY_BYTES: usize = ENTRY_COUNT * ENTRY_SIZE; // 32 sectors

/// Standard IEEE 802.3 CRC32 (used by UEFI GPT headers and partition entry arrays).
pub fn crc32_ieee(data: &[u8]) -> u32 {
    let mut crc = 0xFFFF_FFFFu32;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            let mask = (crc & 1).wrapping_neg();
            crc = (crc >> 1) ^ (0xEDB8_8320 & mask);
        }
    }
    !crc
}

/// A non-empty GPT partition entry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GptEntry {
    pub index: usize,
    pub type_guid: Uuid,
    pub first_lba: u64,
    pub last_lba: u64,
}

impl GptEntry {
    pub fn offset_bytes(&self) -> u64 { self.first_lba * SECTOR }
    pub fn length_bytes(&self) -> u64 { (self.last_lba - self.first_lba + 1) * SECTOR }
}

fn invalid(message: &str) -> FormatError { FormatError::InvalidFormat(format!("Captured GPT: {message}")) }
fn le32(b: &[u8], at: usize) -> u32 { u32::from_le_bytes(b[at..at + 4].try_into().unwrap()) }
fn le64(b: &[u8], at: usize) -> u64 { u64::from_le_bytes(b[at..at + 8].try_into().unwrap()) }
fn mixed_endian_guid(b: &[u8]) -> Uuid {
    Uuid::from_bytes([b[3], b[2], b[1], b[0], b[5], b[4], b[7], b[6], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]])
}

/// Checks one GPT header and returns its (first_usable, last_usable) LBAs.
fn check_header(header: &[u8], entries: &[u8], my_lba: u64, alternate_lba: u64, entries_lba: u64, total_lbas: u64, which: &str) -> Result<(u64, u64)> {
    if &header[0..8] != b"EFI PART" { return Err(invalid(&format!("{which} header signature is missing"))); }
    if le32(header, 8) != 0x0001_0000 || le32(header, 12) != 92 || le32(header, 20) != 0 {
        return Err(invalid(&format!("{which} header has an unsupported revision or size")));
    }
    let mut zeroed = header[0..92].to_vec();
    zeroed[16..20].fill(0);
    if crc32_ieee(&zeroed) != le32(header, 16) { return Err(invalid(&format!("{which} header CRC mismatch"))); }
    if le64(header, 24) != my_lba || le64(header, 32) != alternate_lba || le64(header, 72) != entries_lba {
        return Err(invalid(&format!("{which} header locations do not match the captured disk size")));
    }
    if le32(header, 80) as usize != ENTRY_COUNT || le32(header, 84) as usize != ENTRY_SIZE {
        return Err(invalid(&format!("{which} header uses a non-standard partition entry array")));
    }
    if crc32_ieee(entries) != le32(header, 88) { return Err(invalid(&format!("{which} partition entry array CRC mismatch"))); }
    let (first, last) = (le64(header, 40), le64(header, 48));
    if first < 34 || last < first || last > total_lbas - 34 { return Err(invalid(&format!("{which} usable LBA range is invalid"))); }
    Ok((first, last))
}

/// Validates the protective MBR, primary and backup GPT, and returns the non-empty entries.
pub fn validate_captured_gpt(raw: &RawGptBackup) -> Result<Vec<GptEntry>> {
    let disk = raw.source_disk_size_bytes;
    if disk < 68 * SECTOR || disk % SECTOR != 0 || raw.first_34_sectors.len() != 34 * 512 || raw.last_33_sectors.len() != 33 * 512 {
        return Err(invalid("unsupported geometry; only complete 512-byte-sector captures are supported"));
    }
    let total = disk / SECTOR;
    let first = &raw.first_34_sectors;
    let last = &raw.last_33_sectors;
    if first[510..512] != [0x55, 0xAA] || first[450] != 0xEE { return Err(invalid("protective MBR is missing")); }
    let primary_entries = &first[1024..1024 + ENTRY_ARRAY_BYTES];
    let backup_entries = &last[..ENTRY_ARRAY_BYTES];
    let primary = check_header(&first[512..1024], primary_entries, 1, total - 1, 2, total, "primary")?;
    let backup = check_header(&last[ENTRY_ARRAY_BYTES..ENTRY_ARRAY_BYTES + 512], backup_entries, total - 1, 1, total - 33, total, "backup")?;
    if primary != backup || first[512 + 56..512 + 72] != last[ENTRY_ARRAY_BYTES + 56..ENTRY_ARRAY_BYTES + 72] || primary_entries != backup_entries {
        return Err(invalid("primary and backup GPT disagree"));
    }
    let (first_usable, last_usable) = primary;
    let mut entries = Vec::new();
    for index in 0..ENTRY_COUNT {
        let e = &primary_entries[index * ENTRY_SIZE..(index + 1) * ENTRY_SIZE];
        if e[0..16].iter().all(|&b| b == 0) { continue; }
        let (first_lba, last_lba) = (le64(e, 32), le64(e, 40));
        if first_lba < first_usable || last_lba < first_lba || last_lba > last_usable {
            return Err(invalid(&format!("partition entry {} lies outside the usable range", index + 1)));
        }
        entries.push(GptEntry { index, type_guid: mixed_endian_guid(&e[0..16]), first_lba, last_lba });
    }
    let mut sorted: Vec<_> = entries.iter().map(|e| (e.first_lba, e.last_lba)).collect();
    sorted.sort_unstable();
    if sorted.windows(2).any(|w| w[0].1 >= w[1].0) { return Err(invalid("partition entries overlap")); }
    Ok(entries)
}
