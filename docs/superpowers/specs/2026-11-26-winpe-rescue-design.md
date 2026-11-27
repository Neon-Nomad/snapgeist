# Snapgeist WinPE rescue environment: design

Status: approved by the owner 2026-11-26. Roadmap phase 2. Phase 1 (whole-system recovery) is qualified and tagged `qualified-whole-system-2026-11-26`.

## Intent

Recover a computer without relying on its installed operating system. Someone whose PC will not start boots Snapgeist rescue media, picks a backup and recovery point, and restores Windows. They need no account, network or license. This completes the product promise: protect a working computer, and recover one that cannot boot. Reliability is the competitive strategy, so the rescue path is held to the same evidence standard as phase 1.

## Goals

1. Build bootable rescue media on the user's own PC, by two routes:
   - **Primary, WinRE:** the PC's own Windows Recovery Environment image.
   - **Fallback, ADK/WinPE:** Microsoft's Assessment and Deployment Kit plus its WinPE add-on.
2. A rescue program inside the media. It lists disks by stable identity, finds backups, lets the user choose any supported recovery point, verifies before writing, requires explicit confirmation, and restores with the qualified engine.
3. Qualify both routes end to end in an isolated VM, reusing the phase-1 backup repository.

## Non-goals (this milestone)

- **Physical hardware, USB-stick writing tests, and NVMe/RST/VMD hardware evidence.** These belong to phase 9.
- **A graphical rescue interface.** The text interface comes first; the Slint evaluation is later, per the shared-engine design.
- **Backup from inside the rescue environment** (offline backup), file-level restore, cloning, resizing, BitLocker, 4Kn. Restore to a larger or smaller disk keeps current engine behavior: larger is allowed by preflight, smaller is refused.

## Anti-goals (a failure even if it "works")

- Writing to the host's active recovery partition, its WinRE configuration (`reagentc`), or the host's boot configuration.
- Any Microsoft image or binary (winre.wim, boot.wim, bootmgr, ISO) in the repository or in releases.
- Any path where a disk is chosen by drive letter alone, or where the rescue media or the repository disk can be overwritten.
- A destructive write before integrity verification and explicit confirmation.
- Any account, activation, subscription, license or network check by Snapgeist.
- PowerShell, WMI, .NET or a browser required inside the rescue environment.
- Logs that exist only on the RAM disk (`X:`) and vanish at power-off.
- Weakening the phase-1 engine guarantees, or changing the engine without a separate record.

## Owner decisions (2026-11-26)

These are verbatim in substance.

**Routes**

- Implement both routes. WinRE is primary: discover and validate the host's recovery image automatically, work only on a staging copy, build the media locally, and inject compatible storage drivers and the native engine.
- ADK/WinPE is the fallback, used when WinRE is missing, incompatible or unusable. Discover an existing compatible ADK/WinPE installation. If there is none, guide the user to obtain the Microsoft components. Both routes use the same rescue interface and engine.

**Rescue behavior**

- Fully offline after media creation. No account, activation, subscription or license checks. No PowerShell inside the rescue environment.
- Identify disks by model, capacity, identifiers and volume labels, never by drive letters alone.
- Protect the rescue media and the repository disk from overwrite.
- Verify backup integrity and destination compatibility before destructive writes, and require explicit destination confirmation.
- Allow any supported recovery point to be selected, not just the latest.
- Preserve recovery logs outside the RAM disk.
- Use Microsoft-signed boot components and preserve Secure Boot compatibility. Never bundle Microsoft recovery images publicly.

**Qualification**

- Reuse the qualified 8 GB encrypted repository; do not repeat the backup.
- Boot the rescue ISO in an isolated VM with a blank destination disk and a separate repository disk.
- Restore entirely from the rescue environment, remove the rescue media, boot the restored disk, and independently verify the recovered system and test data.
- Qualify both routes before closing. Physical hardware testing stays in phase 9.
- Preserve the qualified engine baseline and document engine changes separately.

## Approaches considered

