# Whole-Disk Correctness and Safety Milestone

**Goal:** Whole-disk backup and restore use real device facts. Destructive writes happen only after the complete layout, destination capacity and destination identity are validated.

**Scope:** Disk geometry, restore preflight, partition-to-volume mapping. UI, cloning and WinPE are out of scope.

**Testing constraint:** Only validated virtual disk images and file-backed disk images. No physical-disk write testing.

## Design

The work is split into three layers.

**Pure layer** (unit-testable, no privileges):
- `ad-disk/src/topology.rs`: `DiskGeometry`, `DiskIdentity`, `VolumeRecord`/`VolumeExtent`, `classify_boot_sector`.
- `ad-engine/src/disk_plan.rs`: `plan_disk_capture`, `plan_disk_restore`, `required_destination_bytes`, `check_layout_matches_gpt`.
- `ad-engine/src/gpt.rs`: `relocate_gpt_for_disk`.

**Windows layer:**
- `ad-disk/src/windows_topology.rs`:
  - `IOCTL_DISK_GET_DRIVE_GEOMETRY_EX` for capacity and logical sector size.
  - `IOCTL_STORAGE_GET_DEVICE_NUMBER`, plus the `IOCTL_STORAGE_QUERY_PROPERTY` vendor/product/serial and the layout signature, for identity.
  - `FindFirstVolumeW` with `IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS`, for the volume map.
  - Volume lock/dismount, disk open, and `IOCTL_DISK_UPDATE_PROPERTIES`.
- `ad-engine/src/disk_backup.rs`: `backup_physical_disk` and `plan_physical_disk_backup`.

**Engine restore:** `restore_whole_disk_bundle_with` with `DiskRestoreOptions` / `DiskRestoreReport`. It accepts a new image file, an existing image (fixed capacity, written in place) or `\\.\PhysicalDriveN`.

### Capture rules

These rules are what `plan_disk_capture` enforces.

- **Disk and layout:**
  - GPT only.
  - 512-byte logical sectors only. 4Kn is refused before any read, because the v2 bundle encoding stores 512-byte-sector GPT captures.
  - Partitions are sector-aligned and lie inside the real usable range; overlaps are refused.
- **Volume mapping:** a volume touching the disk must have exactly one extent, and that extent must equal exactly one partition. Spanned, dynamic, Storage Spaces, partial-match and duplicate claims are refused.
- **Per-partition method:**

