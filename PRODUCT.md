# Snapgeist — Product Context

- **Product**: Snapgeist — Open-source (Apache-2.0 / MIT), chainless, self-verifying disk imaging, cloning, and backup suite for Windows (with portable core for Linux).
- **Surface Mode**: `Operate` — Users are protecting, verifying, browsing, and restoring their PCs and files.
- **Audience**: Everyday Windows home users first; technicians second. Managed business protection is outside the current product scope.
- **Engine decision**: Rust is the sole production backup-format and recovery implementation, shared by desktop and WinPE rescue. The Node service is frozen as historical reference, with no further development.
- **Desktop direction**: Windows-native utility interface (see "Interface design requirement" below). The current Tauri + React plan is under review against that requirement; whatever toolkit is chosen invokes the shared Rust operations directly, with no HTTP service. WinPE uses a separate guided Rust text interface first, followed by a Slint compatibility evaluation for a graphical wizard; rescue must not depend on WebView2.
- **Native encryption**: XChaCha20-Poly1305, with Argon2id key derivation and Zstd compression. The frozen Node prototype uses a different format and is not interchangeable with native repositories. **If you lose your passphrase, your backups cannot be recovered.**
- **Core promises to prove before release**: Independent snapshots; restore and boot evidence; SSD migration; rescue USB recovery including NVMe and Intel RST driver handling; simple protection setup with persistent scheduling.
- **Next engineering prerequisite**: Establish and enforce image-format versioning before further feature development.

## Required recovery behavior

1. Automatically verify every backup chunk by hash; offer an optional actual VM boot test with evidence.
2. Rescue builder automatically includes the host's required NVMe/RST/VMD storage drivers and self-checks that the recovery environment can see the system disk.
3. Clone the full GPT layout, including boot and recovery partitions, repair boot for the new disk, and tell the user to disconnect the old drive before first boot.
4. VSS failures get bounded short timeouts, a retry without writers, plain-English errors and an offline backup option from rescue USB. Identify writerless results accurately.
5. Identify backup drives in rescue by label and capacity, verified against stable device identity; never use a drive letter as identity or the basis for selecting a destructive target.
6. Restoring never requires an account, activation, a license, subscription status or access to an online service.

## Local job status log

The shared Rust engine must persist a local job log for backup, verification, restore, clone and rescue-media jobs. Record a job ID, operation, start/end time, running/success/failure/cancelled/interrupted status, and an actionable error code/message on failure. Keep the log available across app restarts and in offline rescue; do not require an account or cloud service, and never record passphrases or keys.

## Product philosophy (owner decision, 2026-11-26)

Build something people would choose even if Macrium Reflect were still free. Free and open source is a permanent commitment, not the primary competitive advantage. Snapgeist competes on functionality, reliability, usability and innovation.

## Brand and naming (owner decisions, 2026-11-26)

Full visual identity and marketing guidelines: [BRAND.md](BRAND.md).

| Element | Decision |
| --- | --- |
| Official brand | **Snapgeist** |
| Descriptive product name | **Snapgeist Backup**: the everyday name in window and installer titles, store listings and the website title |
| Product descriptor | **Free backup and recovery for Windows.** |
| GitHub repository description | **Free, open-source backup and recovery for Windows.** |
| Primary marketing slogan | **Free forever. No ball and chain included.** (changed 2026-12-06, see BRAND.md) |
| Secondary tagline | **Remember me.** Retained for possible marketing use; not required in logos or product lockups |
| Official mascot | The Chain-Breaker ghost. No secondary mascot. |

"Snapgeist" alone can read as a photo or ghost-camera app. Wherever the brand name appears on its own, the word "Backup" or the product descriptor must accompany it.

The descriptor leads with "free" as a search and comparison hook. The product still competes on functionality, reliability and usability (see "Product philosophy").

**Claims rule:** do not advertise any capability (for example system recovery, verified or boot-tested restore, SSD migration, rescue media or drive health) until it has passed its release qualification gate. Proof of restore is promoted in the README and website body only after boot-testing ships.

