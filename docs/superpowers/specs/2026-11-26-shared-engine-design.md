# Snapgeist: one engine for home protection and rescue

Status: draft for review. The shared Rust engine, frozen Node reference and text-first WinPE UI sequence are owner decisions. This implementation design awaits approval.

## Intent

Make Snapgeist a credible everyday Windows home-user alternative to Macrium, with recovery reliability as a release requirement. The defining experience is simple PC protection, independent snapshots, SSD migration, rescue media and visible evidence that the user's restored Windows image boots. Technicians are a secondary audience. Business management is outside the current scope.

The full product goal remains in scope. The first engineering milestone below does not constitute a finished home-user release.

All core home features in this design remain usable without purchase or subscription: protection, scheduling, verification, VM restore proof, file recovery, SSD cloning and rescue. A VM test may require a separately installed supported hypervisor, but Snapgeist must not introduce a paid feature gate. Resolve the existing Apache/MIT distribution mismatch before release. Publish the format and independent build/recovery instructions so access does not depend on the founder or a hosted service.

## Owner decisions and approaches

The owner chose a shared Rust engine over extending the Node desktop service. One engine reduces divergent format and restore behavior between the installed app and the rescue environment. It costs more integration work upfront than expanding the existing HTTP prototype.

`ad-format` will own production format encoding, decoding, version checks and compatibility handling. `ad-engine` will own operations using that format. Desktop, CLI, rescue and MCP will call those crates rather than implement storage themselves.

Freeze `apps/server` as reference only. Do not add functionality, fixes, new tests or migrations there. Remove it from production startup, packaging and supported instructions when the native desktop replacement lands. Its historical source may remain clearly marked as reference; it is not a second supported format implementation. Do not silently reinterpret its repositories as Rust repositories. Retain historical data untouched. A future user-facing importer, if approved, must be written in Rust; it is not part of this design.

## UI approaches and recommendation

Desktop: retain Tauri + React and replace the hardcoded localhost HTTP dependency with typed Tauri commands backed by Rust. This preserves UI investment. Windows desktop packaging must account for Tauri's WebView2 dependency.

WinPE needs a separate executable and interface. Do not ship Tauri, Node, WebView2 or a browser as rescue prerequisites.

Options discussed with the owner:

1. A guided Rust text interface first: lowest dependency burden, straightforward keyboard recovery and diagnostics, but less familiar for home users. Follow it with a Slint compatibility test for a graphical rescue wizard.
2. A Slint software-rendering compatibility test first: a better route to a graphical home-user rescue experience, but compatibility must be demonstrated in the actual WinPE image before committing to it.
3. egui/eframe: possible native Rust GUI, but its standard rendering paths introduce graphics dependency questions in WinPE. It is not recommended without stronger evidence than the alternatives.

The owner chose text recovery first, followed by Slint evaluation. Text recovery is an engineering milestone and fallback; the complete home-user rescue experience still needs usability validation. Do not add Slint until the compatibility test is planned. WinPE compatibility is unproven for both proposed interfaces until tested.

### Competitor interface reference supplied by the owner

The owner supplied a Macrium Reflect X Server Plus screenshot and emphasized its importance. Treat the visible interface as a product reference, not evidence that any unseen Macrium behavior works a particular way. The screenshot shows a physical disk with five partition cards, labels and filesystems, used/total capacities, selection controls, nearby clone/image actions, rescue access, and backup/schedule/status/log navigation. It also contains server-specific tasks and purchase controls; these do not establish requirements for Snapgeist's home-user scope.

Proposed Snapgeist principles drawn from this reference:

