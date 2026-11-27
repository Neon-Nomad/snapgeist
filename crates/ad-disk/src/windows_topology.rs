//! Windows storage-stack queries that fill the platform-independent `topology` types:
//! real disk capacity/sector size (`IOCTL_DISK_GET_DRIVE_GEOMETRY_EX`), stable device
//! identity (device number, vendor/product/serial, layout signature), and the
//! volume-to-disk extent map (`FindFirstVolumeW` + `IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS`).
//! Metadata queries open devices with zero access rights where Windows allows it.
use crate::topology::{DiskGeometry, DiskIdentity, VolumeExtent, VolumeRecord};
use crate::{DiskError, Result};
use std::ffi::OsStr;
use std::os::windows::ffi::OsStrExt;
use std::os::windows::io::{AsRawHandle, FromRawHandle};
use windows::core::PCWSTR;
use windows::Win32::Foundation::{CloseHandle, ERROR_INVALID_FUNCTION, HANDLE};
use windows::Win32::Storage::FileSystem::{
    CreateFileW, FindFirstVolumeW, FindNextVolumeW, FindVolumeClose, GetDriveTypeW, GetVolumeInformationW,
    GetVolumeNameForVolumeMountPointW, GetVolumePathNameW, GetVolumePathNamesForVolumeNameW,
    FILE_FLAGS_AND_ATTRIBUTES, FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING,
};
use windows::Win32::System::Ioctl::{
    IOCTL_DISK_GET_DRIVE_GEOMETRY_EX, IOCTL_DISK_GET_DRIVE_LAYOUT_EX, IOCTL_DISK_GET_LENGTH_INFO,
    IOCTL_DISK_GET_PARTITION_INFO_EX, IOCTL_DISK_UPDATE_PROPERTIES, IOCTL_STORAGE_GET_DEVICE_NUMBER, IOCTL_STORAGE_QUERY_PROPERTY,
};
use windows::Win32::System::IO::DeviceIoControl;

const IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS: u32 = 0x0056_0000;
const FSCTL_LOCK_VOLUME: u32 = 0x0009_0018;
const FSCTL_DISMOUNT_VOLUME: u32 = 0x0009_0020;
const ACCESS_NONE: u32 = 0;
const GENERIC_READ: u32 = 0x8000_0000;
const GENERIC_READ_WRITE: u32 = 0xC000_0000;
const DRIVE_REMOVABLE: u32 = 2;
const DRIVE_REMOTE: u32 = 4;
const DRIVE_CDROM: u32 = 5;

fn wide(s: &str) -> Vec<u16> { OsStr::new(s).encode_wide().chain(std::iter::once(0)).collect() }
fn from_wide(buf: &[u16]) -> String { String::from_utf16_lossy(&buf[..buf.iter().position(|&c| c == 0).unwrap_or(buf.len())]) }
fn err(context: &str, e: impl std::fmt::Display) -> DiskError { DiskError::VolumeError(format!("{context}: {e}")) }
fn le32(b: &[u8], at: usize) -> u32 { u32::from_le_bytes(b[at..at + 4].try_into().unwrap()) }
fn le64(b: &[u8], at: usize) -> u64 { u64::from_le_bytes(b[at..at + 8].try_into().unwrap()) }

/// Closes the handle on drop. A held volume handle also keeps its FSCTL lock.
pub struct OwnedHandle(HANDLE);
impl Drop for OwnedHandle { fn drop(&mut self) { unsafe { let _ = CloseHandle(self.0); } } }

fn open(path: &str, access: u32) -> windows::core::Result<OwnedHandle> {
    let w = wide(path);
    let h = unsafe { CreateFileW(PCWSTR(w.as_ptr()), access, FILE_SHARE_READ | FILE_SHARE_WRITE, None, OPEN_EXISTING, FILE_FLAGS_AND_ATTRIBUTES(0), None)? };
    Ok(OwnedHandle(h))
}

