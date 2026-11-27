//! Minimal dynamic (sparse) VirtualBox VDI v1.1 writer and reader.
//!
//! Only blocks that contain non-zero data are allocated, so a ~1 TB disk with
//! ~200 GB used produces a ~200 GB file. Layout:
//!   [0..72)        pre-header (text banner, signature 0xBEDA107F, version 1.1)
//!   [72..472)      header v1.1 (400 bytes)
//!   [off_blocks..) block map: one u32 per 1 MiB block (0xFFFFFFFF = unallocated / zero)
//!   [off_data..)   allocated blocks, in allocation order

use std::fs::{File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;
use uuid::Uuid;

pub const VDI_BLOCK_SIZE: u64 = 1024 * 1024;
const VDI_SIGNATURE: u32 = 0xBEDA_107F;
const VDI_VERSION_1_1: u32 = 0x0001_0001;
const VDI_HEADER_OFFSET: usize = 72;
const VDI_HEADER_SIZE: u32 = 400;
const VDI_TYPE_NORMAL_DYNAMIC: u32 = 1;
const OFF_BLOCKS: u64 = 512;
const UNALLOCATED: u32 = 0xFFFF_FFFF;
const BANNER: &[u8] = b"<<< Oracle VM VirtualBox Disk Image >>>\n";

fn align_up(v: u64, a: u64) -> u64 {
    v.div_ceil(a) * a
}

fn invalid(msg: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, msg.into())
}

#[derive(Debug, Clone, Copy)]
pub struct VdiStats {
    pub virtual_size: u64,
    pub total_blocks: u32,
    pub allocated_blocks: u32,
    pub file_size: u64,
}

pub struct SparseVdiWriter {
    file: File,
    disk_size: u64,
    block_map: Vec<u32>,
    allocated: u32,
    off_data: u64,
}

impl SparseVdiWriter {
    /// Creates a new sparse VDI. Refuses to overwrite an existing file.
    pub fn create(path: &Path, disk_size: u64) -> io::Result<Self> {
        if disk_size == 0 || disk_size % 512 != 0 {
            return Err(invalid(format!("VDI size {disk_size} must be a non-zero multiple of 512")));
        }
        let blocks = disk_size.div_ceil(VDI_BLOCK_SIZE);
        if blocks >= UNALLOCATED as u64 {
            return Err(invalid("disk too large for VDI block map"));
        }
        let off_data = align_up(OFF_BLOCKS + blocks * 4, VDI_BLOCK_SIZE);
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(path)
            .map_err(|e| io::Error::new(e.kind(), format!("create {}: {e}", path.display())))?;
        file.set_len(off_data)?;
        Ok(Self {
            file,
            disk_size,
            block_map: vec![UNALLOCATED; blocks as usize],
            allocated: 0,
            off_data,
        })
    }

    pub fn disk_size(&self) -> u64 {
        self.disk_size
    }

    fn ensure_block(&mut self, idx: usize) -> io::Result<u64> {
        if self.block_map[idx] == UNALLOCATED {
            self.block_map[idx] = self.allocated;
            self.allocated += 1;
            // Extending the file yields zero-filled space for the new block.
            self.file
                .set_len(self.off_data + self.allocated as u64 * VDI_BLOCK_SIZE)?;
        }
        Ok(self.off_data + self.block_map[idx] as u64 * VDI_BLOCK_SIZE)
    }

    /// Writes `data` at virtual disk `offset`. All-zero ranges in unallocated blocks are skipped.
    pub fn write_at(&mut self, offset: u64, data: &[u8]) -> io::Result<()> {
        let end = offset
            .checked_add(data.len() as u64)
            .ok_or_else(|| invalid("offset overflow"))?;
        if end > self.disk_size {
            return Err(invalid(format!(
                "write {offset}..{end} exceeds virtual disk size {}",
                self.disk_size
            )));
        }
        let mut pos = 0usize;
        while pos < data.len() {
            let abs = offset + pos as u64;
            let idx = (abs / VDI_BLOCK_SIZE) as usize;
            let in_block = abs % VDI_BLOCK_SIZE;
            let n = ((VDI_BLOCK_SIZE - in_block) as usize).min(data.len() - pos);
            let slice = &data[pos..pos + n];
            if !(self.block_map[idx] == UNALLOCATED && slice.iter().all(|&b| b == 0)) {
                let base = self.ensure_block(idx)?;
                self.file.seek(SeekFrom::Start(base + in_block))?;
                self.file.write_all(slice)?;
            }
            pos += n;
        }
        Ok(())
    }

