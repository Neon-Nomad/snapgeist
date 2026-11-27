# Snapgeist Backup

**Free backup and recovery for Windows.**

An open-source, chainless, self-verifying disk imaging, cloning and backup suite.

> Free and open source (Apache-2.0 / MIT), with no subscription, ever.

Snapgeist (pronounced "snap-guyst") takes its name from snapshots and poltergeist: a ghost that captures your data while you keep working.

## Development

This directory is the canonical working copy; an earlier prototype copy elsewhere is a separate legacy copy. See the [working-copy/source-content check](docs/security/source-provenance-2026-11-26.md) for the evidence and Git-history limitations.

Rust is the sole production engine direction for the desktop and WinPE rescue environment. `apps/server` is a frozen historical Node prototype, not a supported protection service. Its format is incompatible with the Rust format; do not use it for new backups.

From `apps/desktop`, run `npm ci` and `npm run dev` to open the React interface. Its native engine integration is pending; the current interface still expects the historical HTTP service and is not ready to protect a PC.

Build the native CLI with the toolchain in [native build instructions](docs/testing/native-build.md) (`cargo +stable-x86_64-pc-windows-gnu build -p ad-cli --target x86_64-pc-windows-gnu`). The executable is `target/x86_64-pc-windows-gnu/debug/snapgeist.exe`; an older `target/debug/snapgeist.exe` may be stale:

```powershell
snapgeist --help
snapgeist init --repo ./backup.adimg --encrypted
snapgeist backup --repo ./backup.adimg --source ./example.txt
snapgeist list --repo ./backup.adimg
```

Set `SNAPGEIST_PASSPHRASE` before using an encrypted native repository. The native CLI also provides `backup-volume`, `backup-disk --disk N`, `list-bundles`, `restore-volume`, `restore-disk` and the read-only `disk-info --disk N`; use each command's `--help` for its arguments. Whole-disk backup uses the disk's real capacity and maps every partition to its own volume; restore checks the destination's real capacity and identity before writing and refuses undersized, 4Kn, OS and repository disks. The elevated virtual-disk acceptance test is `scripts/e2e-whole-disk-vhdx.ps1`. Whole-system recovery is qualified in a virtual machine: a Windows 11 Pro disk was backed up, restored onto a blank disk, booted to a working desktop and shut down cleanly, and all 154,725 files were independently verified. See [QUALIFICATION.md](QUALIFICATION.md) for the evidence and the limits of what was tested. Native disk commands require Windows and appropriate privileges. Native recovery is still under development and needs end-to-end validation before use with important data.

`SNAPGEIST_REPO` selects the server or MCP repository. The legacy `ANCHORDISK_REPO` (server), `OPENREFLECT_REPO` (MCP), and `ANCHORDISK_PASSPHRASE` (CLI) variables remain fallback options. Backup formats and the Node engine's legacy demo encryption default are unchanged by the rename. That shared demo default is unsuitable for private backups.

## Current Status & Honesty Note

- **Historical prototype evidence**: Five Node file backup tests pass, covering later-snapshot restore after deletion, a simulated interruption, corruption, wrong passphrase and anomaly detection. This service is frozen as reference only.
- **Native code present**: Rust repository storage using BLAKE3, Zstd, Argon2id and XChaCha20-Poly1305; Windows VSS allocation-aware volume backup; GPT and whole-disk backup/restore. These are implementation foundations, not verified release guarantees.
- **Qualified (2026-11-26)**: Whole-system backup and restore of Windows 11 Pro in a VirtualBox VM (SATA, 512-byte sectors, GPT, no BitLocker), with boot to desktop, clean shutdown and independent file verification. Physical hardware, NVMe/RST, BitLocker and 4Kn are not yet qualified. See [QUALIFICATION.md](QUALIFICATION.md).
- **Next milestone**: The WinPE rescue environment, so a PC that will not start can be recovered. Then SSD cloning and migration, followed by the Windows-native desktop application.
- **Evidence and gaps**: See [readiness assessment](docs/readiness-assessment.md) and the [shared-engine design draft](docs/superpowers/specs/2026-11-26-shared-engine-design.md). Neither the desktop nor rescue workflow is release-ready.

## License

Licensed under either [Apache License, Version 2.0](LICENSE-APACHE) or [MIT License](LICENSE-MIT) at your option.