fn ioctl(h: HANDLE, code: u32, input: Option<&[u8]>, out: &mut [u8]) -> windows::core::Result<usize> {
    let mut returned = 0u32;
    unsafe {
        DeviceIoControl(h, code, input.map(|i| i.as_ptr() as *const _), input.map_or(0, |i| i.len() as u32),
            if out.is_empty() { None } else { Some(out.as_mut_ptr() as *mut _) }, out.len() as u32, Some(&mut returned), None)?;
    }
    Ok(returned as usize)
}

fn format_guid(b: &[u8]) -> String {
    format!("{:08x}-{:04x}-{:04x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        le32(b, 0), u16::from_le_bytes([b[4], b[5]]), u16::from_le_bytes([b[6], b[7]]), b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])
}

fn geometry_from_handle(h: HANDLE, path: &str) -> Result<DiskGeometry> {
    let mut buf = vec![0u8; 256];
    let n = ioctl(h, IOCTL_DISK_GET_DRIVE_GEOMETRY_EX, None, &mut buf).map_err(|e| err(&format!("IOCTL_DISK_GET_DRIVE_GEOMETRY_EX({path})"), e))?;
    if n < 32 { return Err(err(path, "geometry response too small")); }
    // DISK_GEOMETRY: Cylinders i64 @0, MediaType @8, TracksPerCylinder @12, SectorsPerTrack @16, BytesPerSector @20; DiskSize i64 @24.
    let geometry = DiskGeometry { length_bytes: le64(&buf, 24), logical_sector_size: le32(&buf, 20) };
    geometry.validate()?;
    Ok(geometry)
}

fn device_strings(h: HANDLE) -> (Option<String>, Option<String>, Option<String>) {
    // STORAGE_PROPERTY_QUERY { StorageDeviceProperty = 0, PropertyStandardQuery = 0 }
    let query = [0u8; 12];
    let mut buf = vec![0u8; 4096];
    let Ok(n) = ioctl(h, IOCTL_STORAGE_QUERY_PROPERTY, Some(&query), &mut buf) else { return (None, None, None) };
    let field = |at: usize| -> Option<String> {
        if n < at + 4 { return None; }
        let off = le32(&buf, at) as usize;
        if off == 0 || off >= n { return None; }
        let end = buf[off..n].iter().position(|&c| c == 0).map_or(n, |p| off + p);
        let s = String::from_utf8_lossy(&buf[off..end]).trim().to_string();
        (!s.is_empty()).then_some(s)
    };
    // STORAGE_DEVICE_DESCRIPTOR: VendorIdOffset @12, ProductIdOffset @16, SerialNumberOffset @24.
    (field(12), field(16), field(24))
}

fn layout_signature(h: HANDLE) -> (Option<String>, Option<String>) {
    let mut buf = vec![0u8; 64 * 1024];
    let Ok(n) = ioctl(h, IOCTL_DISK_GET_DRIVE_LAYOUT_EX, None, &mut buf) else { return (None, None) };
    if n < 24 { return (None, None); }
    // DRIVE_LAYOUT_INFORMATION_EX: PartitionStyle @0, PartitionCount @4, union @8 (MBR Signature u32 / GPT DiskId GUID).
    match le32(&buf, 0) {
        0 => (Some("MBR".into()), Some(format!("{:08x}", le32(&buf, 8)))),
        1 => (Some("GPT".into()), Some(format_guid(&buf[8..24]))),
        _ => (Some("RAW".into()), None),
    }
}

fn identity_from_handle(h: HANDLE, path: &str) -> Result<DiskIdentity> {
    let geometry = geometry_from_handle(h, path)?;
    let mut number = [0u8; 12];
    ioctl(h, IOCTL_STORAGE_GET_DEVICE_NUMBER, None, &mut number).map_err(|e| err(&format!("IOCTL_STORAGE_GET_DEVICE_NUMBER({path})"), e))?;
    let (vendor, product, serial) = device_strings(h);
    let (partition_style, layout_signature) = layout_signature(h);
    Ok(DiskIdentity { disk_number: le32(&number, 4), geometry, vendor, product, serial, partition_style, layout_signature })
}

/// Queries identity and real capacity of `\\.\PhysicalDriveN`. Opens with read access when
/// permitted (needed for the layout signature), otherwise with no access rights.
pub fn query_disk_identity(disk_path: &str) -> Result<DiskIdentity> {
    let handle = open(disk_path, GENERIC_READ).or_else(|_| open(disk_path, ACCESS_NONE)).map_err(|e| err(&format!("CreateFileW({disk_path})"), e))?;
    identity_from_handle(handle.0, disk_path)
}

/// Identity re-read from an already open (write) handle, so the device written is the device checked.
pub fn query_identity_of_open_disk(file: &std::fs::File, disk_path: &str) -> Result<DiskIdentity> {
    identity_from_handle(HANDLE(file.as_raw_handle() as _), disk_path)
}

/// Exact byte length of a volume/partition device.
pub fn query_device_length(device_path: &str) -> Result<u64> {
    let handle = open(device_path, GENERIC_READ).map_err(|e| err(&format!("CreateFileW({device_path})"), e))?;
    query_length_of_handle(handle.0, device_path)
}

pub fn query_length_of_open_device(file: &std::fs::File, device_path: &str) -> Result<u64> {
    query_length_of_handle(HANDLE(file.as_raw_handle() as _), device_path)
}

fn query_length_of_handle(h: HANDLE, path: &str) -> Result<u64> {
    let mut buf = [0u8; 8];
    ioctl(h, IOCTL_DISK_GET_LENGTH_INFO, None, &mut buf).map_err(|e| err(&format!("IOCTL_DISK_GET_LENGTH_INFO({path})"), e))?;
    Ok(u64::from_le_bytes(buf))
}

pub(crate) fn volume_extents(device: &str) -> windows::core::Result<Vec<VolumeExtent>> {
    let handle = open(device, ACCESS_NONE)?;
    let mut buf = vec![0u8; 64 * 1024];
    ioctl(handle.0, IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS, None, &mut buf)?;
    // VOLUME_DISK_EXTENTS: NumberOfDiskExtents @0, DISK_EXTENT[] @8 of {DiskNumber u32, pad, StartingOffset i64, ExtentLength i64}.
    let count = (le32(&buf, 0) as usize).min((buf.len() - 8) / 24);
    Ok((0..count).map(|i| { let at = 8 + i * 24; VolumeExtent { disk_number: le32(&buf, at), offset_bytes: le64(&buf, at + 8), length_bytes: le64(&buf, at + 16) } }).collect())
}

fn mount_points(guid_path: &str) -> Vec<String> {
    let w = wide(guid_path);
    let mut buf = vec![0u16; 4096];
    let mut len = 0u32;
    if unsafe { GetVolumePathNamesForVolumeNameW(PCWSTR(w.as_ptr()), Some(&mut buf), &mut len) }.is_err() { return Vec::new(); }
    buf[..len as usize].split(|&c| c == 0).filter(|s| !s.is_empty()).map(String::from_utf16_lossy).collect()
}

fn filesystem_name(guid_path: &str) -> Option<String> {
    let w = wide(guid_path);
    let mut fs = vec![0u16; 64];
    unsafe { GetVolumeInformationW(PCWSTR(w.as_ptr()), None, None, None, None, Some(&mut fs)) }.ok()?;
    Some(from_wide(&fs)).filter(|s| !s.is_empty())
}

/// Every local disk-backed volume with its disk extents. Optical and network volumes are
/// skipped; a fixed volume whose extents cannot be read is an error, because it could
/// belong to the disk being imaged or restored and the mapping would be ambiguous.
pub fn enumerate_volumes() -> Result<Vec<VolumeRecord>> {
    let mut name = vec![0u16; 1024];
    let find = unsafe { FindFirstVolumeW(&mut name) }.map_err(|e| err("FindFirstVolumeW", e))?;
    let mut volumes = Vec::new();
    let result = (|| -> Result<()> {
        loop {
            let guid_path = from_wide(&name);
            let w = wide(&guid_path);
            let drive_type = unsafe { GetDriveTypeW(PCWSTR(w.as_ptr())) };
            if drive_type != DRIVE_CDROM && drive_type != DRIVE_REMOTE {
                match volume_extents(guid_path.trim_end_matches('\\')) {
                    Ok(extents) => volumes.push(VolumeRecord { mount_points: mount_points(&guid_path), filesystem: filesystem_name(&guid_path), extents, guid_path: guid_path.clone() }),
                    // A removable reader with no media (no file system answers) holds no data;
                    // a removable volume that is mounted but unmappable is still an error.
                    Err(_) if drive_type == DRIVE_REMOVABLE && filesystem_name(&guid_path).is_none() => {}
                    Err(e) => return Err(err(&format!("Cannot map volume {guid_path} to disk extents; refusing an ambiguous volume map"), e)),
                }
            }
            if unsafe { FindNextVolumeW(find, &mut name) }.is_err() { break; }
        }
        Ok(())
    })();
    unsafe { let _ = FindVolumeClose(find); }
    result.map(|_| volumes)
}

/// Physical disk numbers backing a local file-system path (empty for network paths).
pub fn disks_hosting_path(path: &std::path::Path) -> Result<Vec<u32>> {
    Ok(extents_hosting_path(path)?.into_iter().map(|e| e.disk_number).collect())
}

/// Disk extents of the volume that stores a local path (empty for network paths).
pub fn extents_hosting_path(path: &std::path::Path) -> Result<Vec<VolumeExtent>> {
    let absolute = std::fs::canonicalize(path).or_else(|_| std::path::absolute(path)).map_err(DiskError::Io)?;
    let w = wide(&absolute.to_string_lossy());
    let mut mount = vec![0u16; 1024];
    unsafe { GetVolumePathNameW(PCWSTR(w.as_ptr()), &mut mount) }.map_err(|e| err(&format!("GetVolumePathNameW({})", absolute.display()), e))?;
    let mount = from_wide(&mount);
    let mw = wide(&mount);
    if unsafe { GetDriveTypeW(PCWSTR(mw.as_ptr())) } == DRIVE_REMOTE { return Ok(Vec::new()); }
    let mut guid = vec![0u16; 1024];
    unsafe { GetVolumeNameForVolumeMountPointW(PCWSTR(mw.as_ptr()), &mut guid) }.map_err(|e| err(&format!("GetVolumeNameForVolumeMountPointW({mount})"), e))?;
    let guid = from_wide(&guid);
    volume_extents(guid.trim_end_matches('\\')).map_err(|e| err(&format!("Volume extents for {guid}"), e))
}

/// Locks every volume with an extent on `disk_number`, then dismounts them, holding the locks
/// until the returned handles are dropped. All locks are acquired before any dismount, so a
/// volume that is in use leaves every volume on the disk mounted and untouched.
pub fn lock_and_dismount_disk_volumes(disk_number: u32) -> Result<Vec<OwnedHandle>> {
    let mut locks = Vec::new();
    for volume in enumerate_volumes()?.into_iter().filter(|v| v.touches_disk(disk_number)) {
        let device = volume.guid_path.trim_end_matches('\\').to_string();
        let handle = open(&device, GENERIC_READ_WRITE).map_err(|e| err(&format!("Open destination volume {device}"), e))?;
        for attempt in 0..10 {
            match ioctl(handle.0, FSCTL_LOCK_VOLUME, None, &mut []) {
                Ok(_) => break,
                Err(e) if e.code() == ERROR_INVALID_FUNCTION.to_hresult() => break,
                Err(_) if attempt < 9 => std::thread::sleep(std::time::Duration::from_millis(500)),
                Err(e) => return Err(err(&format!("Destination volume {} ({}) is in use and cannot be locked; nothing was dismounted or written. Close programs using it", device, volume.mount_points.join(", ")), e)),
            }
        }
        locks.push((device, handle));
    }
    for (device, handle) in &locks {
        if let Err(e) = ioctl(handle.0, FSCTL_DISMOUNT_VOLUME, None, &mut []) {
            if e.code() != ERROR_INVALID_FUNCTION.to_hresult() { return Err(err(&format!("FSCTL_DISMOUNT_VOLUME({device})"), e)); }
        }
    }
    Ok(locks.into_iter().map(|(_, h)| h).collect())
}

/// The exact disk extent addressed by a volume or partition device path. Whole-disk
/// devices (partition 0) and multi-extent volumes are errors.
pub fn device_extent(device_path: &str) -> Result<VolumeExtent> {
    let clean = device_path.trim_end_matches('\\');
    if let Ok(extents) = volume_extents(clean) {
        return match extents.as_slice() {
            [single] => Ok(single.clone()),
            _ => Err(err(clean, format!("volume has {} disk extents; refusing", extents.len()))),
        };
    }
    let handle = open(clean, GENERIC_READ).map_err(|e| err(&format!("CreateFileW({clean})"), e))?;
    let mut number = [0u8; 12];
    ioctl(handle.0, IOCTL_STORAGE_GET_DEVICE_NUMBER, None, &mut number).map_err(|e| err(&format!("IOCTL_STORAGE_GET_DEVICE_NUMBER({clean})"), e))?;
    let (disk_number, partition_number) = (le32(&number, 4), le32(&number, 8));
    if partition_number == 0 || partition_number == u32::MAX {
        return Err(err(clean, "path addresses a whole disk, not a partition; use restore-disk"));
    }
    // PARTITION_INFORMATION_EX: PartitionStyle @0, StartingOffset i64 @8, PartitionLength i64 @16.
    let mut info = vec![0u8; 256];
    ioctl(handle.0, IOCTL_DISK_GET_PARTITION_INFO_EX, None, &mut info).map_err(|e| err(&format!("IOCTL_DISK_GET_PARTITION_INFO_EX({clean})"), e))?;
    Ok(VolumeExtent { disk_number, offset_bytes: le64(&info, 8), length_bytes: le64(&info, 16) })
}

/// Lets an open volume (or shadow-copy) handle read the sectors after the file system's own
/// end, such as the NTFS backup boot sector in a partition's final sector. Without this, the
/// mounted file system stops raw reads at its own size. Fails on non-volume handles.
pub fn allow_extended_dasd_io(file: &std::fs::File) -> Result<()> {
    const FSCTL_ALLOW_EXTENDED_DASD_IO: u32 = 0x0009_0083;
    ioctl(HANDLE(file.as_raw_handle() as _), FSCTL_ALLOW_EXTENDED_DASD_IO, None, &mut []).map_err(|e| err("FSCTL_ALLOW_EXTENDED_DASD_IO", e))?;
    Ok(())
}

/// Opens a physical disk for writing (no create, no truncate).
pub fn open_disk_for_write(disk_path: &str) -> Result<std::fs::File> {
    let handle = open(disk_path, GENERIC_READ_WRITE).map_err(|e| err(&format!("CreateFileW({disk_path})"), e))?;
    let raw = handle.0;
    std::mem::forget(handle);
    Ok(unsafe { std::fs::File::from_raw_handle(raw.0 as _) })
}

/// Asks Windows to re-read the partition table after a restore.
pub fn refresh_disk_layout(file: &std::fs::File) -> Result<()> {
    ioctl(HANDLE(file.as_raw_handle() as _), IOCTL_DISK_UPDATE_PROPERTIES, None, &mut []).map_err(|e| err("IOCTL_DISK_UPDATE_PROPERTIES", e))?;
    Ok(())
}
