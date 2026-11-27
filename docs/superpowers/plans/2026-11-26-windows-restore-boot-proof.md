# Windows Restore-and-Boot Proof Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Prove whole-disk recovery end to end. A fresh Windows 11 installation is backed up by Snapgeist, restored to a new virtual disk, and booted in VirtualBox, and its data integrity is verified independently.

**Architecture:**
- **Source and boot:** a disposable Windows 11 VM is installed unattended into a `.vhd`. The VM build and the boot of the restored copy run non-elevated through `VBoxManage`, by the agent.
- **Elevated work:** attaching disks on the host, `backup-disk` and `restore-disk` run in two short elevated scripts (A and B). Each is gated by the existing Pester prerequisite.
- **Verification:**
  - Offline file-tree hash comparison before boot.
  - Screenshots during boot.
  - Offline proof after boot: test-file hashes, plus Windows event-log records of a successful start written after the restore time.

**Tech stack:** Windows PowerShell 5.1, Pester 3.4, VirtualBox 7.2.22 (`VBoxManage`, unattended install, VHD backend), DiskPart, the Snapgeist CLI (`target\x86_64-pc-windows-gnu\debug\snapgeist.exe`), and the existing helpers in `scripts\e2e-whole-disk-helpers.ps1`.

**Spec:**
- Owner requirements, 2026-11-26: "Do not mark whole-disk recovery as proven until a restored Windows system successfully boots and its data integrity is independently verified."
- Validate test components before asking for elevated runs: memory `validate-test-tools-before-elevated-runs`.
- Prior milestone: `docs/superpowers/plans/2026-11-26-whole-disk-correctness.md`.

## Global Constraints

- **Engine:** do not change the backup or restore engine unless evidence establishes an engine defect. Do not weaken acceptance criteria or disk-safety restrictions.
- **Disks touched:**
  - Only virtual disks created by these scripts inside `e2e-whole-disk-sandbox\bootproof-<timestamp>\`.
  - DiskPart selects only `select vdisk file="...\.vhd"`, through the validated builders.
  - No physical-disk writes.
- **The restored disk and its source are never attached to the host at the same time.** Identical disk and partition GUIDs would make Windows rewrite one disk's signature.
- **VMs:**
  - Owned names `Snapgeist-BootProof-<role>-<id>`.
  - Networking, USB, shared folders, clipboard and remote display are disabled.
  - Unregistered at the end, with files kept.
  - Never touch other VMs.
- **ISO:** the Windows 11 x64 multi-edition ISO from microsoft.com. Its SHA-256 must equal the value the owner copies from Microsoft's "Verify your download" list before use.
- **Elevated runs requested from the owner:** exactly two, A and B. Each runs `e2e-whole-disk-helpers.Tests.ps1` first and stops before touching any disk if a test fails.
- **Results:** booleans are pass/fail; anything informational is stored as a string with an `_info` suffix.

## Review Focus

1. **Windows 11 automatic device encryption on a fresh install.**
   - Expected: prevented by the answer file.
   - If C: is still encrypted, script A stops before backup with "source C: is BitLocker-encrypted". Snapgeist's own BitLocker refusal remains the backstop.
   - Pinned in Task 2 (generated answer file contains `PreventDeviceEncryption`) and Task 3 (pre-backup encryption check).
2. **The source and the restored disk attached together.**
   - Expected: impossible. Script A detaches the source before creating or attaching the destination. Script B attaches only the restored disk.
   - Pinned in Task 3 and Task 5 tests (the attach-order assertion).
3. **VSS legitimately omits files from the restored C:**, such as `pagefile.sys`, `swapfile.sys`, `hiberfil.sys` and the host's `FilesNotToSnapshot` entries.
   - Expected: every difference is classified. Any unclassified difference fails.
   - Pinned in Task 3 by `Compare-FileManifests` tests.
4. **The VM shows no display or sits at the firmware screen** (this host once showed a 0x0 display with 2 CPUs).
   - Expected: the VM build validates a setup-screen screenshot before the long install.
   - The boot proof never counts a blank or firmware screenshot as success. Boot success needs post-boot event-log evidence (Task 5).
5. **Windows runs a disk check or repair on first boot of the restored copy.**
   - Expected: recorded, not hidden. Script B reports whether the event logs contain disk-repair events and fails on file-system corruption events.
   - Pinned in Task 5.

---

### Task 1: VHD support in the guarded harness

**Files:**
- Modify: `scripts/e2e-whole-disk-helpers.ps1`: generalize `Assert-SandboxVhdx` and the `.vhdx` allow-list patterns.
- Test: `scripts/e2e-whole-disk-helpers.Tests.ps1`

**Interfaces:**
- Produces:
  - `Assert-SandboxVirtualDisk($Path) -> string`: accepts `.vhd` or `.vhdx` inside `$Sandbox`.
  - `Assert-SandboxVhdx` stays as a `.vhdx`-only wrapper for the existing e2e script.
  - `Format-DpSelectVdisk`, `Format-DpCreateVdisk`, `Mount-TestVhdx`, `Dismount-TestVhdx`, `Get-TestDisk` and `Test-VhdxAttached` accept `.vhd` as well.
  - `$DpAllowedLines` accepts `file="...\.vhdx?"`.

- [ ] **Step 1: Write failing tests.**
  - `Format-DpSelectVdisk (Join-Path $Sandbox 'a.vhd')` returns `select vdisk file="…\a.vhd"`.
  - `Format-DpCreateVdisk (Join-Path $Sandbox 'a.vhd') 64` matches `maximum=64 type=expandable`.
  - `.iso`, `.vdi` and `.vhd ` (trailing space) are refused.
  - `New-DpScript @((Format-DpSelectVdisk $vhd), 'attach vdisk')` is accepted.
- [ ] **Step 2:** Run `Invoke-Pester -Script scripts\e2e-whole-disk-helpers.Tests.ps1`. Expected: the new tests FAIL.
- [ ] **Step 3: Implement.** `Assert-SandboxPath` already takes `$Extension`; allow a set (`'.vhd','.vhdx'`). Allow-list regex `\.vhdx?"`.
- [ ] **Step 4:** Run the suite. Expected: all pass (previous 48 plus the new ones).

