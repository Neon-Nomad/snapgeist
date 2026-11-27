# Snapgeist qualification record

## Whole-system recovery: PASSED (2026-11-26)

Snapgeist backed up a complete Windows 11 Pro system disk and restored it onto a blank virtual disk. The restored copy booted to a working desktop and shut down cleanly. Its data was independently verified. No boot repair or manual fix was used at any point.

| Result | Evidence |
| --- | --- |
| **154,725 files** on the restored C: drive independently hashed (SHA-256) and compared with the source | [comparison](docs/qualification/2026-11-26-win11-restore-boot/results/scriptA-c-drive-comparison.json), [results](docs/qualification/2026-11-26-win11-restore-boot/results/scriptA-backup-restore-results.json) |
| **0 missing, 0 changed, 0 extra, 0 unverified** files | same |
| Disk layout, every partition GUID, the disk GUID and the Windows boot loader identical to the source | [results](docs/qualification/2026-11-26-win11-restore-boot/results/scriptA-backup-restore-results.json) |
| Every backed-up chunk decrypted and hash-verified (4,672 chunks, 19.2 GB); the restore read back all written bytes before publishing the new disk layout | [verify logs](docs/qualification/2026-11-26-win11-restore-boot/logs/), [restore log](docs/qualification/2026-11-26-win11-restore-boot/logs/snapgeist-restore-disk.log) |
| Restored Windows 11 Pro booted on a VM it had never run on and reached a **working desktop**, with no boot repair | [desktop](docs/qualification/2026-11-26-win11-restore-boot/screenshots/attempt3-2-desktop.png) |
| Windows' own NTFS check reported **C: and the recovery volume healthy**; **no disk or filesystem errors** were logged after the restore | [events](docs/qualification/2026-11-26-win11-restore-boot/events/scriptB-attempt-3-system-events-after-restore.csv) |
| Known test files (1 MB, 50 MB, 200 MB) still matched their original hashes after three boots | [final results](docs/qualification/2026-11-26-win11-restore-boot/results/scriptB-attempt-3-PASSED-results.json) |
| Clean shutdown started from inside Windows (`shutdown.exe /s /t 0`); Windows powered the VM off itself | [command typed](docs/qualification/2026-11-26-win11-restore-boot/screenshots/attempt3-4-shutdown-command-typed.png), [boot record](docs/qualification/2026-11-26-win11-restore-boot/results/boot-attempt-3-shutdown-exe-clean.json) |

Boot and shutdown were confirmed from **Windows' own System event log on the restored disk**, read offline after the VM powered off, and not from screenshots. The log shows the start (Kernel-General 12, record 515), the shutdown.exe request (User32 1074, record 590) and the event log service stopping during shutdown (EventLog 6006, record 598). Only records written after the restore were counted.

## What did not go right (full disclosure)

The **recovery succeeded the first time**. Proving a *graceful shutdown* took three boots, because of faults in our test tooling. Snapgeist itself was not at fault, and its engine was not changed.

1. **Boot 1:** the test tool pressed VirtualBox's virtual power button after only 8 minutes, while Windows was still signing in on its new virtual hardware. Windows did not respond, and the tool **forced the VM off**. Result: FAILED.
2. **Boot 2:** Windows reached the desktop. When the power button was pressed 35 minutes later, Windows' own log recorded a move into **standby**, not a shutdown. VirtualBox presents a battery, so Windows treats the power button as "sleep". The tool **forced the VM off** again. Result: FAILED.
3. **Boot 3:** the tool waited for the desktop and typed `shutdown.exe /s /t 0` into the Run dialog, as a person would. **Windows shut down cleanly.** Result: PASSED.

Both failed attempts are preserved with their screenshots and results ([attempt 1](docs/qualification/2026-11-26-win11-restore-boot/results/scriptB-attempt-1-FAILED-results.json), [attempt 2](docs/qualification/2026-11-26-win11-restore-boot/results/scriptB-attempt-2-FAILED-results.json)). The two forced power-offs remain in Windows' event log as "unexpected shutdown" events.

An independent review also found a bug in our clean-shutdown check: it would have rejected even a perfect shutdown. That bug was fixed before the final run.

Windows also logged service-start timeouts and DCOM errors (Edge Update, Software Protection, Delivery Optimization) on the restored machine. The source machine logged the same kinds of errors before it was ever backed up (65 errors and warnings), because the test VM has no network and one virtual CPU. None of them came from the disk or the filesystem.

## Tested environment

| Item | Value |
| --- | --- |
| Operating system | Windows 11 Pro, build 26300.9457, x64 (official ISO, SHA-256 `BD4307DF…6EA650`) |
| Virtual machine | VirtualBox 7.2.22 on Windows' hypervisor platform, UEFI firmware, 1 vCPU, 6 GB RAM, no TPM, no network |
| Storage | 64 GiB virtual disk (VHD), Intel AHCI SATA controller, 512-byte sectors, GPT |
| Partitions | MSR 16 MB, EFI 100 MB (FAT32), C: 62.8 GiB NTFS, recovery 1.1 GiB NTFS |
| Capture method | Volume Shadow Copy for both NTFS volumes, raw copy for EFI and MSR |
| Repository | Snapgeist v2 format, encrypted (XChaCha20-Poly1305, Argon2id), Zstd-compressed |
| Snapgeist build | Debug (unoptimized) `snapgeist.exe`, SHA-256 `7E0E13AE57AE334BD47F130C344A39072B2AA477C1711E46B042E72EF0BAA2B8`. It was built from the engine source tagged `qualified-whole-system-2026-11-26`. That source differs from the build only by one test-only path string, which is not compiled into the executable. The build is not bit-for-bit reproducible, so the hash identifies this exact executable. |

## Limitations: not yet qualified

- **Physical hardware.** All testing used virtual disks; no physical disk was written.
- **NVMe, Intel RST/RAID, USB-attached disks**, and other controllers.
- **BitLocker-encrypted** system drives. The test system was deliberately unencrypted. Snapgeist detects BitLocker but does not yet capture it.
- **4K-native (4Kn) sector disks.** Restore refuses them by design.
- **Restoring to a larger or smaller disk.** Only same-size restore was tested.
- **Other Windows editions and versions**, dual-boot systems, and Windows 10.
- **Restoring from the WinPE rescue environment.** That is the next milestone.
- **Performance.** The figures below come from a debug build in a 1-vCPU VM. They are a baseline, not a claim.

This record proves one thing: a complete Windows 11 Pro system, in this virtual environment, can be backed up and restored by Snapgeist, and the result boots with verified data.

## Performance baseline

Backup 26 min plus verify 17 min; restore including read-back 47 min. 19.2 GB of allocated data was captured from the 64 GiB disk and stored as 8.0 GB. Full figures and context are in the [performance baseline](docs/qualification/2026-11-26-win11-restore-boot/performance-baseline.md).

## Evidence

The full, sanitized evidence is in [docs/qualification/2026-11-26-win11-restore-boot/](docs/qualification/2026-11-26-win11-restore-boot/README.md). Every file is listed in its `SHA256SUMS.txt`. The test harness that produced it is in [scripts/bootproof/](scripts/bootproof/).