| Approach | Trade-off | Decision |
| --- | --- | --- |
| WinRE only | No download, matches the PC; but WinRE is missing or disabled on some PCs | Rejected alone |
| ADK/WinPE only | Clean and documented; every user must install a multi-GB Microsoft kit first | Rejected alone |
| **WinRE primary, ADK/WinPE fallback** | Most robust; two build routes to maintain and qualify | **Chosen by owner** |

## Design

### Components

1. **Rescue program** (`snapgeist-rescue.exe`, new binary crate). A keyboard-driven text interface over `ad-engine`, built with the same toolchain as the qualified CLI. It runs as WinPE's shell through `winpeshl.ini`, with `cmd.exe` reachable as a diagnostic fallback.
2. **Media builder.** New `snapgeist rescue` commands in `ad-cli`, runnable only on the host, elevated. They:
   - detect a route;
   - stage the image;
   - inject the rescue program, storage drivers and the configuration;
   - produce an ISO.

   The builder may invoke built-in Windows tools on the host (`reagentc.exe /info`, `dism.exe`, `pnputil.exe`) and ADK tools when present. Host-side tooling is not restricted by the "no PowerShell in rescue" rule, but builder's call: prefer native Rust or plain executables.
3. **Engine changes** (recorded in `docs/engine-changes-since-qualified-baseline.md`, each with tests):
   - **WinPE-aware write guard.** Today's guard resolves the "OS disk" from `%SystemDrive%`. In WinPE that is the RAM disk `X:`, so the guard errors and blocks all restores. The new guard:
     - detects WinPE (the `HKLM\SYSTEM\CurrentControlSet\Control\MiniNT` key exists);
     - protects the disk the rescue media booted from, and the repository disk;
     - keeps the existing OS-disk guard unchanged outside WinPE.
   - **A passphrase source for the rescue program**, an in-memory prompt. The existing CLI flag and environment variable stay as they are.
   - Any other change found necessary goes in the same record.

### Building the media

**Route selection.** `rescue build --route auto|winre|adk --out <iso>`. `auto` tries WinRE and falls back to ADK, and reports which route was used and why the other was not.

**WinRE route**

1. Locate the image by reading `reagentc /info`. If WinRE is disabled, use `%SystemRoot%\System32\Recovery\Winre.wim`.
2. Copy it with backup semantics to a staging folder. The host original is opened read-only and never mounted.
3. Validate the copy:
   - it is a WIM with the expected architecture (x64);
   - it is bootable WinRE/WinPE, which means a `MiniNT` image with `winpeshl` support;
   - the version is recorded.

   Failure at any step falls through to ADK in `auto` mode.
4. Mount the staging copy with DISM and add:
   - the storage drivers;
   - `snapgeist-rescue.exe`;
   - `winpeshl.ini`;
   - a build manifest.

   Then commit and unmount.
5. Assemble the ISO from Microsoft-signed boot files taken from the host's own Windows installation (`bootmgfw.efi`/`bootx64.efi`, `boot.sdi`, a generated BCD pointing at `\sources\boot.wim`).

**ADK route.** Detect the ADK and WinPE add-on through their installed-roots registry entries. Use `winpe.wim` and the `Media` folder from the add-on, then follow the same steps 4–5, adding the optional components the rescue program needs (if any are proven necessary). If the ADK is missing, print exact, plain instructions and Microsoft's official download pages, then stop. Snapgeist does not download or install Microsoft components itself.

**Storage drivers.** Export the host's third-party storage-class drivers (SCSI/RAID, NVMe and storage controllers) with their dependencies. Inject only signed x64 drivers, and list each one in the manifest. For this milestone's VM, no extra drivers are needed (AHCI is inbox). Driver injection is exercised and recorded, but proven only on hardware in phase 9.

**ISO creation.** A UEFI El Torito ISO. ADK's `oscdimg` is used when present. The WinRE route needs an ISO writer that doesn't rely on the ADK. Builder's call: Windows' built-in IMAPI2 file-system COM API or a small Rust ISO9660/El Torito writer. Either way, the EFI boot image holds only Microsoft-signed `bootx64.efi`. USB media (FAT32 copy of the same tree) is generated but not tested in this milestone.

