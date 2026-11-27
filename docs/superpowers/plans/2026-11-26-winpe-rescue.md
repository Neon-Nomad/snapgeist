# WinPE Rescue Environment Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Bootable Snapgeist rescue media, built on the user's PC from WinRE (no ADK) or ADK/WinPE, that restores a whole-disk backup with the qualified engine, qualified end to end in a VM for both routes.

**Architecture:** A new `ad-rescue` crate holds two things:
- a line-based console rescue program (`snapgeist-rescue.exe`): a testable session state machine over an `RescueEnv` trait, with one Windows implementation;
- media-building modules: WinRE/ADK discovery, a DISM-driven image customizer, a BCD recipe, and an ISO9660/El Torito writer.

`ad-cli` gains `snapgeist rescue build`. The one engine change, a WinPE-aware write guard, lives in `ad-disk`. Qualification harness scripts live in `scripts/rescue/` and reuse `scripts/bootproof/`.

**Tech Stack:**
- Rust 2021, the existing workspace and the GNU toolchain via `scripts/test-native.ps1`;
- `windows-sys` (already used by `ad-disk`);
- host tools `dism.exe`, `reagentc.exe`, `pnputil.exe` and `bcdedit.exe` from `%SystemRoot%\System32`;
- ADK `oscdimg.exe`, on the ADK route only;
- Windows PowerShell 5.1, Pester 3.4 and VirtualBox 7.2.22 for the harness.

**Spec:** [docs/superpowers/specs/2026-11-26-winpe-rescue-design.md](../specs/2026-11-26-winpe-rescue-design.md) (approved).

## Global Constraints

- **Offline.** Restore works fully offline after the media is made. Snapgeist performs no account, activation, subscription, license or network check.
- **No PowerShell, WMI, .NET or browser inside the rescue environment.** Rescue code uses native APIs only.
- **Disk identity.** Disks are identified by model, capacity, serial, layout signature and volume labels. A drive letter is never the sole identifier.
- **Protected disks.** The rescue boot media disk and the repository disk are never write targets.
- **Before any destructive write:**
  - full chunk verification of the selected recovery point;
  - destination compatibility (`plan_disk_restore`);
  - the user types the destination's short disk ID.