### Task 2: Build the Windows 11 source VM (non-elevated; agent runs it)

**Files:**
- Create: `scripts/bootproof/new-windows-source-vm.ps1`
- Create: `scripts/bootproof/win11-unattended.xml`: a copy of `C:\Program Files\Oracle\VirtualBox\UnattendedTemplates\win_nt6_unattended.xml` plus a `specialize`-pass `RunSynchronous` command: `reg add HKLM\SYSTEM\CurrentControlSet\Control\BitLocker /v PreventDeviceEncryption /t REG_DWORD /d 1 /f`.
- Create: `scripts/bootproof/BootProof.psm1`: shared pure functions.
- Test: `scripts/bootproof/BootProof.Tests.ps1`

**Interfaces:**
- Produces:
  - `Test-IsoHash([string]$IsoPath, [string]$ExpectedSha256) -> bool`. Case-insensitive; throws if the file is missing.
  - `New-BootProofVmName([string]$Role) -> string`, giving `Snapgeist-BootProof-<Role>-<8 hex>`.
  - Source disk: `bootproof-<ts>\source.vhd`, 64 GB dynamic VHD.
  - `bootproof-<ts>\source-vm.json` with keys `VmName`, `VhdPath`, `IsoSha256`, `ImageIndex`, `InstalledAt`.

- [ ] **Step 1: Write failing tests.**
  - `Test-IsoHash` returns true or false correctly on a temp file and throws on a missing file.
  - `New-BootProofVmName 'Source'` matches `^Snapgeist-BootProof-Source-[0-9a-f]{8}$`.
  - The template file contains `PreventDeviceEncryption` inside a `specialize` pass, and parses as XML apart from VirtualBox's `@@VBOX_` placeholders.