- Make real disks and their partitions inspectable. Show model, stable identity, capacity, Windows/EFI/recovery roles, filesystem and used/total space when known. Unknown information must remain unknown, not simulated. Keep small system partitions discoverable even when a proportional map would make them difficult to select.
- Make the relationship between the Windows volume and the boot/recovery partitions clear. The default "Protect this PC" selection includes the partitions the engine identifies as required for recovery; explain that selection and keep individual partition controls available in advanced details.
- Place backup and SSD-clone actions in the context of the selected disk. Carry the selected source identity into the operation's review; restore/clone review must distinguish source and destination and identify what will be erased.
- Keep existing backups, schedules, current jobs, logs and rescue-media readiness readily accessible. Home users should be able to answer what is protected, where the backup is, when it last succeeded and how to recover.
- Give restore evidence equal prominence: display integrity verification and actual VM boot test as separate states, with screenshot/receipt access and an accurate explanation of failures or tests not run.
- Preserve a short default protection flow while allowing users to inspect underlying storage details. A simple interface must not conceal disk identity, recovery requirements or the consequences of a destructive action.

These are design proposals derived from the supplied reference. Exact visual styling, navigation and layout remain to be shown and reviewed. Neither a pixel-for-pixel reproduction nor a generic statistics dashboard is implied by the reference.

## First implementation milestone: format versioning

Do this before other feature development. Today `RepoConfig` writes `format_version: 1` but neither repository open path enforces it. Snapshot manifests and whole-disk bundles have no version field. The Node and Rust prototypes also both claim version 1 despite different schemas and algorithms.

Proposed compatibility contract:

- Define the format identifier and supported version constants in `ad-format`, independently from the app version.
- New repositories use an explicit identifier `snapgeist.adimg` and format version 2. The increment distinguishes newly governed repositories from existing untagged prototype repositories.
- Version 2 is deliberately a version-enforcement milestone over the existing data model, not a declaration of a final disk-layout schema. Current raw GPT structures assume 512-byte logical sectors. Document that restriction and reject unsupported geometry; do not imply versioning alone adds 4Kn support. If exact geometry or later file metadata requires incompatible structures, introduce the next format version with fixtures and a documented reader policy rather than changing version-2 meaning. The product may need that next version before release.
- Repository configuration, snapshot manifests and disk bundles carry explicit format versions. New writes use version 2 consistently. Move persistent disk-bundle schema/codec ownership into `ad-format` without making it depend on `ad-engine`; disk-layout records may be moved with it.
- Read existing Rust version-1 repositories using a narrowly defined compatibility decoder. Existing version-1 snapshot and disk-bundle records may omit their version, but only in a positively identified legacy Rust repository. Document the exact legacy schema and algorithm requirements. Missing repository versions, unsupported versions, invalid types, unknown format identifiers and Node-shaped configurations fail with actionable errors.
- Initially permit version-1 repositories as read-only recovery sources. Do not mutate their manifests, proofs, configuration, chunks or retention state. Creating new backups into them requires an explicit future upgrade workflow. No automatic migration or in-place rewrite is included.
- Legacy recovery means byte-correct recovery of valid captured data, not repair of data the historical writer never captured correctly. Preflight whole-disk bundles, referenced snapshots, lengths, offsets and GPT consistency before opening a target. Reject structurally unsafe or incomplete bundles with a recovery explanation; provide read-only verification and inspection where possible. Existing synthetic boot-proof records are untrusted historical metadata and must never appear as demonstrated boot success.
- Version 2 records require explicit versions; do not silently default missing versions in new repositories. Reject records with an incompatible version or mismatched repository version.
- Validate version headers before key derivation, payload interpretation, repository mutation, restore target creation/truncation or raw-device access. Unsupported data must not reach retention or garbage collection.
- `init` must refuse an existing repository instead of replacing its configuration. An invalid or unsupported repository must never be overwritten through initialization.
- Every production caller, including direct engine restore APIs and disk-bundle APIs, must reach these checks. Version validation is not merely a UI or CLI check.
- Preserve existing chunk bytes and legacy cryptography when reading old Rust backups. Do not rename files/extensions as part of versioning. Legacy readers predating these checks cannot be retroactively made safe; document that limitation rather than promising universal forward compatibility.
- Future incompatible schemas or algorithms require a new format version. Readers fail closed on unknown versions. Additive fields may be ignored only when they do not change required recovery semantics. Document supported versions and any explicit upgrade path with each change.