- **Recovery points.** Any whole-disk bundle in the repository can be selected; the list is newest first.
- **Logs.**
  - Written to `SnapgeistRescueLogs\<UTC yyyyMMddTHHmmssZ>\`, on a writable volume that is not the target, preferring the repository disk but outside the repository folder.
  - If no such volume exists, show a visible warning before continuing.
  - Never log the passphrase.
- **Boot path.** Only Microsoft-signed boot components (from the host Windows or the ADK) are on the boot path. Injected drivers must be signed x64.
- **Never commit or release Microsoft images or binaries:** `winre.wim`, `boot.wim`, `bootmgfw.efi`, `efisys.bin`, ISOs.
- **The host's recovery setup is read-only.** Never write to the host's recovery partition, run `reagentc` with anything other than `/info`, or touch the host BCD.
- **WinRE route must genuinely work without the ADK.** It never resolves, calls or reads ADK locations. It is built and qualified on this PC while the ADK is absent, and that absence is recorded in the evidence.
- **Engine changes** go in `docs/engine-changes-since-qualified-baseline.md` (reason, diff summary, tests). The phase-1 tag `qualified-whole-system-2026-11-26` stays untouched.
- **Test process:**
  - every new harness component passes Pester and non-elevated checks, then an independent review, before any elevated run;
  - elevated scripts are small, and call `Invoke-PrerequisiteTests` before any disk operation;
  - failures are classified as Snapgeist or tooling before anything changes.
- **Qualification inputs.**
  - Use the phase-1 repository `e2e-whole-disk-sandbox\bootproof-20261126T122833\repo.adimg`, passphrase `bootproof-public-test-passphrase`, bundle `899d66ac-f07b-4eac-8ca7-74e6480161fe`. Never modify it.
  - Use the phase-1 source manifest `qualification-private\2026-11-26-win11-restore-boot\evidence-A-20261126T154910\source-c-manifest.tsv`.
- **VM disks.** VHD only: VirtualBox treats VHDX as read-only on this host. VMs have 1 vCPU, UEFI, no network.

## Review Focus

1. **ADK falsely detected.** The Windows SDK creates the same `Windows Kits\Installed Roots\KitsRoot10` key, and this PC has it. ADK detection must require `Assessment and Deployment Kit\Windows Preinstallation Environment\amd64\en-us\winpe.wim`. Test in Task 7.
2. **The same disk seen twice.** Two disks with the same model, capacity and label (e.g. two identical blank VHDs) must get different short IDs. The confirmation must accept only the selected disk's ID. Test in Task 2.
3. **Repository on the would-be target.** A repository found on a disk must exclude that disk as a destination, even when the repository's volume has no drive letter (`\\?\Volume{GUID}` only). Test in Task 2.
4. **Failure after the restore has started.** If the restore fails mid-write, the session must report an incomplete restore and must not show "Remove the rescue media". Logs must be flushed. Test in Task 4.
5. **A WinRE copy that isn't bootable WinRE.** `Winre.wim` exists but is not x64, or its mounted image lacks `Windows\System32\winpeshl.exe`. The `auto` route must fall back with the reason recorded, and `--route winre` must fail. Test in Task 7.

---

### Task 1: Spike: retire WinPE risks 1–3 (throwaway, elevated)

The goal is to prove that a GNU-toolchain Rust binary runs as the WinRE shell, booted from a USB-layout disk in VirtualBox with Secure Boot on. Nothing from this task ships.

**Files:**
- Create `crates/ad-rescue/Cargo.toml`, `crates/ad-rescue/src/bin/snapgeist-rescue.rs`. The binary prints: `SNAPGEIST RESCUE SPIKE`, the `MiniNT` key presence, `%SystemDrive%`, and every `\\.\PhysicalDriveN` with `query_disk_identity` output. It then waits for Enter.
- Add `"crates/ad-rescue"` to workspace members.
- Create `scripts/rescue/spike-winre-usb-elevated.ps1` (throwaway). It:
  1. runs the gate;
  2. reads `reagentc /info`;
  3. copies `winre.wim` with backup semantics to `e2e-whole-disk-sandbox\rescue-spike\`;
  4. mounts the copy with `dism`, adds the exe and a `Windows\System32\winpeshl.ini` that launches `X:\Snapgeist\snapgeist-rescue.exe`, then unmounts with `/Commit`;
  5. creates a 1 GB FAT32 VHD (allow-listed DiskPart lines only) with `EFI\BOOT\BOOTX64.EFI` (from `C:\Windows\Boot\EFI\bootmgfw.efi`), `EFI\Microsoft\Boot\BCD` (Task 8 recipe, inlined), `boot\boot.sdi` and `sources\boot.wim`;
  6. detaches the VHD.
- Create `scripts/rescue/spike-boot.ps1` (non-elevated). It boots that VHD in an owned VM with `--firmware efi`, Secure Boot attempted via `VBoxManage modifynvram <vm> inituefivarstore` then `enrollmssignatures` then `enrollorclpk` and `modifyvm --secure-boot on`, and takes screenshots for 3 minutes.

- [ ] **Step 1:** Build the spike binary: `scripts/test-native.ps1 -Package ad-rescue`. Expected: builds. Then run `objdump -p target\x86_64-pc-windows-gnu\debug\snapgeist-rescue.exe | findstr "DLL Name"` and record the imported DLLs.
- [ ] **Step 2:** Get an independent review of both spike scripts: no write to the host recovery partition or BCD, owned-VM guard, and the gate comes first.
- [ ] **Step 3:** The owner runs the elevated script. Then run `spike-boot.ps1`. Expected: a screenshot shows `SNAPGEIST RESCUE SPIKE` and the VM's two disks.
- [ ] **Step 4:** If Secure Boot rejects the boot files, enroll Microsoft's "Windows UEFI CA 2023" certificate in the test VM's variable store (`modifynvram enrollmssignatures` plus `modifynvram ... --platform-key`/`db` import as VirtualBox supports) and retry once. If it still fails, record "Secure Boot: limitation" in the spike notes and continue with Secure Boot off.
- [ ] **Step 5:** Record the outcomes in this plan under **Spike results**:
  - DLL list and whether it ran (risk 1);
  - the `winpeshl.ini` behaviour (risk 2);
  - the Secure Boot result (risk 3).

  If the binary failed to run, switch the rescue binary to `-C target-feature=+crt-static` or the MSVC target, and record that in `docs/engine-changes-since-qualified-baseline.md`.

### Task 2: Disk inventory, short IDs, destination eligibility

**Files:**
- Create `crates/ad-rescue/src/lib.rs` (modules: `disks`, `repos`, `log`, `session`, `media`) and `crates/ad-rescue/src/disks.rs`.
- Test: in-module tests in `disks.rs`.

**Interfaces:**
- Produces:
  - `pub struct PartitionSummary { number: u32, role: String, filesystem: Option<String>, size_bytes: u64, label: Option<String>, letter_hint: Option<char>, volume_guid: Option<String> }`
  - `pub struct DiskSummary { number: u32, identity: ad_disk::topology::DiskIdentity, bus: Option<String>, partitions: Vec<PartitionSummary> }`
  - `pub fn short_disk_id(identity: &DiskIdentity) -> String`: 6 uppercase base32 characters of BLAKE3 over `layout_signature | serial | vendor | product | length_bytes | disk_number`.
  - `pub enum Exclusion { HoldsRepository, RescueMedia, TooSmall { needed: u64 }, SectorSize4Kn, UnreadableIdentity }`
  - `pub struct ProtectedDisks { repository: Vec<u32>, rescue_media: Vec<u32> }`
  - `pub fn destination_eligibility(disk: &DiskSummary, protected: &ProtectedDisks, required_bytes: u64) -> Result<(), Exclusion>`
  - `pub fn confirmation_matches(typed: &str, expected_short_id: &str) -> bool`: trimmed, case-insensitive, exact.

- [ ] **Step 1: Write the failing tests.**
  - `identical_looking_disks_get_distinct_ids`: two `DiskIdentity` values equal except `disk_number` (2 vs 3), with `layout_signature: None` and `serial: None`. Assert the `short_disk_id` values differ, and that each is 6 characters from `[A-Z2-7]`.
  - `short_id_is_stable`: same input twice gives the same output.
  - `repository_disk_excluded`: `protected.repository = vec![1]` → `Err(Exclusion::HoldsRepository)` for disk 1.
  - `rescue_media_excluded`.
  - `too_small_excluded`: `length_bytes` 68_718_445_055 with required 68_718_445_056 → `TooSmall { needed: 68_718_445_056 }`.
  - `four_kn_excluded`: `logical_sector_size` 4096.
  - `eligible_blank_disk`: 68_719_476_736 bytes, 512-byte sectors → `Ok(())`.
  - `confirmation_exact_only`: `"ab2c3d"` matches `"AB2C3D"`; `" AB2C3D "` matches; `"AB2C3"`, `""` and `"AB2C3DX"` do not.
- [ ] **Step 2:** Run `scripts/test-native.ps1 -Package ad-rescue`. Expected: FAIL, missing items.
- [ ] **Step 3:** Implement as specified. Order of exclusion checks: repository, rescue media, 4Kn, too small.
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5:** Commit: `feat(rescue): disk summaries, short IDs and destination eligibility`.

### Task 3: Repository discovery, recovery points, rescue log

**Files:**
- Create `crates/ad-rescue/src/repos.rs` and `crates/ad-rescue/src/log.rs`.
- Test: in-module tests using `tempfile` (add it as a dev-dependency). The tests create real repositories with `ad_format::Repository::init_with_passphrase` and bundles via `ad_engine::save_whole_disk_bundle`.

**Interfaces:**
- Produces:
  - `pub struct FoundRepository { root: PathBuf, encrypted: bool, volume_guid: Option<String> }`
  - `pub fn find_repositories(volume_roots: &[PathBuf], max_depth: usize) -> Vec<FoundRepository>`: a directory is a repository when `ad_format::Repository::open(..)` or the config file used by `open_with_passphrase` succeeds. It does not follow reparse points; I/O errors are skipped.
  - `pub struct RecoveryPoint { bundle_id: Uuid, created_at: DateTime<Utc>, disk_size_bytes: u64, partition_count: usize }`
  - `pub fn recovery_points(repo: &Repository) -> anyhow::Result<Vec<RecoveryPoint>>`: newest first.
  - `pub fn choose_log_root(candidates: &[(PathBuf, u32 /*disk*/)], repository_disk: Option<u32>, target_disk: Option<u32>, repository_root: Option<&Path>) -> Option<PathBuf>`: excludes `target_disk`; prefers `repository_disk`; returns `<volume>\SnapgeistRescueLogs`, never inside `repository_root`.
  - `pub struct RescueLog`, with:
    - `pub fn create(root: Option<&Path>, now: DateTime<Utc>) -> RescueLog` (a `None` root means memory-only, `persisted() == false`);
    - `pub fn line(&mut self, text: &str)`;
    - `pub fn set_secret(&mut self, secret: &str)`, after which every later `line` replaces occurrences with `<redacted>`;
    - `pub fn finish(&mut self, result: &serde_json::Value) -> anyhow::Result<()>`, which writes `rescue.log` and `result.json`, then flushes.

- [ ] **Step 1: Write the failing tests.**
  - `finds_repo_at_depth_two_not_three`: repositories at `a/b/repo` with depth 2 are found; at depth 3 they are not.
  - `lists_all_points_newest_first`: three bundles created at T, T+1h, T+2h → ids in the order T+2h, T+1h, T.
  - `log_root_prefers_repository_disk_outside_repo`.
  - `log_root_never_target`: the only candidate is the target disk → `None`.
  - `passphrase_never_in_log`: `set_secret("bootproof-public-test-passphrase")`, then log a line containing it. After `finish`, neither `rescue.log` nor `result.json` contains the secret.
  - `memory_only_log_reports_not_persisted`.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5:** Commit: `feat(rescue): repository discovery, recovery points and redacting log`.

### Task 4: Rescue session state machine

**Files:**
- Create `crates/ad-rescue/src/session.rs`.
- Test: in-module tests with a `FakeEnv` and scripted input.

**Interfaces:**
- Consumes: Tasks 2–3.
- Produces:
  - `pub trait RescueEnv`, with:
    - `fn disks(&self) -> anyhow::Result<Vec<DiskSummary>>`
    - `fn volume_roots(&self) -> Vec<(PathBuf, u32)>`
    - `fn rescue_media_disks(&self) -> Vec<u32>`
    - `fn open_repository(&self, root: &Path, passphrase: Option<&str>) -> anyhow::Result<Repository>`
    - `fn verify_bundle(&self, repo: &Repository, bundle: Uuid, progress: &mut dyn FnMut(u64, u64)) -> anyhow::Result<()>`
    - `fn required_bytes(&self, repo: &Repository, bundle: Uuid) -> anyhow::Result<u64>`
    - `fn restore(&self, repo: &Repository, bundle: Uuid, disk_number: u32) -> anyhow::Result<ad_engine::DiskRestoreReport>`
    - `fn read_secret(&self, prompt: &str) -> anyhow::Result<String>`
  - `pub enum Outcome { Restored(DiskRestoreReport), Cancelled, Failed { stage: &'static str, error: String, writes_started: bool } }`
  - `pub fn run_session(env: &dyn RescueEnv, input: &mut dyn BufRead, out: &mut dyn Write, log: &mut RescueLog) -> Outcome`
- Screens, in order. Numbered menus; `0` = back or quit.
  1. Disk list, with each disk's short ID, model, capacity, bus, serial and partition labels. Letters appear as hints only.
  2. Choose a repository.
  3. Passphrase, if the repository is encrypted.
  4. Choose a recovery point, newest first, all of them shown.
  5. Choose a destination: eligible disks numbered, excluded ones listed with their reason.
  6. Verify, with progress.
  7. Summary.
  8. `Type the destination ID (XXXXXX) to erase it and restore, or press Enter to cancel:`
  9. Restore.
  10. Result.

  On `Restored` it prints `Restore complete. Remove the rescue media, then press Enter to restart.`

- [ ] **Step 1: Write the failing tests** (FakeEnv records calls to `restore`).
  - `wrong_passphrase_retries_then_quits_without_restore`.
  - `verify_failure_blocks_restore`: `verify_bundle` errs → `Failed { stage: "verify", writes_started: false }`, and `restore` is never called.
  - `confirmation_mismatch_cancels`: typed `"WRONG1"` → `Cancelled`, and `restore` is never called.
  - `selects_non_latest_point`: choose the second of three points → `restore` is called with that bundle id.
  - `repository_disk_not_offered`: the disk holding the repository appears under excluded, with "holds the backup repository"; entering its menu number is rejected.
  - `failure_mid_restore_reports_incomplete` (Review Focus 4): `restore` errs → `Failed { stage: "restore", writes_started: true }`. The output contains `INCOMPLETE` and not `Remove the rescue media`. `log.finish` was called.
  - `no_log_volume_warns_before_continuing`: memory-only log → the output contains `Logs will be lost when this computer restarts` before the disk list.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3:** Implement. `writes_started` becomes true when `restore` is invoked: the engine preflights before writing, but the session cannot distinguish its errors, so it errs on the side of "incomplete".
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5:** Commit: `feat(rescue): guided rescue session`.

### Task 5: Engine change: WinPE-aware write guard; Windows rescue environment

**Files:**
- Modify `crates/ad-disk/src/windows_vss.rs`. In `assert_safe_write_target`, branch on `is_winpe()`.
- Create `crates/ad-disk/src/guard.rs` (pure).
- Create `crates/ad-rescue/src/windows_env.rs` and `crates/ad-rescue/src/bin/snapgeist-rescue.rs`. The binary replaces the spike: it builds `WindowsEnv`, calls `run_session` and restarts via `ExitWindowsEx`/`InitiateShutdownW` on request.
- Create `docs/engine-changes-since-qualified-baseline.md`.
- Test: `guard.rs` unit tests; `windows_env.rs` `#[cfg(windows)]` read-only tests.

**Interfaces:**
- Produces:
  - `pub enum OsContext { Installed { os_disks: Vec<u32> }, WinPe { rescue_media_disks: Vec<u32> } }`
  - `pub fn check_write_target(target_disk: u32, ctx: &OsContext, repository_disks: &[u32]) -> Result<()>` in `guard.rs`.
  - `pub fn is_winpe() -> bool`: `HKLM\SYSTEM\CurrentControlSet\Control\MiniNT` exists.
  - `pub fn rescue_media_disks() -> Vec<u32>`: disks of volumes whose root contains `snapgeist-rescue-manifest.json`, plus the disk backing `X:` when it is not a RAM disk.
  - `WindowsEnv: RescueEnv`. It uses `ad_disk::windows_topology` (identity, volumes), `GetVolumeInformationW` (labels), `ad_engine::restore_whole_disk_bundle_with` with default options, and `verify_snapshot` for every partition record. The passphrase is read with echo off (`SetConsoleMode` without `ENABLE_ECHO_INPUT`).

- [ ] **Step 1: Write the failing tests.**
  - `winpe_blocks_rescue_media`.
  - `winpe_blocks_repository_disk`.
  - `winpe_allows_other_disk`.
  - `installed_blocks_os_disk_unchanged_behavior`: the same cases as the existing `check_target_against_os_disks` tests.
  - `winpe_does_not_consult_system_drive`: `OsContext::WinPe` with an empty media list allows disk 0 when it is not the repository disk.
- [ ] **Step 2:** Run `scripts/test-native.ps1 -Package ad-disk`. Expected: FAIL.
- [ ] **Step 3:** Implement `guard.rs`. In `assert_safe_write_target`, under WinPE build `OsContext::WinPe` and skip the `%SystemDrive%` lookup. The installed path is unchanged.
- [ ] **Step 4:** Run the `ad-disk`, `ad-engine` and `ad-rescue` tests and the full workspace: `scripts/test-native.ps1` for each package. Expected: all PASS, including the existing 48+ tests.
- [ ] **Step 5:** Write `docs/engine-changes-since-qualified-baseline.md`. Entry 1 covers the WinPE guard: reason (in WinPE `%SystemDrive%` is `X:`, so the guard errored and blocked all restores), files, tests, and the note that installed-Windows behavior is unchanged. Include the Task 1 toolchain change if there was one.
- [ ] **Step 6:** Commit: `feat(engine): WinPE-aware write guard; rescue program over the engine`.

### Task 6: ISO9660 + El Torito UEFI writer (ADK-free)

**Files:**
- Create `crates/ad-rescue/src/media/iso.rs`.
- Test: in-module tests that parse the produced image with a minimal reader written in the test module.

**Interfaces:**
- Produces:
  - `pub struct IsoFile { iso_path: String /* e.g. "EFI/BOOT/BOOTX64.EFI" */, source: PathBuf }`
  - `pub fn write_uefi_iso(files: &[IsoFile], efi_boot_image: &Path, volume_label: &str, out: &Path) -> anyhow::Result<()>`
- Requirements:
  - ISO9660 level 1 (uppercase 8.3 names; validate and reject others with an error naming the file);
  - directories as needed;
  - Primary Volume Descriptor, Boot Record Volume Descriptor, terminator;
  - El Torito validation entry with platform ID `0xEF`, initial/default entry with no emulation, load segment 0, sector count = image size / 512, pointing to the embedded copy of `efi_boot_image`;
  - files larger than 4 GiB are rejected;
  - the volume label is `SNAPGEIST_RESCUE`.

- [ ] **Step 1: Write the failing tests.**
  - `roundtrip_files_and_hashes`: three files, including one 3 MiB → each file is found by path, with identical bytes.
  - `el_torito_points_at_efi_image`: the boot catalog has platform `0xEF`, and the referenced sectors equal `efi_boot_image`'s bytes.
  - `rejects_non_8_3_name`: `"sources/bootwim.longname"` → error.
  - `pvd_fields`: standard identifier `CD001`, version 1, label `SNAPGEIST_RESCUE`, logical block 2048.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3:** Implement. Stream file contents; never load `boot.wim` into memory.
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5:** Commit: `feat(rescue): ADK-free UEFI ISO writer`.

### Task 7: Image sources: WinRE discovery and validation, ADK detection

**Files:**
- Create `crates/ad-rescue/src/media/sources.rs`.
- Test fixtures (text only):
  - `crates/ad-rescue/tests/fixtures/reagentc-enabled.txt`
  - `reagentc-disabled.txt`
  - `dism-imageinfo-winre.txt`
  - `dism-imageinfo-arm64.txt`

**Interfaces:**
- Produces:
  - `pub struct ReAgentInfo { enabled: bool, location: Option<String> }`
  - `pub fn parse_reagentc_info(text: &str) -> ReAgentInfo`: parses the `Windows RE status:` and `Windows RE location:` lines.
  - `pub struct WimImageInfo { architecture: String, name: String, version: String }`
  - `pub fn parse_dism_image_info(text: &str) -> Option<WimImageInfo>`
  - `pub enum ImageSource { WinRe { staged_wim: PathBuf, original: String, version: String }, Adk { winpe_wim: PathBuf, media_dir: PathBuf, oscdimg: PathBuf, version: String } }`
  - `pub fn adk_winpe_root(kits_root10: Option<&Path>) -> Option<PathBuf>`: returns `Some` only if `<root>\Assessment and Deployment Kit\Windows Preinstallation Environment\amd64\en-us\winpe.wim` and `...\amd64\Media` exist.
  - `pub fn locate_winre(info: &ReAgentInfo, system_root: &Path) -> Option<String>`: the enabled location's `\winre.wim`, else `<system_root>\System32\Recovery\Winre.wim` if it exists.
  - `pub fn validate_winre(info: &WimImageInfo, mounted_root: &Path) -> Result<(), String>`: x64 required, plus `Windows\System32\winpeshl.exe` and `Windows\System32\config\SYSTEM`.
  - `pub fn winre_route_paths_are_adk_free(paths: &[PathBuf]) -> bool`: false if any path contains `Windows Kits`, `Assessment and Deployment Kit` or `oscdimg`.
  - `pub const SYSTEM32_DISM: &str = r"%SystemRoot%\System32\Dism.exe";` The WinRE route resolves DISM only from here.

- [ ] **Step 1: Capture the fixtures.**
  - `reagentc /info` output from this host (elevated, read-only; the owner runs it and pastes it, or Task 1's spike log already holds it).
  - The disabled variant, edited from it.
  - `dism /Get-ImageInfo /ImageFile:<staged copy> /Index:1` from the spike.
- [ ] **Step 2: Write the failing tests.**
  - `parses_enabled_location`.
  - `parses_disabled`.
  - `sdk_only_is_not_adk` (Review Focus 1): a temp dir with `Windows Kits\10\bin` only → `None`.
  - `adk_with_winpe_detected`.
  - `winre_falls_back_to_system32_copy`.
  - `arm64_winre_rejected` (Review Focus 5).
  - `winre_missing_winpeshl_rejected` (Review Focus 5).
  - `winre_route_rejects_adk_paths`: `C:\Program Files (x86)\Windows Kits\10\Assessment and Deployment Kit\...\oscdimg.exe` → false.
- [ ] **Step 3:** Run the tests. Expected: FAIL.
- [ ] **Step 4:** Implement.
- [ ] **Step 5:** Run the tests. Expected: PASS.
- [ ] **Step 6:** Commit: `feat(rescue): WinRE discovery/validation and strict ADK detection`.

### Task 8: Media builder and `snapgeist rescue build`

**Files:**
- Create `crates/ad-rescue/src/media/build.rs` and `crates/ad-rescue/src/media/bcd.rs`.
- Modify `crates/ad-cli/src/main.rs`: add the `Rescue { Build { route, out, usb_dir, staging } }` subcommand.
- Test: unit tests for the pure parts.

**Interfaces:**
- Consumes: Tasks 6–7.
- Produces:
  - `pub enum Route { Auto, WinRe, Adk }`
  - `pub fn bcd_commands(store: &Path) -> Vec<Vec<String>>`: the fixed `bcdedit /store` sequence. It:
    - `/createstore`;
    - creates `{ramdiskoptions}` with `ramdisksdidevice boot` and `ramdisksdipath \boot\boot.sdi`;
    - creates an OS loader with `device` and `osdevice` = `ramdisk=[boot]\sources\boot.wim,{ramdiskoptions}`, `path \windows\system32\boot\winload.efi`, `systemroot \windows`, `winpe yes`, `detecthal yes`;
    - creates `{bootmgr}` with `default` set to that loader and `timeout 0`.
  - `pub fn storage_driver_infs(export_dir: &Path) -> Vec<PathBuf>`: INFs whose `[Version] Class` is `SCSIAdapter` or `HDC`.
  - `pub struct RescueManifest { route: String, source_image: String, source_version: String, adk_used: bool, adk_present_on_host: bool, snapgeist_commit: String, files: BTreeMap<String,String> /*sha256*/, drivers: Vec<DriverEntry>, built_utc: DateTime<Utc> }`
  - `pub fn build_media(route: Route, out_iso: &Path, usb_dir: Option<&Path>, staging: &Path) -> anyhow::Result<RescueManifest>`. In order:
    1. elevation check;
    2. select the source (Task 7), recording the `auto` fallback reason;
    3. copy the source WIM with backup semantics to `staging\boot.wim`;
    4. `dism /Mount-Image /Index:1`;
    5. add `X:\Snapgeist\snapgeist-rescue.exe`, `winpeshl.ini` and drivers (`pnputil /export-driver * <staging\drivers>` → `storage_driver_infs` → `dism /Add-Driver`);
    6. `dism /Unmount-Image /Commit`, or `/Discard` on any error;
    7. assemble the media tree (WinRE: `bootmgfw.efi` → `EFI\BOOT\BOOTX64.EFI`, generated BCD, `C:\Windows\Boot\DVD\EFI\boot.sdi`; ADK: the ADK `Media` folder);
    8. write the ISO (WinRE: `write_uefi_iso` with `C:\Windows\Boot\DVD\EFI\en-US\efisys_noprompt.bin`; ADK: `oscdimg -m -o -u2 -udfver102 -bootdata:1#pEF,e,b<Media>\..\fwfiles\efisys_noprompt.bin`);
    9. write `snapgeist-rescue-manifest.json` into the tree and next to the ISO;
    10. if `usb_dir` is set, copy the tree there.
  - Never writes outside `staging`, `out_iso`'s folder or `usb_dir`.

- [ ] **Step 1: Write the failing tests.**
  - `bcd_recipe_exact`: compare against the expected command list, with the strings above verbatim.
  - `filters_storage_infs`: fixtures for `Class=SCSIAdapter`, `Class=HDC`, `Class=Net` → the first two.
  - `winre_build_plan_is_adk_free`: `build_plan(Route::WinRe, ...)` (the pure plan of tool paths and inputs extracted from `build_media`) passes `winre_route_paths_are_adk_free`.
  - `manifest_records_adk_absence`: the WinRE plan on a host without ADK → `adk_used: false, adk_present_on_host: false`.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3:** Implement, splitting out `build_plan` (pure) and executing it in `build_media`.
- [ ] **Step 4:** Run the tests. Expected: PASS. `snapgeist rescue build --help` lists `--route auto|winre|adk`.
- [ ] **Step 5:** Commit: `feat(rescue): media builder and CLI`.

### Task 9: Qualification harness

**Files**, in `scripts/rescue/`:
- `Rescue.psm1` and `Rescue.Tests.ps1`.
- `new-repository-disk-elevated.ps1`: once only. It creates `e2e-whole-disk-sandbox\rescue\repository.vhd` (16 GB, GPT, NTFS, label `SNAPGEIST-BACKUP`), copies `repo.adimg` with hash verification, writes `repository-hashes.json`, and detaches.
- `build-rescue-media-elevated.ps1 -Route winre|adk`: gate, then `snapgeist rescue build`, plus an `-UsbVhd` option that writes the tree to a FAT32 VHD.
- `run-rescue-restore.ps1` (non-elevated). It:
  1. creates an owned VM `Snapgeist-Rescue-<Route>-<8hex>` (EFI, Secure Boot as decided in Task 1, 1 vCPU, 6 GB, no NIC);
  2. attaches SATA0 = new blank 64 GiB `destination-<route>.vhd`, SATA1 = `repository.vhd`, optical = ISO (or SATA2 = USB VHD for the negative run);
  3. drives the session with `keyboardputstring`, plus a screenshot after every step;
  4. waits for "Restore complete";
  5. powers off, detaches the ISO;
  6. boots the destination with `boot-restored-windows.ps1`'s GuestCommand logic (reuse it via a `-DiskPath` parameter added there);
  7. writes `rescue-run.json`.
- `verify-rescue-restore-elevated.ps1`. It:
  1. runs the gate;
  2. attaches the destination read-only;
  3. compares layout, partition and disk GUIDs and the boot loader with `results/source-partitions.json`;
  4. builds a C: manifest and runs `Compare-FileManifests` against the phase-1 source manifest with `NonSystemVolume` rules;
  5. checks test-file hashes;
  6. reads `System.evtx` from the restored disk with `Test-BootEvents`; the baseline RecordId comes from the phase-1 `proof-data.json` (332);
  7. checks the repository hashes are unchanged;
  8. checks rescue logs exist on `repository.vhd` and that the passphrase string is absent from them.

  It writes `results.json` and prints `RESCUE QUALIFICATION PASSED`.

**Interfaces:**
- Produces `Get-RescueKeyPlan -RepoMenuIndex <int> -PointIndex <int> -DestMenuIndex <int> -DestShortId <string>`, which returns ordered steps (`Name`, `Args`, `ExpectScreenSettleSeconds`), and `Test-RescueResultScreen -PngSizes`. The other scripts reuse BootProof functions.

- [ ] **Step 1: Write the failing Pester tests** in `Rescue.Tests.ps1`:
  - the key plan types the passphrase via `keyboardputstring` and never writes it to the log file;
  - the static checks pass (the BootProof static suite applied to `scripts/rescue/*.ps1`);
  - every `*-elevated.ps1` gates first;
  - `repository-hashes.json` round-trip and compare;
  - `verify` refuses when the source disk is attached.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Run `Rescue.Tests.ps1`, `BootProof.Tests.ps1` and `e2e-whole-disk-helpers.Tests.ps1`. Expected: all PASS.
- [ ] **Step 5:** Get an independent review of all new scripts: identity of every disk touched, no host recovery or BCD writes, repository read-only, owned VMs only. Fix the findings.
- [ ] **Step 6:** Commit: `test(rescue): qualification harness`.

### Task 10: Qualify the WinRE route (ADK absent)

- [ ] **Step 1:** Record the ADK absence: `adk_winpe_root` on this host → `None`. Save `adk-absent.json` (registry roots and path checks) into the evidence.
- [ ] **Step 2:** The owner runs `new-repository-disk-elevated.ps1`. Expected: `REPOSITORY DISK READY`, with hashes recorded.
- [ ] **Step 3:** The owner runs `build-rescue-media-elevated.ps1 -Route winre -UsbVhd`. Expected: ISO + USB VHD; the manifest shows `adk_used: false, adk_present_on_host: false`.
- [ ] **Step 4:** Run `run-rescue-restore.ps1 -Route winre` (ISO). Expected: "Restore complete" screenshot, then the restored desktop and a clean shutdown.
- [ ] **Step 5:** The owner runs `verify-rescue-restore-elevated.ps1 -Route winre`. Expected: `RESCUE QUALIFICATION PASSED`.
- [ ] **Step 6:** Negative run, booting from the USB VHD. Drive the session to the destination screen and confirm the excluded list shows the rescue media and `SNAPGEIST-BACKUP` with their reasons. Then attach `repository-corrupt.vhd` instead of `repository.vhd`. It is made once by `new-repository-disk-elevated.ps1 -Corrupt`: a separate copy whose first chunk file under `chunks\` has one byte flipped, with the original repository never opened for write. Preflight fails at "verify" and the destination's first MiB stays zero. Enter a wrong passphrase once and confirm a clean retry. Then quit, with no write.
- [ ] **Step 7:** Classify any failure (Snapgeist vs tooling) before changing anything. Archive the evidence privately and as a sanitized copy (reuse the phase-1 archive script pattern).

### Task 11: ADK route: owner installs the ADK, then qualify

- [ ] **Step 1:** `snapgeist rescue build --route adk` on a host without the ADK prints the exact guidance and exits non-zero. The guidance:
  - install the "Windows ADK" and the "Windows PE add-on for the ADK" from Microsoft's official ADK download page (`https://learn.microsoft.com/windows-hardware/get-started/adk-install`);
  - choose "Deployment Tools" in the ADK installer;
  - rerun the command.

  Test: `adk_guidance_when_missing` asserts the text and the URL.
- [ ] **Step 2:** The owner installs the ADK and the WinPE add-on.
- [ ] **Step 3:** The owner runs `build-rescue-media-elevated.ps1 -Route adk`. Expected: the manifest shows `route: adk`.
- [ ] **Step 4:** Repeat Task 10 Steps 4–5 with `-Route adk`, using a new blank destination. Expected: `RESCUE QUALIFICATION PASSED`.
- [ ] **Step 5:** Rebuild WinRE media now that the ADK is present, and assert the manifest still shows `adk_used: false`. No VM run is needed: the WinRE route itself was qualified in Task 10.

### Task 12: Close the milestone

- [ ] **Step 1:** Add a "WinPE rescue" section to `QUALIFICATION.md`, with both routes, the tested environment, the Secure Boot result, the limitations (physical USB, hardware, NVMe/RST drivers, BitLocker) and full disclosure of any failures.
- [ ] **Step 2:** Update README, PRODUCT (phase 2 complete, phase 3 current), the readiness assessment, and the engine-change record with the final engine build hash.
- [ ] **Step 3:** Run the privacy scan of the new evidence (the phase-1 pattern list plus the repository passphrase, which is test-only but published only in the harness), the checksum file, and `.gitattributes` coverage.
- [ ] **Step 4:** Commit, tag `qualified-winpe-rescue-<date>`, and push.

## Spike results

_(filled in by Task 1)_
