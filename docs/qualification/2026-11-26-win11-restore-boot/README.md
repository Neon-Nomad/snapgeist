# Evidence: Windows 11 whole-system restore and boot, 2026-11-26

The summary is in [QUALIFICATION.md](../../../QUALIFICATION.md). This folder holds the sanitized evidence behind it. It is a record: files here are never edited after publication, and corrections go in a new dated note. `SHA256SUMS.txt` lists the SHA-256 of every file in the folder.

## Sequence

| Step | Tool (in [scripts/bootproof/](../../../scripts/bootproof/)) | Elevated | Outcome |
| --- | --- | --- | --- |
| 0. Build the source Windows 11 Pro disk (DISM apply + bcdboot), first boot and sign-in, preserve a clean baseline | `build-windows-source-disk-elevated.ps1`, `new-windows-source-vm.ps1` | partly | PASSED |
| A. Write test files; hash every file on C:; back up the whole disk with Snapgeist; verify every chunk; detach the source; restore onto a new blank disk; compare layout, GUIDs, boot loader and all 154,725 files | `backup-restore-windows-elevated.ps1` | yes | PASSED |
| Boot 1 of the restored disk (VirtualBox power button after 8 min) | `boot-restored-windows.ps1` | no | Windows started; **forced off** |
| B, attempt 1 | `verify-booted-windows-elevated.ps1` | yes | **FAILED**: no clean shutdown |
| Boot 2 (power button after 45 min) | `boot-restored-windows.ps1 -NewAttempt` | no | desktop reached; button meant standby; **forced off** |
| B, attempt 2 | `verify-booted-windows-elevated.ps1` | yes | **FAILED**: no clean shutdown |
| Boot 3 (wait for desktop, then type `shutdown.exe /s /t 0`) | `boot-restored-windows.ps1 -NewAttempt -ShutdownMethod GuestCommand` | no | **clean power-off by Windows** |
| B, attempt 3 | `verify-booted-windows-elevated.ps1` | yes | **PASSED** |

The backup and restore ran once. All three boots used the same restored disk. Every prerequisite test suite passed before each elevated step; see the `prerequisite-tests` logs.

## Why the shutdown attempts failed

- **Attempt 1:** Windows was still completing sign-in on its new virtual hardware 8 minutes after power-on (screenshots `attempt1-*`). The source VM's first start took 57 minutes on this host.
- **Attempt 2:** at the button press (23:32:13 guest time), Windows logged `Kernel-Power 566 "The system session has transitioned from 1 to 3"`, then `3 to 4` five minutes later. Those are standby states, and no shutdown began. VirtualBox exposes a battery (`Kernel-Power 521 "Active battery count change"`), and on such systems Windows' power button defaults to sleep. The VM log shows the guest idle and responsive when it was forced off.
- **Check bug found in review:** Windows writes Kernel-General 13 and Kernel-Power 109 into the System log only during the *next* boot. An offline check made after a clean shutdown would never see them. The check now also accepts `EventLog 6006`, which Windows writes live during shutdown. It requires that event to follow the last start, with no later restart of the event-log service. The check was replayed on the real logs before use. The new requirement (the last session must end cleanly, and the VM must not be forced off) is stricter than the original rule.
- **Late records from the source:** the six records numbered just above the restore-time baseline (333–338) are the source session's own deferred shutdown records and the restored boot's EventLog start records. They are reported separately and never counted as restored-boot evidence.

## Contents

| Folder | What | Sanitizing |
| --- | --- | --- |
| `results/` | JSON results of every script run, the C: comparison, partition tables (source, restored), boot records for all three attempts, test-file hashes (`proof-data.json`) | Local paths replaced with `<repo>`, `<downloads>`, `<sandbox>` |
| `logs/` | Snapgeist command output (disk-info, init, backup-disk, list-bundles, verify ×4, restore-disk), harness step logs, prerequisite test logs | same |
| `events/` | System events written after the restore, exported by script B for each attempt (CSV) | Raw `.evtx` not published; CSV has no machine-name column |
| `screenshots/` | 10 screenshots selected from the 253 taken during the three boots; each was viewed before inclusion | Show only the test account "Snapgeist Test", default Windows imagery and the clock |
| `performance-baseline.md` | Capacity vs. data processed, timings, throughput, limiting conditions | none needed |

### Kept private, not published

These files are kept outside the repository and listed with their SHA-256 in `results/private-evidence-hashes.json` and below. They can be produced for an audit.

- **Per-file manifests of C:** source and restored, 154,725 lines each. They list every path on the test VM, including per-machine key file names.
- **Raw EFI partition images.**
- **Raw `System.evtx` files**, which contain free text that cannot be reliably sanitized.
- **The full sets of screenshots and VirtualBox logs.** The VirtualBox logs describe the host computer.
- **The virtual disks**, as they stand after the tests:
  - `source.vhd`: SHA-256 `4473E61803E7211249F0F3FB5561ADA77C8C9E0702D220805FCD99B676128893`
  - `restored.vhd`, after its three boots: SHA-256 `02BB05C808855970C4D90BA9FB2A56CC55235D9C61551F5032257DC602286454`
- **The clean Windows baseline image:** `win11-26300.9457-clean.vhd`, SHA-256 `2AF33A0A56CF72AACF0415BEDA5CB626F2A1CE36F7C27EA38FE9E4F640DDF18F`

### What was removed or replaced

- The developer's Windows user name, in every local path.
- The host computer's name.
- The test VM's throwaway password. The harness source necessarily still contains it.
- Windows account security identifiers (none were found in the published files).

Kept on purpose:

- **Disk, partition and volume GUIDs.** They belong only to the disposable test disk and are what proves the restore matched.
- **The test VM's lab computer name, `SNAPGEIST-SRC`.**

The published folder was searched for the user name, email addresses, the password, the host name and account security identifiers before publication, with no matches.