Technical identifiers are unchanged: `snapgeist.exe`, `snapgeist-mcp`, the `SNAPGEIST_*` variables and the `snapgeist.adimg` format ID.

**Pending (paused with UI work):** desktop metadata still reads "Snapgeist — Self-Verifying Backup & Disk Imaging" (`apps/desktop/src-tauri/tauri.conf.json` `productName` and window title, `apps/desktop/index.html`). Change it to "Snapgeist Backup" when desktop UI work resumes.

Branding work must not interrupt or reprioritize whole-disk recovery qualification.

## Product identity

Snapgeist brings together five complementary capabilities that work as one product, not disconnected utilities:

- **Detect:** identify available indicators of drive deterioration.
- **Protect:** create reliable backups.
- **Prove:** verify backup integrity and demonstrate bootability.
- **Recover:** restore files, partitions, drives or complete systems.
- **Replace:** migrate Windows and data to replacement storage.

Example of the connection: a Detect warning shows the latest Protect result and its Prove status, and offers Replace (migration) or Protect (back up now) as the next step.

## Version 1.0 requirement: read-only drive health reporting

Retrieve and display available SMART (ATA) and NVMe health information for physical storage devices: SATA HDDs, SATA SSDs and NVMe devices, wherever the controller exposes it, using Windows storage APIs (for example `IOCTL_STORAGE_QUERY_PROPERTY` with storage-protocol/NVMe health-log and device-temperature properties, and ATA SMART pass-through where supported).

Report, where available:

- Current temperature.
- Overall reported health status.
- SSD estimated remaining endurance.
- Power-on hours and power-cycle count.
- Reallocated, pending and uncorrectable sectors (ATA).
- Media and data-integrity errors (NVMe).
- Critical hardware warnings.

Rules:

- An unsupported or unavailable measurement is shown as **unavailable**, never as healthy. "No data" is never a passing result.
- Temperature and endurance warnings use device-reported thresholds (for example NVMe warning/critical composite temperature and available-spare threshold) where available. Generic thresholds are labelled as generic.
- Reporting is read-only. Do not start self-tests, surface scans or other intensive diagnostics automatically.
- Snapgeist protects data, not hardware. It is not a disk repair utility, a hardware optimizer or a full CrystalDiskInfo replacement.

## Version 1.0 requirement: protection recommendations driven by drive health

Connect health findings to backup and recovery state:

| Condition | Recommendation |
| --- | --- |
| Deteriorating drive | Back up important data now; plan replacement. |
| High temperature | Display a temperature warning (device thresholds where available). |
| Critical hardware warning | Prioritize data preservation above other tasks. |
| Aging SSD (endurance used) | Plan replacement; offer migration (SSD clone) where appropriate. |
| Hardware warning with missing or outdated backup | Prominent notification. |
| Hardware warning with an existing backup | Show that backup's date and its verification status (completed / integrity-verified / boot-tested) alongside the warning. |

Never start destructive operations automatically. A severely failing drive may need specialized data recovery rather than ordinary cloning. Say so rather than steering the user into an intensive clone of a failing device.

## Interface design requirement: Windows-native utility

Snapgeist must look and behave like a legitimate Windows system utility, at home beside Disk Management and Computer Management but more modern and intuitive. It is not a website or SaaS dashboard embedded in an executable.

- Windows Fluent Design conventions and Segoe UI typography.
- Familiar Windows menus, toolbars, tabs, context menus and dialogs.
- Compact, information-rich layouts with resizable panels where appropriate.
- Graphical disk and partition maps with storage-utilization indicators.
- Drive health and temperature indicators beside each physical disk.
- Native system light/dark mode.
- Advanced functionality reachable without cluttering the default experience.
- Minimal decoration and animation.
- Clear visual distinction between **completed**, **integrity-verified** and **boot-tested** backups.

The desktop UI technology must be chosen to satisfy this requirement; see the open decision in the shared-engine design.

## Workstreams (2026-11-26)