Before implementation, write the public format specification describing the actual repository layout, configuration, algorithms, chunk encoding, snapshot manifests, disk bundles and version rules. Clearly separate compatibility guarantees from features not yet implemented, such as authenticated manifests. Provide deterministic non-secret fixtures for supported versions.

Acceptance tests for this milestone:

1. New repositories and written manifests/bundles contain the identifier/version required by the specification and round-trip using `ad-format`.
2. Valid legacy Rust fixtures, covering raw-key and passphrase encryption, can be listed, verified and restored without changing repository bytes. Mutating operations are refused. Invalid or incomplete legacy bundles are rejected before any destination write; tests do not imply all historical captures are recoverable.
3. Future, missing, malformed and mismatched versions fail through every public read/write route. Node-shaped repositories are explicitly rejected.
4. Unsupported input leaves both repository and prospective restore targets untouched, including pre-existing sentinel files. Initialization preserves an existing repository's configuration and contents.
5. Format specification examples and fixtures match actual serialized bytes and algorithm choices. Desktop/rescue/CLI use the same crate rather than separate decoders.

## Shared operation boundary

Keep UI-specific models and rendering out of the engine. Share serializable requests, job events, error codes and operation results across Tauri and the rescue CLI. UI adapters may differ; backup semantics and validation may not.

Long operations run outside the UI thread. Track job IDs, progress, cancellation boundaries and durable completion/failure status. Cancellation must not publish a successful snapshot or verification receipt. Ordinary discovery must not substitute fabricated hardware for failure.

The owner explicitly requires a persistent **local job status log** as engine work. A shared Rust logging component records job ID and operation, UTC start/finish timestamps, running/success/failure/cancelled/interrupted status, and an error code plus plain-English error on failure. Desktop renders local time; rescue can inspect logs offline without an account or license. Log state survives app restarts, and unfinished jobs after a crash are identified as interrupted rather than successful. Log-write errors are visible rather than silently discarded. Never log credentials, repository passphrases or encryption keys. Tests cover success, operation failure, cancellation, restart/crash interruption, timestamp ordering and credential redaction. This is a required engine deliverable alongside format/native integration, not implemented by the existing VM test journal.

Desktop uses a controlled privileged operation boundary for VSS and raw disk operations. Resolve disk identity in Rust, revalidate before writes, and require a concrete erase confirmation for restore/cloning. Do not grant arbitrary shell execution through the UI. The exact worker/IPC mechanism is left to the implementation plan and must cover scheduling while the UI is closed.

Preserve the existing intended file-recovery experience when cutting over the desktop: actual folder backup, file listings/search, preview with bounds, and individual-file restore must use Rust implementations. Today's native stream snapshot is not a complete folder tree or file-recovery index. Design and version the necessary path, size, file metadata and chunk mapping in Rust before exposing these functions. Do not ship buttons backed by Node or remove these flows silently. A native integration development milestone may expose only capabilities actually available, but the home-user release includes them.

Rescue invokes the same operations directly without depending on the installed app, network access or VSS. WinPE recovery operates on offline targets. Do not assume PowerShell/WMI components exist in a minimal WinPE image; use native Windows APIs for required discovery and restore. Desktop live imaging can use VSS through its own Windows adapter.

## Reliability work required before a home-user release

### Additional owner requirements: recovery and cloning

These are mandatory release requirements supplied on 2026-11-26, not optional roadmap items:

