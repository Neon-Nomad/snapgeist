# Snapgeist home-user readiness assessment

Assessment date: 2026-11-26. This records inspected code and local verification, not a release certification or an approved implementation design.

## Product requirements supplied by the owner

Serve everyday Windows home users first, technicians second, and managed businesses last, if ever. Make the normal setup "Protect this PC → choose an external drive → schedule enabled." Keep advanced settings out of the default flow.

The required product includes demonstrable restore and boot results with screenshots, an open documented format and credible permanent free access, independent snapshots, home-user SSD cloning, and rescue USB support including NVMe and Intel RST drivers. Reliability and restore tests are release gates. A polished file backup interface alone does not satisfy this scope.

Additional mandatory requirements from the owner: automatic all-chunk hash verification with optional VM boot testing; host storage-driver inclusion and a real system-disk visibility self-check; full-GPT cloning with target boot repair and an old-drive-disconnection instruction; bounded VSS timeouts, writerless retry, plain-language errors and offline rescue backup; label/capacity display with stable rescue disk identity rather than drive letters; and offline restore without any account or license requirement. Implementation and acceptance evidence are still outstanding; the shared-engine design specifies the tests required for these behaviors.

## Current evidence and gaps

| Area | Evidence in the current project | Required evidence still missing |
| --- | --- | --- |
| Desktop integration | React uses HTTP on port 4190. The Node service handles file backup. Tauri's native command uses `MockDiskProvider`. | Desktop invokes real native disk discovery, backup, restore and job status. |
| Repository format | Node uses SHA-256, deflate, scrypt and AES-GCM. Rust uses BLAKE3, Zstd, Argon2id and XChaCha20-Poly1305. They have different manifest structures. | An authoritative format specification, compatibility policy, independent recovery instructions and cross-version fixtures. |
| Windows imaging | Rust implements VSS creation, allocation bitmap reads, volume backup, GPT capture and whole-disk bundle restore. | Executed native tests and representative Windows system restore results. Code existence does not establish recovery reliability. |
| Whole-disk correctness | Updated 2026-11-26: real geometry/identity from IOCTLs; exact volume-extent mapping with one verified shadow per volume; explicit ESP/MSR/recovery/BitLocker/4Kn handling; destination capacity and identity checked before any write. File-backed acceptance tests pass; host metadata queries verified read-only; **elevated VHDX acceptance PASS 2026-11-26** (byte-exact before OS action, validated Windows ESP changes after). **Whole-system restore-and-boot qualification PASSED 2026-11-26**: Windows 11 Pro restored onto a blank disk, booted to desktop, clean shutdown, 154,725 files verified ([QUALIFICATION.md](../QUALIFICATION.md)). See [whole-disk milestone](superpowers/plans/2026-11-26-whole-disk-correctness.md). | Physical hardware and NVMe/RST controllers; 4Kn support (needs a new format version); BitLocker capture; restore to a different-size disk. |
| Restore proof | Both prototype `runProofOfBoot` and native `run_proof_of_boot` return success and fixed durations after integrity verification without starting a VM. A new restricted VBoxManage harness has exercised real screenshot/keyboard control against blank VDI images and records no boot success. | Bind actual guest boot evidence to restored backups; integrate it into the native engine with honest timeout/failure reporting. Control-loop smoke tests are not restore verification. The 2026-11-26 qualification harness (`scripts/bootproof/`) booted a restored Windows disk and verified it from its own event log; that is test tooling, not the product feature. |
| Encryption setup | Node has a hardcoded demo passphrase; server does not offer passphrase setup. MCP opens a repository using a hardcoded key. | Real create/unlock flows, recovery guidance and removal of demo keys from normal protection paths. Existing repositories must not be silently made unreadable. |
| Scheduling | Server stores schedule state only in memory and always backs up `sample-data`; the UI's daily choice says 2 AM but the server uses an interval. | Persisted selected source, destination and schedule; restart and missed-run behavior; recorded errors and retention results. |
| Snapshot independence | Node's older-snapshot deletion test restores later snapshots successfully. Rust garbage collection traverses snapshot manifests; whole-disk bundles live separately under `disks/`. | Bundle-aware retention and dependency rules that prevent deleting component snapshots needed by retained disk backups; concurrency and interruption tests. |
| Restore safety and scale | Node stages all selected file data in memory and writes to joined manifest paths. Rust restores chunks while writing the target. | Bounded memory use, validated paths and manifests, preflight checks, destination identity/capacity checks and tested failure behavior before destructive writes. |
| SSD migration | Native restore reproduces captured GPT and partition offsets. Desktop's clone button switches modes. | A working cloning flow, target selection and erasure confirmation, capacity checks, boot repair, and tested resizing behavior. |
| Rescue media | No rescue-media builder was found among project sources. Existing scripts exercise virtual disks and VirtualBox. | Built and boot-tested recovery media with repository unlock, native restore, storage driver loading and NVMe/RST hardware evidence. |
| Licensing | MIT license file exists. README and Cargo metadata claim Apache-2.0 OR MIT, but no Apache license file was found. | Reconciled license distribution and accurate statements about format openness and long-term recovery. |