| Workstream | Status |
| --- | --- |
| Engineering | Whole-system recovery qualification **complete** (2026-11-26, [QUALIFICATION.md](QUALIFICATION.md)); WinPE rescue environment is the current milestone |
| Branding | Direction approved ([BRAND.md](BRAND.md)); production assets pending |
| Marketing | Organic growth strategy with a $0 advertising budget; claims limited by the release-gate rules in BRAND.md |

Engineering qualification takes priority. Branding and marketing work proceed without displacing it.

## Roadmap (owner decision, 2026-11-26)

| Phase | Milestone |
| --- | --- |
| 1 | Whole-system recovery qualification: **complete** ([QUALIFICATION.md](QUALIFICATION.md)) |
| 2 | WinPE rescue environment (current) |
| 3 | SSD cloning and migration |
| 4 | Windows-native desktop application, with drive health reporting built in as the interface develops |
| 5 | Integrated drive health reporting |
| 6 | Scheduling and retention management |
| 7 | Integrated Proof of Restore |
| 8 | Performance optimization (baseline: [performance-baseline.md](docs/qualification/2026-11-26-win11-restore-boot/performance-baseline.md)) |
| 9 | Broader hardware qualification |
| 10 | Public beta |

Reliability is the competitive strategy. Recovering a computer that will not start comes before the desktop application, and the interface work starts before every backend feature is finished.

## Development priority (owner decision, 2026-11-26)

Drive health implementation and UI development must not take priority over proving safe, accurate, bootable whole-system backup and recovery. The current whole-disk correctness and safety milestone continues uninterrupted. All existing safety requirements and release gates remain mandatory.

## Acceptance criteria for the new requirements

Drive health (Detect):

1. On each supported device class (SATA HDD, SATA SSD, NVMe), every listed metric is reported either with a value and its source (ATA attribute ID or NVMe log field) or as unavailable with a reason. Tested against recorded device responses (fixtures), plus at least one real device per class before release.
2. A device or controller that exposes no health data yields an all-unavailable report with overall status "unknown", never "healthy". Tested with a fixture that returns errors or empty data, for example a USB bridge or a virtual disk.
3. Temperature and endurance warnings use device thresholds when reported. A fixture with custom thresholds proves the device values, not generic ones, trigger the warning.
4. Reading health issues only read-only queries. Tests assert that no self-test, scan or write command is sent.
5. Health queries are bounded by timeouts. A hung or failing query reports unavailable and never blocks backup or restore.

Protection recommendations:

6. A table-driven test maps each condition in the recommendation table, combined with each backup state (none, outdated, completed, integrity-verified, boot-tested), to the expected recommendation and prominence.
7. No recommendation starts an operation by itself. Destructive operations still require the existing explicit review and erase confirmation.
8. A severely failing device (critical warning or rapidly rising error counts) produces "consider specialized data recovery" guidance instead of offering a full clone as the primary action.

Windows-native interface:

9. A design review against the interface requirement list, with screenshots in light and dark mode at 100% and 150% scaling.
10. Backup state labels distinguish completed, integrity-verified and boot-tested in every list and detail view. The "boot-tested" label is shown only for real VM boot receipts.
11. Keyboard access and screen-reader names are present for menus, toolbars, disk maps and dialogs.

## Architectural dependencies

- **Health queries** live in `ad-disk` (Windows storage APIs), beside the new disk geometry and identity code. They are keyed by the same stable disk identity used for backup and restore, never by drive letter.
- **Recommendations** live in the engine and need the persistent **local job log** and snapshot verification and boot-proof state. The job log is therefore a prerequisite.
- **Replace (migration)** depends on the whole-disk correctness milestone (real geometry, layout validation, destination preflight) and the planned cloning and boot-repair work.
- **Prove (boot-tested)** depends on real VM boot receipts. The current engine boot-proof stub must not feed the boot-tested label.
- **Interface:** the "Windows-native utility" requirement constrains the desktop UI toolkit choice (open decision in the shared-engine design). The rescue (WinPE) UI cannot depend on WebView2.