    /// Writes the header and block map, flushes, and returns allocation stats.
    pub fn finish(mut self) -> io::Result<VdiStats> {
        let mut hdr = vec![0u8; OFF_BLOCKS as usize];
        hdr[..BANNER.len()].copy_from_slice(BANNER);
        put_u32(&mut hdr, 64, VDI_SIGNATURE);
        put_u32(&mut hdr, 68, VDI_VERSION_1_1);

        let h = VDI_HEADER_OFFSET;
        put_u32(&mut hdr, h, VDI_HEADER_SIZE);
        put_u32(&mut hdr, h + 4, VDI_TYPE_NORMAL_DYNAMIC);
        put_u32(&mut hdr, h + 8, 0); // flags
        let comment = b"Created by Snapgeist";
        hdr[h + 12..h + 12 + comment.len()].copy_from_slice(comment);
        put_u32(&mut hdr, h + 268, OFF_BLOCKS as u32);
        put_u32(&mut hdr, h + 272, self.off_data as u32);
        // Legacy geometry: cylinders, heads, sectors, sector size
        let cylinders = (self.disk_size / (16 * 63 * 512)).min(16383) as u32;
        put_u32(&mut hdr, h + 276, cylinders);
        put_u32(&mut hdr, h + 280, 16);
        put_u32(&mut hdr, h + 284, 63);
        put_u32(&mut hdr, h + 288, 512);
        put_u64(&mut hdr, h + 296, self.disk_size);
        put_u32(&mut hdr, h + 304, VDI_BLOCK_SIZE as u32);
        put_u32(&mut hdr, h + 308, 0); // extra data per block
        put_u32(&mut hdr, h + 312, self.block_map.len() as u32);
        put_u32(&mut hdr, h + 316, self.allocated);
        hdr[h + 320..h + 336].copy_from_slice(Uuid::new_v4().as_bytes()); // create UUID
        hdr[h + 336..h + 352].copy_from_slice(Uuid::new_v4().as_bytes()); // modify UUID
        // linkage UUID, parent-modify UUID, and LCHS geometry stay zero

        self.file.seek(SeekFrom::Start(0))?;
        self.file.write_all(&hdr)?;

        let mut map = Vec::with_capacity(self.block_map.len() * 4);
        for b in &self.block_map {
            map.extend_from_slice(&b.to_le_bytes());
        }
        self.file.seek(SeekFrom::Start(OFF_BLOCKS))?;
        self.file.write_all(&map)?;
        self.file.sync_all()?;

        Ok(VdiStats {
            virtual_size: self.disk_size,
            total_blocks: self.block_map.len() as u32,
            allocated_blocks: self.allocated,
            file_size: self.file.metadata()?.len(),
        })
    }
}

pub struct VdiReader {
    file: File,
    disk_size: u64,
    block_size: u64,
    block_map: Vec<u32>,
    off_data: u64,
}

impl VdiReader {
    pub fn open(path: &Path) -> io::Result<Self> {
        let mut file = File::open(path)?;
        let mut hdr = vec![0u8; VDI_HEADER_OFFSET + VDI_HEADER_SIZE as usize];
        file.read_exact(&mut hdr)?;
        if get_u32(&hdr, 64) != VDI_SIGNATURE {
            return Err(invalid("not a VDI file (bad signature)"));
        }
        let h = VDI_HEADER_OFFSET;
        let off_blocks = get_u32(&hdr, h + 268) as u64;
        let off_data = get_u32(&hdr, h + 272) as u64;
        let disk_size = get_u64(&hdr, h + 296);
        let block_size = get_u32(&hdr, h + 304) as u64;
        let blocks = get_u32(&hdr, h + 312) as usize;
        let mut raw = vec![0u8; blocks * 4];
        file.seek(SeekFrom::Start(off_blocks))?;
        file.read_exact(&mut raw)?;
        let block_map = raw.chunks_exact(4).map(|c| get_u32(c, 0)).collect();
        Ok(Self { file, disk_size, block_size, block_map, off_data })
    }

