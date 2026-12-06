<a id="readme-top"></a>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/brand/readme/banner-dark@2x.png">
  <source media="(prefers-color-scheme: light)" srcset="assets/brand/readme/banner-light@2x.png">
  <img src="assets/brand/readme/banner-light@2x.png" width="1280" alt="The Chain-Breaker ghost trailing a broken chain and ball, beside the words Snapgeist Backup and Free forever. No ball and chain included.">
</picture>

# Snapgeist Backup

**Windows backup shouldn't be scary. Neither should the price.**

[![License: Apache-2.0 OR MIT](https://img.shields.io/badge/license-Apache--2.0%20OR%20MIT-0A6B96?labelColor=0A1630)](#license)
[![Platform: Windows](https://img.shields.io/badge/platform-Windows-0A6B96?labelColor=0A1630)](#status)
[![Engine: Rust](https://img.shields.io/badge/engine-Rust-0A6B96?labelColor=0A1630)](crates)
[![Status: pre-release](https://img.shields.io/badge/status-pre--release-8A4B00?labelColor=0A1630)](#status)

> [!WARNING]
> **Not ready for download yet.** There is no release to install. Snapgeist is still being built and tested, and you should not trust it with data you care about until the first release is published here.

Snapgeist is free, open-source disk imaging and disaster recovery for Windows PCs. It images the whole disk, and if Windows stops working, it puts the whole system back the way it was.

It's built for people who used to get this from Macrium Reflect, AOMEI Backupper or EaseUS Todo Backup and found the free edition discontinued, cut back, or pushing an upgrade. Snapgeist has no paid edition to push you toward. Free forever. No ball and chain included.

The name is snapshot plus poltergeist (say "snap-guyst"): a ghost that copies your disk while you keep working.

## What it does

Everything in this list is in the code today. Only the item marked *qualified* has passed a full end-to-end test.

- **Whole-disk imaging.** It backs up every partition on the disk, using Windows Volume Shadow Copy so the PC can stay in use.
- **Encrypted backups.** Repositories are encrypted with XChaCha20-Poly1305, with a key derived from your passphrase by Argon2id. They are deduplicated and compressed with Zstd and checksummed with BLAKE3.
- **Bare-metal restore**, *qualified in a virtual machine*. A Windows 11 Pro disk was backed up, restored onto a blank disk, booted to a working desktop and shut down cleanly, and all 154,725 files were checked independently. [QUALIFICATION.md](QUALIFICATION.md) has the evidence and lists what was not tested.
- **Restore refuses unsafe targets.** Before writing, it checks the destination's real size and identity. It won't restore onto a disk that is too small, uses 4K-native sectors, holds the running Windows, or holds your backups.

## Status

| Piece | Where it stands |
|---|---|
| Backup and restore engine (Rust) | Working; whole-system restore qualified in a VM |
| Rescue USB (WinPE) | In qualification testing now |
| Desktop app | Not started on the native engine yet |
| Physical hardware, NVMe/RST, BitLocker, 4Kn disks | Not qualified yet |

Planned after the first release: SSD cloning and migration, then the Windows desktop app.

## For developers

You can build the command-line tool from source today. It is for testing on disks you don't mind losing.

```powershell
cargo +stable-x86_64-pc-windows-gnu build -p ad-cli --target x86_64-pc-windows-gnu
```

See [docs/development.md](docs/development.md) for the toolchain, the CLI commands and notes on the older prototype code in this repository.

## License

Dual-licensed under [Apache-2.0](LICENSE-APACHE) or [MIT](LICENSE-MIT), at your option.

<p align="right"><a href="#readme-top">back to top</a></p>