## Local verification

- `node --test test/engine.test.js` in `apps/server`: 5 passed, 0 failed. Covers later-snapshot restore after deletion, a simulated thrown interruption, one-byte corruption, wrong passphrase and entropy/header anomaly checks. Does not exercise a real process kill, power loss, native imaging, a system restore or a VM boot.
- `npm run build` in `apps/desktop`: TypeScript and Vite production build passed.
- Cargo metadata confirms binaries named `snapgeist` and `snapgeist-mcp`.
- Server JavaScript syntax checks and PowerShell parser checks for the three existing scripts passed.
- Rust workspace tests could not compile. Follow-up inspection found the GNU toolchain's bundled `dlltool.exe` and linker under `lib/rustlib/x86_64-pc-windows-gnu/bin/self-contained`; adding that directory to the process PATH advances discovery but import-library generation still fails with `CreateProcess`. The bundled `GCC-WARNING.txt` explicitly says this GCC is only a linker and cannot compile C files, while the workspace depends on native C compilation. A complete GNU build toolchain or MSVC Build Tools is needed; the MSVC attempt could not find `link.exe`. Native test results remain unverified.
- **Subsequent native baseline:** a digest-checked portable w64devkit C compiler plus Rust's matching bundled linker resolves the build setup. The unchanged Rust workspace now passes **8 tests, 0 failures**. See [native build instructions](testing/native-build.md). The earlier build failure above records the historical finding, not the current state. Native end-to-end recovery remains unverified.
- VirtualBox is present at `C:/Program Files/Oracle/VirtualBox/VBoxManage.exe`. The standard Windows ADK WinPE directory was not present during follow-up inspection. Presence of VirtualBox alone does not prove VM boot or restore behavior.
- Native imaging, physical disk writes, rescue-media generation and VM boot tests were not executed during this assessment.

## Rename completed in source

App branding, desktop package metadata, installer metadata, CLI/MCP binary names and documentation now use Snapgeist. Existing backup serialization and encryption defaults are preserved. New `SNAPGEIST_REPO` and `SNAPGEIST_PASSPHRASE` configuration names have legacy fallbacks. Disk test scripts now resolve the project from their own location rather than a previous machine-specific workspace path.

## Subsequent owner decisions

The owner selected the shared Rust engine for desktop and WinPE rescue, froze Node as reference only, and required exactly one production format implementation in Rust. Enforced format versioning must precede additional features. Desktop uses Tauri; WinPE begins with guided text recovery, followed by a Slint evaluation. See the shared-engine design draft for proposed implementation details; these decisions do not by themselves approve that draft.