    pub fn disk_size(&self) -> u64 {
        self.disk_size
    }

    pub fn allocated_blocks(&self) -> usize {
        self.block_map.iter().filter(|&&b| b != UNALLOCATED).count()
    }

    /// Reads virtual disk bytes; unallocated blocks read as zeros.
    pub fn read_at(&mut self, offset: u64, buf: &mut [u8]) -> io::Result<()> {
        if offset + buf.len() as u64 > self.disk_size {
            return Err(invalid("read beyond end of virtual disk"));
        }
        let mut pos = 0usize;
        while pos < buf.len() {
            let abs = offset + pos as u64;
            let idx = (abs / self.block_size) as usize;
            let in_block = abs % self.block_size;
            let n = ((self.block_size - in_block) as usize).min(buf.len() - pos);
            let entry = self.block_map[idx];
            if entry == UNALLOCATED {
                buf[pos..pos + n].fill(0);
            } else {
                self.file
                    .seek(SeekFrom::Start(self.off_data + entry as u64 * self.block_size + in_block))?;
                self.file.read_exact(&mut buf[pos..pos + n])?;
            }
            pos += n;
        }
        Ok(())
    }
}

fn put_u32(b: &mut [u8], at: usize, v: u32) {
    b[at..at + 4].copy_from_slice(&v.to_le_bytes());
}
fn put_u64(b: &mut [u8], at: usize, v: u64) {
    b[at..at + 8].copy_from_slice(&v.to_le_bytes());
}
fn get_u32(b: &[u8], at: usize) -> u32 {
    u32::from_le_bytes(b[at..at + 4].try_into().unwrap())
}
fn get_u64(b: &[u8], at: usize) -> u64 {
    u64::from_le_bytes(b[at..at + 8].try_into().unwrap())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sparse_vdi_roundtrip_allocates_only_nonzero_blocks() {
        let dir = std::env::temp_dir().join(format!("ad-vdi-{}", Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("disk.vdi");
        let mib = VDI_BLOCK_SIZE as usize;
        let disk_size = 8 * VDI_BLOCK_SIZE + 1536;
        let mut expected = vec![0u8; disk_size as usize];

        let mut w = SparseVdiWriter::create(&path, disk_size).unwrap();
        // GPT-like head (block 0)
        let head: Vec<u8> = (0..17408u32).map(|i| (i % 251) as u8 | 1).collect();
        w.write_at(0, &head).unwrap();
        expected[..head.len()].copy_from_slice(&head);
        // Write crossing the block 2/3 boundary
        let cross = vec![0xABu8; 300];
        let off = 3 * mib - 100;
        w.write_at(off as u64, &cross).unwrap();
        expected[off..off + 300].copy_from_slice(&cross);
        // All-zero write must not allocate (block 5)
        w.write_at(5 * VDI_BLOCK_SIZE, &vec![0u8; mib]).unwrap();
        // Tail (backup GPT) spanning blocks 7 and 8
        let tail = vec![0x5Au8; 16896];
        let toff = disk_size as usize - tail.len();
        w.write_at(toff as u64, &tail).unwrap();
        expected[toff..].copy_from_slice(&tail);
        // Out-of-range write is rejected
        assert!(w.write_at(disk_size - 10, &[1u8; 20]).is_err());

        let stats = w.finish().unwrap();
        assert_eq!(stats.allocated_blocks, 5);
        assert_eq!(stats.total_blocks, 9);
        assert!(stats.file_size < disk_size, "sparse file must be smaller than virtual size");

        let mut r = VdiReader::open(&path).unwrap();
        assert_eq!(r.disk_size(), disk_size);
        assert_eq!(r.allocated_blocks(), 5);
        let mut actual = vec![0u8; disk_size as usize];
        r.read_at(0, &mut actual).unwrap();
        assert!(actual == expected, "VDI contents differ from expected image");

        // Refuses to overwrite an existing image
        assert!(SparseVdiWriter::create(&path, disk_size).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
