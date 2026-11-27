//! Windows VSS shadow copy, native `IOCTL_DISK_GET_DRIVE_LAYOUT_EX`,
//! `FSCTL_GET_VOLUME_BITMAP`, and OS-disk write-protection hard block.

use crate::{DiskError, Result, ShadowSnapshot};
use serde::{Deserialize, Serialize};
use std::process::Command;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClusterRun {
    pub start_cluster: u64,
    pub cluster_count: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NativePartitionLayout {
    pub partition_number: u32,
    pub offset_bytes: u64,
    pub length_bytes: u64,
    pub style: String,
    pub gpt_type_guid: Option<String>,
    pub gpt_id_guid: Option<String>,
    pub gpt_name: Option<String>,
    pub mbr_type: Option<u8>,
    pub bootable: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct NativeDriveLayout {
    pub disk_path: String,
    pub style: String,
    pub disk_guid: Option<String>,
    pub mbr_signature: Option<u32>,
    pub partitions: Vec<NativePartitionLayout>,
}

/// Parses a raw `FSCTL_GET_VOLUME_BITMAP` bitmask into contiguous allocated cluster runs.
/// Each bit `i` (LSB-first within each byte) represents cluster `starting_lcn + i`.
pub fn parse_volume_bitmap_runs(
    starting_lcn: u64,
    total_clusters: u64,
    bitmap_bytes: &[u8],
) -> Vec<ClusterRun> {
    let mut runs = Vec::new();
    let mut in_run = false;
    let mut run_start = 0u64;
    let mut run_len = 0u64;

    let max_bits = total_clusters.min((bitmap_bytes.len() as u64) * 8);
    for bit_idx in 0..max_bits {
        let byte = bitmap_bytes[(bit_idx / 8) as usize];
        let allocated = ((byte >> (bit_idx % 8)) & 1) == 1;
        let lcn = starting_lcn + bit_idx;

        if allocated {
            if !in_run {
                in_run = true;
                run_start = lcn;
                run_len = 1;
            } else {
                run_len += 1;
            }
        } else if in_run {
            runs.push(ClusterRun {
                start_cluster: run_start,
                cluster_count: run_len,
            });
            in_run = false;
            run_len = 0;
        }
    }

    if in_run {
        runs.push(ClusterRun {
            start_cluster: run_start,
            cluster_count: run_len,
        });
    }
    runs
}

/// Extracts `N` from `\\.\PhysicalDriveN` (case-insensitive).
pub fn parse_physical_drive_number(path: &str) -> Option<u32> {
    let lower = path.trim().to_ascii_lowercase();
    lower
        .strip_prefix(r"\\.\physicaldrive")
        .or_else(|| lower.strip_prefix(r"\\?\physicaldrive"))
        .and_then(|rest| rest.parse::<u32>().ok())
}

/// Evaluates whether a target path is safe to write given the OS physical disk numbers
/// and optional resolved volume disk extents.
pub fn check_target_against_os_disks(
    target_path: &str,
    os_disks: &[u32],
    resolved_extents: Option<&[u32]>,
) -> Result<()> {
    let trimmed = target_path.trim();
    let is_raw_device = trimmed.starts_with(r"\\.\") || trimmed.starts_with(r"\\?\");
    if !is_raw_device {
        return Ok(());
    }

    if let Some(target_disk) =
        parse_physical_drive_number(trimmed).or_else(|| parse_harddisk_number(trimmed))
    {
        if os_disks.contains(&target_disk) {
            return Err(DiskError::VolumeError(format!(
                "SAFETY BLOCK: Refusing to write to {target_path} because it targets OS PhysicalDrive{target_disk}."
            )));
        }
    }

    if let Some(extents) = resolved_extents {
        for d in extents {
            if os_disks.contains(d) {
                return Err(DiskError::VolumeError(format!(
                    "SAFETY BLOCK: Refusing to write to {target_path} because it resides on OS PhysicalDrive{d}."
                )));
            }
        }
    }
    Ok(())
}

/// Extracts `N` from `\\?\GLOBALROOT\Device\HarddiskN\PartitionM` or `\\.\HarddiskNPartitionM`.
pub fn parse_harddisk_number(path: &str) -> Option<u32> {
    let lower = path.trim().to_ascii_lowercase();
    if let Some(after) = lower.strip_prefix(r"\\?\globalroot\device\harddisk") {
        let digits: String = after.chars().take_while(|c| c.is_ascii_digit()).collect();
        return digits.parse::<u32>().ok();
    }
    if let Some(after) = lower
        .strip_prefix(r"\\.\harddisk")
        .or_else(|| lower.strip_prefix(r"\\?\harddisk"))
    {
        let digits: String = after.chars().take_while(|c| c.is_ascii_digit()).collect();
        return digits.parse::<u32>().ok();
    }
    None
}

#[cfg(windows)]
pub mod native {
    use super::*;
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use windows::core::{GUID, PCWSTR};
    use windows::Win32::Foundation::{
        CloseHandle, ERROR_INSUFFICIENT_BUFFER, ERROR_INVALID_FUNCTION, ERROR_MORE_DATA, HANDLE,
    };
    use windows::Win32::Storage::FileSystem::{
        CreateFileW, GetDiskFreeSpaceExW, GetDiskFreeSpaceW, FILE_FLAGS_AND_ATTRIBUTES,
        FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING,
    };
    use windows::Win32::System::Ioctl::{
        DRIVE_LAYOUT_INFORMATION_EX, FSCTL_GET_VOLUME_BITMAP, IOCTL_DISK_GET_DRIVE_LAYOUT_EX,
        PARTITION_STYLE_GPT, PARTITION_STYLE_MBR,
    };
    use windows::Win32::System::IO::DeviceIoControl;

    /// Win32 `CTL_CODE(IOCTL_VOLUME_BASE ('V' = 0x56), 0, METHOD_BUFFERED, FILE_ANY_ACCESS)`
    const FSCTL_LOCK_VOLUME: u32 = 0x0009_0018;
    const FSCTL_DISMOUNT_VOLUME: u32 = 0x0009_0020;
    const GENERIC_READ_ACCESS: u32 = 0x8000_0000;
    const GENERIC_READ_WRITE_ACCESS: u32 = 0xC000_0000;

    fn to_wide_null(s: &str) -> Vec<u16> {
        OsStr::new(s).encode_wide().chain(std::iter::once(0)).collect()
    }

    fn format_guid(g: &GUID) -> String {
        format!(
            "{:08x}-{:04x}-{:04x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
            g.data1,
            g.data2,
            g.data3,
            g.data4[0],
            g.data4[1],
            g.data4[2],
            g.data4[3],
            g.data4[4],
            g.data4[5],
            g.data4[6],
            g.data4[7]
        )
    }

    /// Resolves the physical disk number(s) backing a volume path (e.g. `\\.\C:`) via
    /// `IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS` (works in full Windows and WinPE/WinRE).
    pub fn get_volume_disk_numbers(volume_device_path: &str) -> Result<Vec<u32>> {
        crate::windows_topology::volume_extents(volume_device_path)
            .map(|extents| extents.into_iter().map(|e| e.disk_number).collect())
            .map_err(|e| DiskError::VolumeError(format!("IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS({volume_device_path}): {e}")))
    }

    /// HARD BLOCK: Refuses any write to a physical disk (or raw volume device)
    /// that holds the running Windows installation (`%SystemDrive%`, usually `C:`).
    pub fn assert_safe_write_target(target_path: &str) -> Result<()> {
        let trimmed = target_path.trim();
        let is_raw_device = trimmed.starts_with(r"\\.\") || trimmed.starts_with(r"\\?\");
        if !is_raw_device {
            return Ok(());
        }

        let sys_drive = std::env::var("SystemDrive").unwrap_or_else(|_| "C:".to_string());
        let sys_vol = format!(r"\\.\{}", sys_drive.trim_end_matches('\\'));
        let os_disks = get_volume_disk_numbers(&sys_vol)?;

        if let Some(target_disk) =
            parse_physical_drive_number(trimmed).or_else(|| parse_harddisk_number(trimmed))
        {
            if os_disks.contains(&target_disk) {
                return Err(DiskError::VolumeError(format!(
                    "SAFETY BLOCK: Refusing to write to {target_path} because it holds the running Windows installation ({sys_drive}, PhysicalDrive{target_disk})."
                )));
            }
        }

        let clean = trimmed.trim_end_matches('\\');
        if let Ok(target_disks) = get_volume_disk_numbers(clean) {
            for d in target_disks {
                if os_disks.contains(&d) {
                    return Err(DiskError::VolumeError(format!(
                        "SAFETY BLOCK: Refusing to write to {target_path} because it resides on OS PhysicalDrive{d}."
                    )));
                }
            }
        }
        Ok(())
    }

    /// Opens a raw Windows volume/partition device for sector-level restore.
    /// Retries `FSCTL_LOCK_VOLUME` up to 10 times (500 ms apart), then dismounts.
    /// Only runs `FSCTL_DISMOUNT_VOLUME` without a lock if `force` is true.
    pub fn open_locked_volume_for_write(volume_path: &str, force: bool) -> Result<std::fs::File> {
        use std::os::windows::io::FromRawHandle;
        let clean_path = volume_path.trim_end_matches('\\');
        assert_safe_write_target(clean_path)?;
        let wide = to_wide_null(clean_path);
        let handle = unsafe {
            CreateFileW(
                PCWSTR(wide.as_ptr()),
                GENERIC_READ_WRITE_ACCESS,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                None,
                OPEN_EXISTING,
                FILE_FLAGS_AND_ATTRIBUTES(0),
                None,
            )
            .map_err(|e| DiskError::VolumeError(format!("CreateFileW({clean_path}): {e}")))?
        };

        let mut bytes_returned = 0u32;
        let mut locked = false;
        let mut no_mounted_fs = false;
        let mut last_lock_err = None;

        for attempt in 0..10 {
            let ok = unsafe {
                DeviceIoControl(
                    handle,
                    FSCTL_LOCK_VOLUME,
                    None,
                    0,
                    None,
                    0,
                    Some(&mut bytes_returned),
                    None,
                )
            };
            match ok {
                Ok(()) => {
                    locked = true;
                    break;
                }
                Err(e) if e.code() == ERROR_INVALID_FUNCTION.to_hresult() => {
                    // Unformatted / raw partition with no mounted filesystem
                    no_mounted_fs = true;
                    break;
                }
                Err(e) => {
                    last_lock_err = Some(e);
                    if attempt < 9 {
                        std::thread::sleep(std::time::Duration::from_millis(500));
                    }
                }
            }
        }

        if !locked && !no_mounted_fs && !force {
            unsafe {
                let _ = CloseHandle(handle);
            }
            let err_msg = last_lock_err
                .map(|e| e.to_string())
                .unwrap_or_else(|| "unknown lock error".into());
            return Err(DiskError::VolumeError(format!(
                "FSCTL_LOCK_VOLUME({clean_path}) failed after 10 attempts (500ms interval): {err_msg}. Re-run against an unformatted/unmounted volume or pass --force."
            )));
        }

        if !no_mounted_fs {
            let dismount = unsafe {
                DeviceIoControl(
                    handle,
                    FSCTL_DISMOUNT_VOLUME,
                    None,
                    0,
                    None,
                    0,
                    Some(&mut bytes_returned),
                    None,
                )
            };
            if let Err(e) = dismount {
                unsafe {
                    let _ = CloseHandle(handle);
                }
                return Err(DiskError::VolumeError(format!(
                    "FSCTL_DISMOUNT_VOLUME({clean_path}): {e}"
                )));
            }
        }

        Ok(unsafe { std::fs::File::from_raw_handle(handle.0 as _) })
    }

    /// Reads the disk's partition layout natively using `IOCTL_DISK_GET_DRIVE_LAYOUT_EX`
    /// (works inside WinPE/WinRE without PowerShell Storage cmdlets).
    pub fn query_drive_layout_ex(disk_path: &str) -> Result<NativeDriveLayout> {
        let wide = to_wide_null(disk_path);
        let handle = unsafe {
            CreateFileW(
                PCWSTR(wide.as_ptr()),
                GENERIC_READ_ACCESS,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                None,
                OPEN_EXISTING,
                FILE_FLAGS_AND_ATTRIBUTES(0),
                None,
            )
            .map_err(|e| DiskError::VolumeError(format!("CreateFileW({disk_path}): {e}")))?
        };

        let mut buf_size = 16 * 1024usize;
        // u64 storage keeps DRIVE_LAYOUT_INFORMATION_EX (which holds i64 fields) properly aligned.
        let mut buf = vec![0u64; buf_size / 8];
        let mut bytes_returned = 0u32;

        loop {
            let ok = unsafe {
                DeviceIoControl(
                    handle,
                    IOCTL_DISK_GET_DRIVE_LAYOUT_EX,
                    None,
                    0,
                    Some(buf.as_mut_ptr() as *mut _),
                    (buf.len() * 8) as u32,
                    Some(&mut bytes_returned),
                    None,
                )
            };
            match ok {
                Ok(()) => break,
                Err(e)
                    if (e.code() == ERROR_INSUFFICIENT_BUFFER.to_hresult()
                        || e.code() == ERROR_MORE_DATA.to_hresult())
                        && buf_size < 1024 * 1024 =>
                {
                    buf_size *= 2;
                    buf.resize(buf_size / 8, 0);
                }
                Err(e) => {
                    unsafe {
                        let _ = CloseHandle(handle);
                    }
                    return Err(DiskError::VolumeError(format!(
                        "IOCTL_DISK_GET_DRIVE_LAYOUT_EX({disk_path}): {e}"
                    )));
                }
            }
        }

        unsafe {
            let _ = CloseHandle(handle);
        }

        let layout = unsafe { &*(buf.as_ptr() as *const DRIVE_LAYOUT_INFORMATION_EX) };
        let style_val = layout.PartitionStyle as i32;
        let (style, disk_guid, mbr_signature) = if style_val == PARTITION_STYLE_GPT.0 {
            let gpt = unsafe { &layout.Anonymous.Gpt };
            ("GPT".to_string(), Some(format_guid(&gpt.DiskId)), None)
        } else if style_val == PARTITION_STYLE_MBR.0 {
            let mbr = unsafe { &layout.Anonymous.Mbr };
            ("MBR".to_string(), None, Some(mbr.Signature))
        } else {
            ("RAW".to_string(), None, None)
        };

        let entry_offset = std::mem::size_of::<DRIVE_LAYOUT_INFORMATION_EX>() - std::mem::size_of::<windows::Win32::System::Ioctl::PARTITION_INFORMATION_EX>();
        let capacity = ((bytes_returned as usize).saturating_sub(entry_offset)) / std::mem::size_of::<windows::Win32::System::Ioctl::PARTITION_INFORMATION_EX>();
        let count = (layout.PartitionCount as usize).min(capacity);
        let mut partitions = Vec::with_capacity(count);
        let first_ptr = layout.PartitionEntry.as_ptr();
        for i in 0..count {
            let entry = unsafe { &*first_ptr.add(i) };
            if entry.PartitionLength <= 0 {
                continue;
            }
            let p_style = entry.PartitionStyle.0;
            let (p_style_str, gpt_type_guid, gpt_id_guid, gpt_name, mbr_type, bootable) =
                if p_style == PARTITION_STYLE_GPT.0 {
                    let g = unsafe { &entry.Anonymous.Gpt };
                    let name_len = g
                        .Name
                        .iter()
                        .position(|&c| c == 0)
                        .unwrap_or(g.Name.len());
                    let name = String::from_utf16_lossy(&g.Name[..name_len]);
                    (
                        "GPT".to_string(),
                        Some(format_guid(&g.PartitionType)),
                        Some(format_guid(&g.PartitionId)),
                        Some(name),
                        None,
                        false,
                    )
                } else if p_style == PARTITION_STYLE_MBR.0 {
                    let m = unsafe { &entry.Anonymous.Mbr };
                    (
                        "MBR".to_string(),
                        None,
                        None,
                        None,
                        Some(m.PartitionType),
                        m.BootIndicator.as_bool(),
                    )
                } else {
                    ("RAW".to_string(), None, None, None, None, false)
                };

            partitions.push(NativePartitionLayout {
                partition_number: entry.PartitionNumber,
                offset_bytes: entry.StartingOffset as u64,
                length_bytes: entry.PartitionLength as u64,
                style: p_style_str,
                gpt_type_guid,
                gpt_id_guid,
                gpt_name,
                mbr_type,
                bootable,
            });
        }

        Ok(NativeDriveLayout {
            disk_path: disk_path.to_string(),
            style,
            disk_guid,
            mbr_signature,
            partitions,
        })
    }

    /// Creates a Windows VSS shadow copy for `volume` (e.g. `"C:\\"`) via WMI `Win32_ShadowCopy`.
    /// Requires Administrator privileges.
    pub fn create_vss_shadow(volume: &str) -> Result<ShadowSnapshot> {
        let ps = format!(
            "$res = (Get-WmiObject -List Win32_ShadowCopy).Create('{vol}', 'ClientAccessible'); \
             if ($res.ReturnValue -ne 0) {{ throw \"VSS Create failed with code $($res.ReturnValue)\" }}; \
             $sc = Get-WmiObject Win32_ShadowCopy | Where-Object {{ $_.ID -eq $res.ShadowID }}; \
             Write-Output \"$($sc.ID)|$($sc.DeviceObject)|$($sc.VolumeName)\"",
            vol = volume.replace('\'', "''")
        );
        let out = Command::new("powershell.exe")
            .args(["-NoProfile", "-NonInteractive", "-Command", &ps])
            .output()?;
        if !out.status.success() {
            return Err(DiskError::VssFailed(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        let line = String::from_utf8_lossy(&out.stdout).trim().to_string();
        let mut parts = line.splitn(3, '|');
        let id = parts.next().unwrap_or_default().to_string();
        let device_path = parts.next().unwrap_or_default().to_string();
        let original_volume = parts.next().unwrap_or_default().to_string();
        if id.is_empty() || device_path.is_empty() || original_volume.is_empty() {
            return Err(DiskError::VssFailed(format!("Unexpected VSS output: {line}")));
        }
        Ok(ShadowSnapshot { id, device_path, original_volume })
    }

    pub fn delete_vss_shadow(shadow_id: &str) -> Result<()> {
        let ps = format!(
            "Get-WmiObject Win32_ShadowCopy | Where-Object {{ $_.ID -eq '{id}' }} | ForEach-Object {{ $_.Delete() }}",
            id = shadow_id.replace('\'', "''")
        );
        let out = Command::new("powershell.exe")
            .args(["-NoProfile", "-NonInteractive", "-Command", &ps])
            .output()?;
        if !out.status.success() {
            return Err(DiskError::VssFailed(
                String::from_utf8_lossy(&out.stderr).trim().to_string(),
            ));
        }
        Ok(())
    }

    /// Queries the exact cluster size in bytes for a volume root (e.g. `"C:\\"`).
    pub fn query_cluster_size(volume_root: &str) -> Result<u64> {
        let wide = to_wide_null(volume_root);
        let mut sectors_per_cluster = 0u32;
        let mut bytes_per_sector = 0u32;
        let mut free_clusters = 0u32;
        let mut total_clusters = 0u32;
        unsafe {
            GetDiskFreeSpaceW(
                PCWSTR(wide.as_ptr()),
                Some(&mut sectors_per_cluster),
                Some(&mut bytes_per_sector),
                Some(&mut free_clusters),
                Some(&mut total_clusters),
            )
            .map_err(|e| DiskError::VssFailed(format!("GetDiskFreeSpaceW({volume_root}): {e}")))?;
        }
        Ok((sectors_per_cluster as u64) * (bytes_per_sector as u64))
    }

    /// Queries available free bytes on the destination drive/folder via `GetDiskFreeSpaceExW`.
    pub fn query_free_space_bytes(dest_path: &std::path::Path) -> Result<u64> {
        let dir = if dest_path.is_dir() {
            dest_path.to_path_buf()
        } else {
            dest_path
                .parent()
                .filter(|p| !p.as_os_str().is_empty())
                .unwrap_or_else(|| std::path::Path::new("."))
                .to_path_buf()
        };
        let wide = to_wide_null(&dir.to_string_lossy());
        let mut free_bytes_available = 0u64;
        unsafe {
            GetDiskFreeSpaceExW(
                PCWSTR(wide.as_ptr()),
                Some(&mut free_bytes_available),
                None,
                None,
            )
            .map_err(|e| {
                DiskError::VolumeError(format!("GetDiskFreeSpaceExW({}): {e}", dir.display()))
            })?;
        }
        Ok(free_bytes_available)
    }

    /// Stops with a clear message if the destination drive does not have enough free space.
    pub fn check_destination_free_space(dest_path: &std::path::Path, required_bytes: u64) -> Result<()> {
        let trimmed = dest_path.to_string_lossy();
        if trimmed.starts_with(r"\\.\") || trimmed.starts_with(r"\\?\") {
            return Ok(()); // Raw device target does not consume host filesystem space
        }
        let avail = query_free_space_bytes(dest_path)?;
        if avail < required_bytes {
            let need_gb = required_bytes as f64 / (1024.0 * 1024.0 * 1024.0);
            let avail_gb = avail as f64 / (1024.0 * 1024.0 * 1024.0);
            return Err(DiskError::VolumeError(format!(
                "Insufficient free space at {}: need {need_gb:.2} GB ({required_bytes} bytes), only {avail_gb:.2} GB ({avail} bytes) available.",
                dest_path.display()
            )));
        }
        Ok(())
    }

    /// Queries `FSCTL_GET_VOLUME_BITMAP` on a volume or VSS shadow device path (e.g. `\\.\C:`),
    /// dynamically growing the buffer if the volume bitmap exceeds 1 MiB.
    pub fn query_volume_bitmap(device_path: &str) -> Result<(u64, Vec<ClusterRun>)> {
        let wide = to_wide_null(device_path);
        let handle: HANDLE = unsafe {
            CreateFileW(
                PCWSTR(wide.as_ptr()),
                GENERIC_READ_ACCESS,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                None,
                OPEN_EXISTING,
                FILE_FLAGS_AND_ATTRIBUTES(0),
                None,
            )
            .map_err(|e| DiskError::VssFailed(format!("CreateFileW({device_path}): {e}")))?
        };

        let starting_lcn: i64 = 0;
        let mut buf_size = 1024 * 1024usize;
        let mut out_buf = vec![0u8; buf_size];
        let mut bytes_returned: u32 = 0;

        loop {
            let ok = unsafe {
                DeviceIoControl(
                    handle,
                    FSCTL_GET_VOLUME_BITMAP,
                    Some(&starting_lcn as *const i64 as *const _),
                    std::mem::size_of::<i64>() as u32,
                    Some(out_buf.as_mut_ptr() as *mut _),
                    out_buf.len() as u32,
                    Some(&mut bytes_returned),
                    None,
                )
            };

            match ok {
                Ok(()) => break,
                Err(e) if e.code() == ERROR_MORE_DATA.to_hresult() && buf_size < 128 * 1024 * 1024 => {
                    buf_size *= 2;
                    out_buf.resize(buf_size, 0);
                }
                Err(e) => {
                    unsafe {
                        let _ = CloseHandle(handle);
                    }
                    return Err(DiskError::VssFailed(format!("FSCTL_GET_VOLUME_BITMAP: {e}")));
                }
            }
        }

        unsafe {
            let _ = CloseHandle(handle);
        }

        if (bytes_returned as usize) < 16 {
            return Err(DiskError::VssFailed("Bitmap response too small".into()));
        }

        let start = u64::from_le_bytes(out_buf[0..8].try_into().unwrap());
        let bitmap_size = u64::from_le_bytes(out_buf[8..16].try_into().unwrap());
        let payload = &out_buf[16..(bytes_returned as usize)];
        Ok((bitmap_size, parse_volume_bitmap_runs(start, bitmap_size, payload)))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bitmap_parses_allocated_cluster_runs() {
        let bytes = [0b1100_0111u8, 0b0000_0011u8];
        let runs = parse_volume_bitmap_runs(0, 16, &bytes);
        assert_eq!(
            runs,
            vec![
                ClusterRun {
                    start_cluster: 0,
                    cluster_count: 3
                },
                ClusterRun {
                    start_cluster: 6,
                    cluster_count: 4
                },
            ]
        );
    }

    #[test]
    fn physical_drive_number_parser_handles_case_and_prefix() {
        assert_eq!(parse_physical_drive_number(r"\\.\PhysicalDrive0"), Some(0));
        assert_eq!(parse_physical_drive_number(r"\\?\physicaldrive2"), Some(2));
        assert_eq!(parse_physical_drive_number(r"C:\temp\dst.vhdx"), None);
        assert_eq!(
            parse_harddisk_number(r"\\?\GLOBALROOT\Device\Harddisk0\Partition3"),
            Some(0)
        );
        assert_eq!(parse_harddisk_number(r"\\.\Harddisk4Partition1"), Some(4));
    }

    #[test]
    fn safety_block_rejects_every_os_disk_path_style_and_allows_non_os_targets() {
        let os_disks = [0u32];

        // Every raw path style pointing at OS PhysicalDrive0 must be blocked
        for dangerous in [
            r"\\.\PhysicalDrive0",
            r"\\?\physicaldrive0",
            r"\\?\GLOBALROOT\Device\Harddisk0\Partition1",
            r"\\.\Harddisk0Partition2",
        ] {
            let res = check_target_against_os_disks(dangerous, &os_disks, None);
            assert!(res.is_err(), "Expected SAFETY BLOCK for {dangerous}");
        }

        // Volume letter & Volume GUID paths resolving to disk 0 via extents must be blocked
        for dangerous_vol in [r"\\.\C:", r"\\?\Volume{11111111-2222-3333-4444-555555555555}"] {
            let res = check_target_against_os_disks(dangerous_vol, &os_disks, Some(&[0]));
            assert!(res.is_err(), "Expected SAFETY BLOCK for {dangerous_vol}");
        }

        // Non-OS targets (disk 1, VHD/VHDX image files) must be allowed
        for safe in [
            r"\\.\PhysicalDrive1",
            r"\\?\GLOBALROOT\Device\Harddisk1\Partition1",
            r"\\.\W:",
            r"\\?\Volume{aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee}",
            r"C:\Users\example\dst.vhd",
        ] {
            let extents = if safe.starts_with(r"\\") { Some(&[1u32][..]) } else { None };
            let res = check_target_against_os_disks(safe, &os_disks, extents);
            assert!(res.is_ok(), "Expected safe target {safe} to be allowed");
        }
    }
}