- [ ] **Step 2:** Run `Invoke-Pester -Script scripts\bootproof\BootProof.Tests.ps1`. Expected: FAIL.
- [ ] **Step 3: Implement the module and the template.**
- [ ] **Step 4:** Run the tests. Expected: PASS.
- [ ] **Step 5: Implement `new-windows-source-vm.ps1 -IsoPath <iso> -ExpectedSha256 <hash>`.**
  - Hash check; `VBoxManage unattended detect --iso`; choose the image whose name is exactly `Windows 11 Pro` (image #6 on the 26300.9457 ISO).
  - `createvm` with ostype `Windows11_64`, EFI, TPM 2.0, 2 CPUs, 6144 MB RAM, SATA, `--nic1 none`, USB/audio/clipboard/drag-and-drop off.
  - `createmedium disk --format VHD --variant Standard --size 65536`; attach.
  - `unattended install` with `--script-template=win11-unattended.xml`, a local user `snapgeist` with a test password, `--post-install-command="shutdown /s /t 60"`, without `--start-vm`.
  - Assert that the generated `autounattend.xml` contains `PreventDeviceEncryption`.
  - Start headless and screenshot after 90 s. The agent inspects that the screenshot shows Windows Setup, not a blank or firmware screen, before waiting further.
  - Then poll the VM state every 60 s, up to 120 min, saving a screenshot each poll, until `poweroff`.
- [ ] **Step 6: Run it (agent, non-elevated).** Expected: VM state `poweroff`, `source-vm.json` written, the last screenshot shows the shutdown sequence.
- [ ] **Step 7: Preserve the clean install as a reusable baseline (owner request, 2026-11-26).** Before any test data is added, `VBoxManage clonemedium` copies `source.vhd` to `e2e-whole-disk-sandbox\baselines\win11-<build>-clean.vhd`. The clone gets a new disk identity. Record its SHA-256, VM settings, build and edition in `win11-<build>-clean.json`, and set the file read-only. Later runs start from a copy of the baseline (`-FromBaseline <json>`) and never modify the baseline itself. Expected: the baseline VHD exists, is read-only, and its SHA-256 is recorded.

### Task 3: Elevated script A: test data, backup, restore, offline verification

**Files:**
- Create: `scripts/bootproof/backup-restore-windows-elevated.ps1`
- Modify: `scripts/bootproof/BootProof.psm1` (manifest functions)
- Test: `scripts/bootproof/BootProof.Tests.ps1`

**Interfaces:**
- Consumes: Task 1 helpers; `source-vm.json`.
- Produces:
  - `New-FileManifest([string]$Root) -> hashtable` of relative path to SHA-256. Skips `System Volume Information` and `$Recycle.Bin`; unreadable files are recorded as `UNREADABLE:<error>`.
  - `Compare-FileManifests($Source, $Restored, [string[]]$ExcludedPatterns) -> @{ Missing; Changed; Extra; Excluded; Pass }`. `Pass` is true only when Missing, Changed and Extra are all empty after exclusions.
  - `Get-VssExcludedPatterns() -> string[]`: wildcard patterns for `\pagefile.sys`, `\swapfile.sys`, `\hiberfil.sys`, plus the host's `HKLM\SYSTEM\CurrentControlSet\Control\BackupRestore\FilesNotToSnapshot` values, drive-relative.
  - `bootproof-<ts>\proof-data.json`: injected test files and hashes, plus the restore finish time (UTC).
  - `bootproof-<ts>\restored.vhd`.

- [ ] **Step 1: Write failing tests** with synthetic manifests:
  - identical → Pass;
  - a changed file → Pass false and listed;
  - `pagefile.sys` missing → Excluded, Pass true;
  - an unlisted missing file → Pass false;
  - a `FilesNotToSnapshot` value `$UserProfile$\AppData\Local\Temp\* /s` matches `Users\snapgeist\AppData\Local\Temp\x\y.tmp`.
  - Attach order: parse the script's AST and assert that `Dismount-TestVhdx $SourceVhd` appears before the first reference to the restored VHD.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3: Implement the module functions.** Make them pass.
- [ ] **Step 4: Implement script A, in this order:**
  1. Run the Pester prerequisite (both test files).
  2. Read `source-vm.json` and assert the VM is powered off.
  3. Attach `source.vhd` with `Get-TestDisk` and the safety checks.
  4. Check the raw first sector of the C: partition. If it isn't NTFS (e.g. `-FVE-FS-`), stop with "source C: is BitLocker-encrypted".
  5. Write 3 random files (1 MB, 50 MB, 200 MB) plus `manifest.txt` to `C:\SnapgeistProof\` through a folder mount; remove the mount.
  6. Build the source manifest through the volume GUID path.
  7. Run `disk-info`, `init --encrypted`, `backup-disk`, and `verify` on every snapshot.
  8. **Detach the source.**
  9. Create `restored.vhd` with a `maximum=` equal to the source size in MB, attach it, and `restore-disk`. Require "Read-back verified".
  10. Detach, then attach read-only.
  11. Compare the layout and partition GUIDs with the source partitions recorded in step 3.
  12. Build the restored manifest and run `Compare-FileManifests` with the VSS exclusions.
  13. Check that `EFI\Microsoft\Boot\bootmgfw.efi` is present on the restored ESP, via `Fat32Reader` on a raw ESP copy.
  14. Detach and write `results.json`.
- [ ] **Step 5:** Run the Pester suite, plus a non-elevated run of script A, which must refuse with "Administrator". Expected: all pass; the refusal comes before any disk access.

### Task 4: Boot the restored copy (non-elevated; agent runs it)

**Files:**
- Create: `scripts/bootproof/boot-restored-windows.ps1`

**Interfaces:**
- Consumes: `restored.vhd` and `proof-data.json`.
- Produces: `bootproof-<ts>\boot\*.png` and `boot.json` (`VmName`, `StartedUtc`, `ShutdownUtc`, `Screenshots`).

- [ ] **Step 1: Implement.**
  - Owned VM with the same settings as Task 2, attaching `restored.vhd`, `--nic1 none`.
  - Start headless; take a screenshot every 15 s for up to 10 min.
  - Send an ACPI power-button event after the agent has seen the Windows sign-in screen or desktop.
  - Wait for `poweroff`, with a forced stop after 5 min if needed, recorded as such.
  - Unregister the VM and keep its files.
- [ ] **Step 2: Run (agent).** Expected: screenshots show Windows loading, then the sign-in screen. The agent records which screenshot shows sign-in. A screenshot alone is not boot proof (see Task 5).

### Task 5: Elevated script B: post-boot verification

**Files:**
- Create: `scripts/bootproof/verify-booted-windows-elevated.ps1`
- Modify: `scripts/bootproof/BootProof.psm1`
- Test: `scripts/bootproof/BootProof.Tests.ps1`

**Interfaces:**
- Produces: `Test-BootEvents($Events, [datetime]$RestoredUtc) -> @{ Started; CleanShutdown; DiskErrors; Pass }`.
  - `Started`: an event ID 12 from `Microsoft-Windows-Kernel-General` after `$RestoredUtc`.
  - `CleanShutdown`: a later event ID 13.
  - `DiskErrors`: events from the `Ntfs`, `disk` or `Microsoft-Windows-Ntfs` providers at level 1–2 after `$RestoredUtc`.
  - `Pass` = `Started` and `CleanShutdown` and no `DiskErrors`.

- [ ] **Step 1: Write failing tests** with synthetic event objects:
  - a start after the restore plus a clean shutdown → Pass;
  - a start before the restore only → Pass false;
  - an Ntfs level-2 event → Pass false and listed;
  - no shutdown → `CleanShutdown` false.
- [ ] **Step 2:** Run the tests. Expected: FAIL.
- [ ] **Step 3: Implement `Test-BootEvents`.** Make them pass.
- [ ] **Step 4: Implement script B.**
  1. Pester prerequisite.
  2. Assert the boot VM is unregistered or powered off.
  3. Attach **only** `restored.vhd`, **read-only**.
  4. Re-hash the `C:\SnapgeistProof\` files against `proof-data.json`.
  5. Copy `Windows\System32\winevt\Logs\System.evtx` to the sandbox and run `Get-WinEvent -Path` and `Test-BootEvents`.
  6. Detach and write `results.json`.
- [ ] **Step 5:** Run the Pester suite and a non-elevated refusal check. Expected: pass.

### Task 6: Record the proof

**Files:**
- Modify: `docs/superpowers/plans/2026-11-26-whole-disk-correctness.md`, `docs/readiness-assessment.md`, `README.md` (status line only)

- [ ] **Step 1:** Only if A, Task 4 and B all pass, record the evidence: paths, results, the screenshot showing sign-in, the event IDs and their times. Change the status to "whole-disk restore of a Windows 11 VM boots and verifies (VirtualBox, VHD)". Keep the scope honest: one Windows 11 VM image, SATA virtual hardware, no NVMe, RST or 4Kn, no physical hardware.
- [ ] **Step 2:** If anything fails, record the evidence and classify it as a Snapgeist defect or a tool/environment defect before any change.
## Result: PASSED (2026-11-26)

The milestone is closed. The summary is in [QUALIFICATION.md](../../../QUALIFICATION.md), and the sanitized evidence is in [docs/qualification/2026-11-26-win11-restore-boot/](../../qualification/2026-11-26-win11-restore-boot/README.md).

- Script 0 (source build) and script A (backup, verify, restore, full comparison) each passed on their first complete run. The backup and restore ran once.
- Script B failed twice on graceful shutdown because of test-tool faults, then passed:
  1. The VirtualBox power button was pressed too early.
  2. The power button meant standby on this guest, because VirtualBox exposes a battery.
  3. The offline check looked for shutdown events that Windows writes only on the next boot.

  The fixes were `-ShutdownMethod GuestCommand` (type `shutdown.exe /s /t 0`) and accepting `EventLog 6006` after the last start. Both were independently reviewed.
- The engine was not changed during the milestone. The qualified engine source is tagged `qualified-whole-system-2026-11-26`.