1. **Automatic restore verification.** Hash every chunk as part of automatic backup verification, including validating authenticated encryption where used. Offer an optional actual VM boot test. Keep integrity, reconstructed-image checks and observed guest boot as separate results. Fail verification on any missing/corrupt/misordered chunk or invalid manifest mapping; no fabricated successful VM results.
2. **Storage-ready rescue media.** Automatically collect and include the host's required storage-controller drivers, including applicable NVMe, Intel RST and VMD drivers, with dependencies and matching architecture. Check the built recovery environment's ability to enumerate the intended system disk; record the disk identity and result. A successful image build or driver export alone is not proof that WinPE sees the disk. Provide an explicit failed/unverified result until the actual boot/self-check supplies evidence. Image-only VM tests do not establish physical RST/VMD compatibility; hardware evidence is also required.
3. **Complete bootable cloning.** Copy the complete GPT layout and every required partition, including EFI, MSR, Windows and recovery, and perform boot repair for the selected new disk. Validate primary/backup GPT and the new disk's boot configuration. Show a final instruction to shut down and disconnect the old drive before first boot from the new one. Any resizing must preserve all partition roles and have independent tests; never silently omit a partition to fit a smaller target. Boot repair must operate on the selected target's Windows/EFI volumes, not the host's active boot configuration.
4. **Usable VSS recovery paths.** Use bounded short per-operation timeouts and a bounded overall retry budget. On applicable writer failure, retry without writers and record that consistency mode. Explain the concrete failure and next action in plain English. Always offer an offline backup workflow using the rescue USB when live backup cannot proceed. A timeout must cancel/clean up resources rather than leave orphan shadow copies or a hung UI; writerless success must not masquerade as writer-consistent success.
5. **Rescue disk identity.** Present backup drives by label and capacity and correlate them with stable disk/volume identifiers and partition layout. Drive letters are transient mount locations only. Disk ordering and letters changing between Windows and WinPE must not alter source/target selection. Duplicate labels and equal capacities require disambiguation using stable identifiers; no destructive operation is chosen solely from label/size or drive letters.
6. **Unconditional access to restore.** Restore works offline with no account, login, activation, license key, subscription check, trial state or vendor service. An encrypted repository still requires its user-held decryption secret; that is not product licensing. The rescue environment must retain the same access guarantee if Snapgeist's project or hosting disappears.

Required acceptance evidence: inject a bad chunk and a failed VM boot; verify storage self-check failures with missing drivers and success on representative NVMe/RST/VMD hardware; migrate a full multi-partition GPT fixture and boot the repaired clone with the source disconnected; simulate writer errors and hung VSS calls with cleanup checks; reorder disks/change letters and use duplicate labels without misselection; restore in a network-disabled environment with no account/license configuration. These checks supplement the broader release gates below.

The assessment in `docs/readiness-assessment.md` supplies initial findings. Required follow-through includes:

- Atomic, durable snapshot and bundle publication; interrupted writes must leave earlier restore points intact. Concurrent backup/retention must not collect chunks needed by in-progress or retained backups.
- Bundle-aware deletion and retention. A retained whole-disk backup must keep every required component snapshot/chunk live. Users must never need to manage internal component snapshots.
- Exact disk geometry and partition-to-volume mapping; validated offsets, lengths, GPT records and destination capacity. Do not use partition size as an OS-volume identity heuristic.
- Bounded memory restore; preflight integrity and path checks; a plan for interruption and disk-full handling. Reject unsafe source/target combinations. The running-system disk guard must distinguish desktop safety from deliberate offline WinPE system recovery.
- Persisted jobs and schedules using the selected real source and destination. A missing external drive must produce an honest skipped/failed state and preserve existing backups. Report missed runs after restart.
- Passphrase creation/unlock and recovery guidance with no production demo keys. Protect stored scheduling credentials using Windows facilities and document their recovery limits.
- Real snapshot and whole-disk restore tests, including corruption, wrong passphrases, interruption and deletion/retention. The five Node tests are historical evidence only, not Rust release gates.

## Restore evidence

Separate cryptographic integrity, image reconstruction, VM startup and confirmed guest boot. Report passed, failed, unsupported, not run or cancelled accurately. Fixed durations and successful chunk verification cannot create a boot-success receipt.