| Partition | Method |
| --- | --- |
| BitLocker (`-FVE-FS-` on the raw first sector) | Refused |
| Mapped NTFS/ReFS volume, Windows file system agrees with the on-disk signature | Shadow copy of that volume, by `\\?\Volume{GUID}\` path |
| ESP (FAT) | Exact copy |
| Mounted FAT/exFAT data volume | Refused |
| Volume with no mounted file system and a blank/unknown signature | Exact copy |
| Signature that disagrees with what Windows reports | Refused |
| MSR | Exact copy |
| File-system signature with no mapped volume | Refused (cannot confirm it is unused) |
| No file system and no volume | Exact copy |

**Executor** (`backup_physical_disk`):
- Refuses a repository that lives on the source disk.
- Captures the GPT at the real device length and requires it to match Windows' layout.
- Creates one shadow per mapped volume and checks that VSS's `VolumeName` is that volume.
- Checks that the volume size does not exceed its partition.
- Raw copies are byte-exact: the 4096-byte truncation bug is fixed.
- Re-captures the GPT and identity at the end; any change aborts without saving.

### Restore rules

1. Preflight the bundle (header, GPT layout, record↔entry bijection), every component snapshot and every chunk. All extents must be whole sectors.
2. Read the destination's facts without opening it for write:
   - **Physical disk:** the `\\.\PhysicalDriveN` path is required. The OS-disk block applies, the layout must be readable, and the disk must not hold the repository.
   - **Existing image:** its length is its capacity.
   - **New image:** `--target-size`, or the source size.
3. `plan_disk_restore` rejects 512/4096 sector mismatches and destinations smaller than `required_destination_bytes` (last partition LBA + 34 sectors). It re-targets the GPT for a different-size destination: entries, disk GUID and partition GUIDs are unchanged; alternate LBA, last usable LBA, backup entries LBA, protective-MBR size and CRCs are updated.
4. Open the destination for write:
   - **Physical disk:** lock and dismount every destination volume (held for the whole restore), open the disk, then compare the identity read from the write handle with the preflight identity.
   - **Existing image:** reopen without truncation and confirm its length is unchanged.
   - **New image:** `create_new`.
5. Write partition data, then the backup GPT, then the primary GPT last, then refresh the layout.

`restore-volume` to a raw volume now checks the device length before locking, and rechecks it on the write handle.

## Progress

- [x] Task 1: real geometry/identity queries; partition inference removed from the CLI; trailing space supported; boundary validation; 512/4096 handling (4Kn explicitly refused).
- [x] Task 2: restore preflight against real capacity; undersized rejection with no modification; identity and capacity revalidation on the write handle; existing safety blocks kept; new block for the disk holding the repository.
- [x] Task 3: exact volume-extent mapping; heuristic removed; per-volume verified shadows; explicit EFI/MSR/recovery/unlettered/BitLocker handling; ambiguous mappings refused.
- [x] Acceptance tests on file-backed GPT images (`crates/ad-engine/tests/whole_disk.rs`) and full regression suite.
- [x] Read-only smoke of the Windows metadata queries on the host (non-elevated).
- [x] Elevated VHDX acceptance script written and **executed: PASS on 2026-11-26** (`evidence-20261126T121223`); see "Elevated VHDX acceptance" below.
- [x] Independent review and fixes (see "Independent review" below).

## Results, 2026-11-26

### Regression suite

`./scripts/test-native.ps1`: 45 tests, 0 failures.

| Crate | Tests |
| --- | --- |
| ad-disk | 6 |
| ad-engine (unit) | 3 |
| versioned_restore | 11 |
| whole_disk | 11 |
| ad-format (unit) | 2 |
| versioning | 12 |

### Mandatory acceptance tests

These run on file-backed GPT images using the production planning, capture and restore code.

| Mandatory case | Test | Result |
| --- | --- | --- |
| Disk with trailing unallocated space | `trailing_unallocated_space_uses_real_disk_length` (also proves the old inference yields an invalid backup GPT) | Pass |
| Destination smaller than required | `undersized_destination_is_rejected_and_left_byte_for_byte_unchanged` | Pass |
| Undersized destination unchanged after rejection | same test: BLAKE3 of the whole destination is identical before and after; three sizes; a new undersized image is never created | Pass |
| Destination exactly large enough | `destination_exactly_large_enough_restores_a_valid_disk` | Pass |
| Destination larger than source | `destination_larger_than_source_gets_its_backup_gpt_at_its_own_end` | Pass |
| Multiple partitions with distinct, independently verified data | `multiple_partitions_keep_distinct_independently_verified_data` (disjoint chunk sets, each component verified; 17-sector MSR restored in full) | Pass |
| Unlettered recovery partition | `unlettered_recovery_partition_is_captured_from_its_own_volume` | Pass |
| Unsupported or ambiguous volume mapping | `unsupported_or_ambiguous_volume_mappings_are_refused_before_capture`: spanned, shifted, shorter, duplicate, FAT data, unknown file system, BitLocker, MBR, 4Kn, beyond capacity, overflow, volume on another disk | Pass |
| Partition tail after the last file-system cluster (NTFS backup boot sector), restored over stale data | `partition_tails_after_the_last_cluster_are_restored_over_stale_data` | Pass |
| Complete regression suite | `test-native.ps1` | Pass |

### Read-only host smoke

`snapgeist disk-info --disk 0`, non-elevated, no writes. Geometry, sector size, GPT GUID, product and serial match `Get-Disk`. All four volume extents match their partitions exactly (ESP FAT32 unlettered, C:, two unlettered recovery volumes; MSR has no volume).

The host system disk has 352,256 bytes of trailing unallocated space. The removed `+34 sectors` inference would have mis-captured this disk.

The backup plan correctly reported "unavailable" without elevation.

## Not executed

- `scripts/e2e-whole-disk-vhdx.ps1`, the real Windows path end to end on VHDX. It covers IOCTLs, VSS per volume, volume lock/dismount, identity revalidation and the `\\.\PhysicalDriveN` restore path. Requires an elevated prompt.
- Real BitLocker, Storage Spaces/dynamic and 4Kn devices: covered only by planning tests on reported facts.
- Boot of a restored Windows system. **Whole-disk recovery is not proven.** It is proven only once a restored Windows system boots and its data integrity is independently verified.

## Remaining limitations

- **4Kn disks:** refused, not supported. Support needs a new bundle format version.
- **BitLocker partitions:** refused.
- **Shadow consistency:** each volume is shadowed separately, so the bundle is consistent per volume, not one multi-volume point in time.
- **ESP:** copied raw while mounted; it is rarely written, but this is not shadow-consistent.
- **Free clusters:** on an existing destination, unallocated file-system clusters keep their old contents. That is correct for the file system (it never reads them), but the destination is not zero-filled, and earlier data in free clusters is not erased.
- **Repository disk check** covers local paths only. A network repository is never on the destination.
- **Concurrency:** no repository lock or GC lease yet, carried over from the previous milestone.
- **Unrelated finding:** `snapgeist disks` still uses `MockDiskProvider` (simulated hardware). It must be replaced or removed before release.

## Independent review

The review checked the FFI structure offsets, handle ownership, capacity and sector checks, write ordering, GPT relocation, overflow handling and volume mapping, and found them correct. Its findings and their resolutions:

| # | Finding | Severity | Resolution |
| --- | --- | --- | --- |
| 1 | Destination volumes were locked and dismounted before the identity check on the write handle. A failed lock on a later volume left earlier volumes dismounted. | Important | Order is now: open disk, check identity, lock **all** volumes, dismount only after every lock succeeds, check identity again on the same handle, then write. |
| 2 | Shadow-copy capture stopped at the last file-system cluster. The NTFS backup boot sector in a partition's final sector was never captured, so a used destination kept stale bytes there. | Important | `CaptureSource::AllocatedRuns::copy_tail_from`: the remainder of the partition is copied exactly from the same shadow. Regression test restores over a stale-filled destination. |
| 3 | `restore-volume` accepted `\?\GLOBALROOT\Device\HarddiskN\Partition0` (a whole disk) and had no check for the repository's own volume. | Important | `device_extent` resolves the exact target extent. It refuses partition 0 and multi-extent volumes, and any overlap with the repository volume. |
| 4 | `--vhd` was accepted for device targets (unlocked footer write). | Minor | Refused for device paths. |
| 5 | The OS-disk block covers only the `%SystemDrive%` disk. Under WinPE it refuses everything. | Minor | Open. Recorded under limitations. |
| 6 | The VHDX script could pass without exercising lock, identity and tail paths, and did not check ESP/MSR bytes, disk GUID or the recovery mapping. | Minor | The fitting destination is now a used disk with a mounted, stale-filled NTFS volume. Added ESP/MSR raw hash, disk GUID and plan-method checks. Removed a check that could only pass. |
| 7 | A removable volume with media but unreadable extents was skipped silently. | Minor | Now an error. The no-media case is still skipped. |
| 8 | Layout and extent structures were cast from unaligned `Vec<u8>`, and the partition count was unbounded. | Minor | Aligned buffer. Count bounded by the bytes returned. Extents use the offset-based parser. |
| 9 | The repository-disk check did not resolve symlinks. | Minor | The path is canonicalized first. |

Further limitations from the review:
- A mounted volume whose file system Windows does not recognize is raw-copied live.
- The ESP is raw-copied while mounted.
- Reading the tail beyond the last cluster from a VSS shadow device is unverified on real Windows. If the shadow device is shorter, the read fails and the backup stops; no data is silently lost.
- The VHDX script has no OS-disk, repository-disk, 4Kn or BitLocker cases. Physical-disk refusal paths are verified by code review and unit tests only, by design.

## Elevated VHDX acceptance: PASS (2026-11-26, `e2e-whole-disk-sandbox\evidence-20261126T121223`)

Real Windows paths on VHDX virtual disks only: IOCTL geometry and identity, volume-extent mapping, per-volume VSS, raw ESP/MSR, capacity and identity checks, volume locking, GPT relocation and engine read-back. All boolean checks pass:

- **Source and backup:**
  - real length, 557,842,432 bytes of trailing unallocated space, recovery partition shadow-copied as its own volume;
  - ESP and MSR copied raw; the captured ESP is identical to the source and its two real `bootmgfw.efi` copies match Windows.
- **Undersized destination:** refused as too small; every sector unchanged.
- **Probe (same-size, fresh; layout not published to Windows):** read offline from the never-mounted VHDX, the primary GPT, backup GPT, MSR and ESP are **byte-identical** to the source, and the boot files match. A read-only attach leaves the ESP byte-exact. This is the strict byte-exact check before any OS action.
- **Fit (used disk with a mounted, stale-filled volume) and large:**
  - engine read-back verified;
  - layout, partition GUIDs, disk GUID, MSR bytes, EFI boot files, data and recovery files and volume scans all pass;
  - the read-only view equals the offline view taken after detach.

### Windows modifies a restored ESP after the layout is published (established, validated)

| Finding | Evidence |
| --- | --- |
| What Windows changes | Within ~50 ms–3 s of a restore publishing the partition table, Windows creates a `System Volume Information` folder (BitLocker service subfolders, 5 clusters) in the restored ESP's free space, plus the matching FAT entries and FSInfo counters: 598–600 bytes. |
| When, independently of attach state | The folder's FAT creation time falls inside each measured window. Without publication (probe), the VHDX is byte-exact offline and read-only. |
| What it does not change | Every pre-existing byte, including the boot files. Validated by `FatChangeRule` for every disk. |
| Consistency across disks | The two published disks show the same offsets and values, differing only in directory-entry timestamps (fields 13, 14 and 22). |

Engine read-back (before publication) and the probe establish that Snapgeist writes exact bytes. The ESP is therefore not expected to stay byte-exact after Windows has the disk, and that comparison is reported as information only (`*_esp_byte_exact_after_publication_info`).

Fixed reference data: `scripts/testdata/windows-esp-changes-20261126/`.

### Harness lessons

The failures before the pass were test-harness defects, not Snapgeist defects. The last one was a case-insensitive variable collision: `$small = Get-TestDisk $Small` replaced the VHDX path with a disk object.

The harness is now gated:
1. `scripts/e2e-whole-disk-helpers.Tests.ps1`: 48 non-elevated Pester tests covering path guards, a DiskPart allow-list, the offline VHDX reader, FAT32 tools, process invocation and static analysis. They run automatically as a prerequisite before any disk is touched.
2. `scripts/validate-e2e-tools-elevated.ps1`: a 13-check elevated check of the tools alone on one 64 MB VHDX (PASS, `tool-check-20261126T121019`).
3. The full integration test.

### Still not proven

Whole-disk recovery of a real Windows installation: a restored Windows system must boot and its data integrity must be independently verified. That is the next step.
## Restored Windows boot: PASSED (2026-11-26)

This milestone required that whole-disk recovery not be marked as proven until a restored Windows system boots and its data integrity is independently verified. That condition is now met within the tested scope, which is one Windows 11 Pro VM on SATA virtual hardware. See [QUALIFICATION.md](../../../QUALIFICATION.md) and the [restore-and-boot plan](2026-11-26-windows-restore-boot-proof.md#result-passed-2026-11-26).