**Build manifest** (`snapgeist-rescue-manifest.json`, inside and next to the ISO). It records:
- the route and source image version;
- SHA-256 of every Snapgeist file and every injected driver;
- the Snapgeist commit and build;
- the build time.

It contains no Microsoft binaries.

### The rescue program

**Startup checks**
- Confirm WinPE.
- Enumerate disks through native IOCTLs, without PowerShell or WMI.
- Identify the boot media disk.
- Find a writable, non-target volume for logs.

**Disk list.** For every disk show:
- model (vendor/product);
- capacity;
- bus type;
- serial number when available;
- disk GUID or signature;
- partition table;
- per-partition role, filesystem, size and volume label.

A short stable disk ID is derived from the GUID or serial. Drive letters are shown only as secondary hints. Equal-looking disks are disambiguated by that ID.

**Find backups.**
- Scan volumes for Snapgeist repositories.
- Show each repository's location by disk identity and label, its encryption state, and its recovery points (whole-disk bundles: date, source disk size, partitions).
- The user picks any recovery point. A passphrase is prompted for encrypted repositories, never echoed and never logged.

**Choose the destination.** List eligible disks with the reason others are excluded:
- holds the repository;
- is the rescue media;
- is too small;
- is 4Kn;
- has unreadable identity.

**Preflight before any write**
1. Full integrity verification of every chunk of the selected recovery point (engine `verify`).
2. Destination compatibility: capacity and sector size, using the existing `plan_disk_restore` checks.
3. A summary screen: source recovery point, destination disk identity, what will be erased.
4. Explicit confirmation: the user types the destination's short disk ID.

**Restore.** The existing engine restore, including its read-back verification before the new layout is published. Progress is shown. On success the program shows "Remove the rescue media and restart", with an option to restart now.

