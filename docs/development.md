# Development notes

Snapgeist is not released yet. Everything here is for building and testing from source, on disks you don't mind losing.

## Building the native CLI

Use the toolchain in [native build instructions](testing/native-build.md):

```powershell
cargo +stable-x86_64-pc-windows-gnu build -p ad-cli --target x86_64-pc-windows-gnu
```

The executable is `target/x86_64-pc-windows-gnu/debug/snapgeist.exe`. An older `target/debug/snapgeist.exe` may be stale.

```powershell
snapgeist --help
snapgeist init --repo ./backup.adimg --encrypted
snapgeist backup --repo ./backup.adimg --source ./example.txt
snapgeist list --repo ./backup.adimg
```

Set `SNAPGEIST_PASSPHRASE` before using an encrypted repository.

The CLI also provides these commands; use each command's `--help` for its arguments:
- `backup-volume`
- `backup-disk --disk N`
- `list-bundles`
- `restore-volume`
- `restore-disk`
- `disk-info --disk N` (read-only)

Disk commands need Windows and administrator rights.

Whole-disk backup uses the disk's real capacity and maps every partition to its own volume. Restore checks the destination's real capacity and identity before writing, and refuses undersized, 4Kn, OS and repository disks.

The elevated virtual-disk acceptance test is `scripts/e2e-whole-disk-vhdx.ps1`. Whole-system qualification evidence and limits are in [QUALIFICATION.md](../QUALIFICATION.md).

## Desktop interface (prototype)

From `apps/desktop`, run `npm ci` and `npm run dev` to open the React interface. Its native engine integration is pending. The current interface still expects the historical HTTP service, and it is not ready to protect a PC.

## Historical Node prototype

Rust is the only production engine, for both the desktop and the WinPE rescue environment.

`apps/server` is a frozen Node prototype, kept as a reference only. It is not a supported protection service, and its backup format is incompatible with the Rust format. Do not use it for new backups.
- **Its tests:** five Node file-backup tests pass. They cover restoring a later snapshot after deletion, a simulated interruption, corruption, a wrong passphrase, and anomaly detection.
- **Its encryption:** the legacy demo encryption default it shares is unsuitable for private backups.

`SNAPGEIST_REPO` selects the server or MCP repository. The legacy variables `ANCHORDISK_REPO` (server), `OPENREFLECT_REPO` (MCP) and `ANCHORDISK_PASSPHRASE` (CLI) still work as fallbacks.

## Provenance and assessments

- [Working-copy and source-content check](security/source-provenance-2026-11-26.md)
- [Readiness assessment](readiness-assessment.md)
- [Shared-engine design draft](superpowers/specs/2026-11-26-shared-engine-design.md)