Restore the chosen disk backup into a disposable test image. Boot it in an isolated VM with no external networking or access to host data. Detect a defined guest boot milestone with evidence, capture a validated screenshot, and bind the receipt to the exact backup and test settings. A login screen may be the attainable evidence for a locked machine; do not claim the user's desktop was reached unless it actually was.

Record timeout, unsupported hardware, encrypted guest state and VM runner failure without success. Preserve the original backup. VM success is evidence about that VM test, not a guarantee of physical-hardware compatibility. The release suite must also test actual WinPE recovery.

## SSD migration and rescue media

SSD cloning remains a core home-user feature. Present source/target identity and the erasure consequence plainly. Support and verify larger-drive migration; any smaller-drive migration needs filesystem-aware resizing and explicit tested limitations. Never advertise it based on copying GPT offsets alone.

Build rescue media from the user's installed Windows ADK/WinPE components, with a reproducible manifest of Snapgeist binaries and included drivers. Resolve component redistribution and signing requirements before distribution. Include driver injection/loading and disk rescan; test NVMe and Intel RST/VMD configurations. Do not promise universal driver support based on one VM boot.

## Sequence and release gates

1. Approved format specification, version enforcement and legacy Rust recovery fixtures.
2. Native toolchain verification; storage/restore reliability and dependency-aware retention tests.
3. Shared operation API and native desktop integration; no production Node path.
4. Chosen WinPE interface, bootable media and a demonstrated full offline system recovery.
5. Real isolated VM proof, persistent protection schedules and end-to-end home setup.
6. SSD cloning and hardware/driver validation; usability and release evidence across all promises.

The implementation plan may reorder independent work after versioning, but cannot omit required product capabilities or weaken recovery gates. UI polish is not evidence that the product goal is complete.

Native verification setup is now resolved: digest-checked portable w64devkit supplies C compilation/binutils and Rust's bundled GNU linker supplies its matching runtime libraries. The existing Rust workspace passes eight baseline tests; `scripts/test-native.ps1` reproduces this setup. No format changes were needed to pass the baseline. VirtualBox image-only screen/input smoke tests pass, but no Windows/WinPE recovery has been verified; the standard ADK WinPE directory was not found. Desktop TypeScript/Vite builds successfully, but that does not validate Tauri packaging, physical disk operations or WinPE.

## Remaining decisions

- **Owner: desktop UI toolkit (new, 2026-11-26).** The owner now requires a Windows-native system-utility interface (Fluent conventions, Segoe UI, native menus, toolbars and dialogs, system light/dark mode; see PRODUCT.md), not a web dashboard. The "retain Tauri + React" recommendation above predates that requirement and must be re-evaluated. Options to compare when UI work is scheduled:
  - WinUI 3 / Windows App SDK over the Rust engine (most native Fluent, but needs a C# or C++ shell and a foreign-function boundary).
  - Slint with a Fluent style, shared with the WinPE graphical wizard (one Rust UI stack, no WebView2).
  - Tauri with a native-styled front end (preserves existing work, but remains a web view).

  No UI work is approved until after the whole-disk correctness milestone.

- Owner: review and approve this written implementation design, including the proposed version-2 and read-only legacy compatibility policy.
- Builder: exact IPC/worker design, job event types, artifact storage, fixture layout and concrete test commands, within these constraints.
- Builder: document the earliest supported Windows/WinPE versions and hardware matrix after checking dependencies; do not invent compatibility claims.

No implementation or additional UI dependencies are approved by this draft alone.

## Primary technical references

- Tauri Windows prerequisites: https://v2.tauri.app/start/prerequisites/
- Microsoft WinPE capabilities: https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/winpe-intro/
- Slint rendering backends: https://docs.slint.dev/latest/docs/slint/guide/backends-and-renderers/backends_and_renderers/
- eframe rendering choices: https://docs.rs/eframe/latest/eframe/
- Microsoft WinPE driver loading: https://learn.microsoft.com/en-us/windows-hardware/manufacture/desktop/drvload-command-line-options