**Logs.** A plain-text log and a JSON result are written:
- to `SnapgeistRescueLogs\<UTC timestamp>\` on the first writable non-target volume, preferring the repository disk outside the repository folder;
- otherwise to any other writable non-target volume;
- if none exists, a visible warning says logs will be lost, and the program offers to continue.

Logs never contain the passphrase.

### Secure Boot

Only Microsoft-signed boot components (from the host Windows or the ADK) are on the boot path. Injected drivers must be signed. The qualification VM runs with UEFI Secure Boot enabled and Microsoft keys enrolled. The restored Windows must also boot with Secure Boot on.

## Qualification (acceptance)

Each route (WinRE, ADK) runs the same sequence. Everything stays VM-only, with no physical disks.

1. **Repository disk.** A one-time test-tool step copies the phase-1 repository (`repo.adimg`, 8.04 GB) onto a new VHD (NTFS, labelled e.g. `SNAPGEIST-BACKUP`). It records SHA-256 of every repository file before the test. The same VHD serves both routes.
2. **VM.** Isolated, owned, no network, UEFI with Secure Boot on:
   - SATA 0: a new blank 64 GiB destination VHD;
   - SATA 1: the repository VHD;
   - optical: the rescue ISO.
3. **Rescue restore,** driven by keystrokes with screenshots at every step:
   - boot the ISO;
   - identify the disks;
   - select the repository and its recovery point;
   - unlock it;
   - pass the preflight verification;
   - confirm the destination;
   - restore;
   - check that logs were written to the repository disk.
4. **Remove the ISO;** boot the restored disk to the desktop; clean shutdown with `shutdown.exe` (the phase-1 method).
5. **Independent verification** (elevated, read-only attach), reusing the phase-1 tools:
   - layout, partition and disk GUIDs, and the boot loader match the source;
   - all C: files compared with the **phase-1 source manifest** (154,725 files);
   - test-file hashes;
   - Windows' own event log: start after restore, clean shutdown, no disk or filesystem errors;
   - the repository files are unchanged (hashes from step 1);
   - the rescue logs exist and contain no passphrase.
6. **Negative checks**, without hardware:
   - the rescue program refuses the repository disk and the boot media as destinations;
   - it refuses a too-small destination;
   - a wrong passphrase fails cleanly;
   - a deliberately corrupted copy of one chunk, on a separate scratch copy of the repository and never the qualification copy, fails preflight before any write.

   Unit and file-backed tests cover selecting a non-latest recovery point. The qualification repository has only one recovery point and must not be modified.

**Expected cost per route:** about an hour for the restore inside the 1-vCPU VM, plus about an hour for the unattended full-file comparison. Builder's call is to run them back to back with a single elevated script where possible.

Evidence is archived, sanitized and published the same way as phase 1. QUALIFICATION.md gets a new section.

## Process constraints carried over

- Every new test-tool component is validated on its own (Pester and non-elevated runs) before any elevated run, and independently reviewed before an elevated run.
- Small, targeted elevated scripts are preferred, with a prerequisite test gate.
- Failures are classified as Snapgeist or tooling before anything changes.
- Engine changes need evidence of necessity and their own record.

## Owner answers after the builder check (2026-11-26)

- **The WinRE route must genuinely work without the ADK installed.** Otherwise WinRE as the default is pointless. Consequences:
  1. The WinRE route never calls, loads or looks for ADK tools: no `oscdimg`, no ADK `Media` files and no ADK DISM. It uses only the host's built-in Windows tools and Snapgeist's own code.
  2. The builder records in the manifest that no ADK component was used. A test asserts that WinRE-route code paths cannot resolve ADK locations.
  3. Order: the WinRE route is built **and fully qualified first, on this PC while the ADK is not installed**. The qualification evidence records that the ADK was absent, through its registry and installation-root checks.
  4. Only after that does the owner install the ADK, and the ADK route is qualified.
- **ADK installation:** the owner installs the ADK and its WinPE add-on on this PC, following Microsoft's official links and the exact steps Snapgeist provides.
- **Secure Boot:** first, enroll Microsoft's official 2023 Windows UEFI CA certificate into the test VM's firmware (test VM only) if the default keys do not trust the boot files. If Secure Boot still cannot work in VirtualBox, close with Secure Boot off, recorded as an explicit limitation moved to phase 9.
- The owner accepted the calls below.

## Calls made after the builder check (proposer's calls; owner may correct)

- **Where the WinRE route is built: the development host.** That is literally "the user's own PC", which is the real-world scenario: Windows 11 Home, build 26300. Only a staging copy is mounted with DISM, so the host's recovery partition and its `reagentc` configuration are only read. The qualification claim names the WinRE version used. The resulting media restores the Windows 11 Pro backup; the two don't need to match.
- **Engine build:**
  - The rescue qualification runs the changed engine. That changed build becomes the newly qualified restore engine.
  - The phase-1 tag stays as the record of the previous baseline. Phase 1 is not re-run: the backup code is unchanged, and the restore path is exercised end to end again by this milestone.
  - A release build and a static C runtime or MSVC toolchain are allowed if risk 1 requires them. Each is recorded in the engine-change record with the reason.
- **Writable boot media:** for the WinRE route, the negative checks also boot the VM from the USB-layout tree on a small FAT32 VHD. That proves the USB layout boots, in a VM, and that the guard refuses the boot media when it is a writable disk. The ADK route is tested from the ISO only.

## Left to the builder

- The text-UI library. It must work in the WinPE console; prove this early with a minimal rescue binary booted in WinPE, before building the full UI.
- How the ISO writer is implemented.
- How the WinRE image is validated.
- The driver-export mechanism.
- The exact screen layouts.
- The repository discovery strategy (bounded scan depth).
- The exact log format.

## Known risks to retire early

1. The GNU-toolchain Rust binary must run in WinRE and WinPE: its runtime DLL dependencies (`msvcrt`, `bcryptprimitives`, etc.) need to be present. A day-one spike boots a hello-world rescue image.
2. Whether the WinRE image can be repurposed: replacing the WinRE shell through `winpeshl.ini` may need `startnet`/recovery-shell adjustments.
3. Secure Boot in VirtualBox 7.2: UEFI variable store and Microsoft key enrollment on this host.
4. Restore speed inside a 1-vCPU VM may exceed an hour.
5. Building the ISO for the WinRE route without the ADK.
