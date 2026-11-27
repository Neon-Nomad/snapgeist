# WinPE testing with the restricted VirtualBox harness

The upstream MCP server is not connected. See the [pinned source assessment](../security/mcp-virtualbox-review.md).

Requirements: Windows PowerShell, installed VirtualBox 7.2, a real rescue ISO and optionally a standalone VDI holding a backup repository. No Guest Additions, SSH, WinRM, Python or MCP package is required. Use normal user privileges.

## Commands

```powershell
$session = ./scripts/vbox-rescue.ps1 -Action New `
  -RescueIsoPath C:\SnapgeistTests\rescue.iso `
  -SourceImagePath C:\SnapgeistTests\repository.vdi `
  -TargetSizeMB 32768 | ConvertFrom-Json

./scripts/vbox-rescue.ps1 -Action Start -SessionId $session.sessionId
./scripts/vbox-rescue.ps1 -Action Screenshot -SessionId $session.sessionId

# Inspect the PNG before choosing the next key. Enter make and break:
./scripts/vbox-rescue.ps1 -Action Keys -SessionId $session.sessionId -Scancodes '1c 9c'
./scripts/vbox-rescue.ps1 -Action Screenshot -SessionId $session.sessionId
./scripts/vbox-rescue.ps1 -Action Info -SessionId $session.sessionId
./scripts/vbox-rescue.ps1 -Action Stop -SessionId $session.sessionId
./scripts/vbox-rescue.ps1 -Action Unregister -SessionId $session.sessionId
```

Input disks must pass standalone VDI 1.1 checks: canonical Oracle/Sun banner, 512-byte sectors, 1 MiB blocks, no parent/extra block data, consistent geometry/map and at most 16 TiB capacity. Originals are copied using file I/O, given fresh UUIDs on the copy and never passed to VBoxManage. The rescue ISO is copied and the target VDI newly created. Only plain ISO9660 images with zero-filled reserved system areas are supported; UDF-only, hybrid/nonzero-system-area and VISO descriptor inputs are rejected. VirtualBox must report RAW optical and VDI hard-disk backends. VHDX is within the allowed image policy but not yet implemented here; reject it rather than broadening the policy to VHD/VMDK/raw devices. Network adapters, USB, clipboard, serial ports, shared folders and remote display are disabled.

PS/2 Set 1 make/break sequences: Enter `1c 9c`, Escape `01 81`, Tab `0f 8f`, Up `e0 48 e0 c8`, Down `e0 50 e0 d0`. A successful Keys result means VirtualBox accepted the input, not that the guest acted on it. Inspect a subsequent screenshot. No OCR is included; an image viewer or the assistant's image tool reads the screen.

Screenshots and SHA-256 digests are retained under `.superpowers/vbox-tests/<session-id>`. The VM uses EFI, one CPU, 4 GiB RAM and SATA. On this Hyper-V-backed host, the first two-CPU smoke test stayed at a 0x0 display; one CPU produced a readable EFI screen. This is a host observation, not a universal requirement. A missing display or timeout is a failure/incomplete observation, never successful boot.

Windows may reuse the existing VirtualBox user service even with a changed `VBOX_USER_HOME`. Generated `Snapgeist-Test-<uuid>` entries can appear in Manager. The script uses generated ownership IDs and saved/effective configuration checks, not registry isolation. Source is SATA 0:0, target is SATA 1:0 when source is present (otherwise 0:0), and optical media is SATA 2:0. The script never reuses or deletes an existing user VM. Stop works with damaged media/configuration after confirming ownership and records stopped only after observing poweroff. Unregister removes the owned powered-off registration without deleting files. There is no recursive cleanup; images and evidence remain available. Setup failures retain an atomic ownership journal and include the session ID in the error.

For a restored boot image without a rescue ISO:

```powershell
./scripts/e2e-vbox-efi-boot.ps1 -BootDiskPath C:\SnapgeistTests\restored.vdi
```

That wrapper starts the constrained VM, captures a screen after a bounded delay, powers it off and unregisters the owned test VM while retaining files. It no longer converts arbitrary input files or replaces an existing VM. A captured screen does not create a successful proof-of-boot receipt.

## Regression command

```powershell
$result = Invoke-Pester -Script scripts/virtualbox/Snapgeist.VmTest.Tests.ps1 -PassThru
if ($result.FailedCount) { exit 1 }
```

## Current evidence, 2026-11-26

- Validation suite: 34 passed after review fixes and the owner's coverage clarification, including failed-setup journaling, read-only staging, a valid VDI outside the attachment allowlist, and an existing VMDK fixture. See the [source/copy and test-coverage check](../security/source-provenance-2026-11-26.md).
- Installed VirtualBox: `7.2.22r175245`.
- Created/cloned two disposable 512 MiB VDIs, started an EFI VM, inspected its no-bootable-device screen, sent Enter scancodes and inspected the resulting firmware menu. Powered the VM off.
- After hardening, repeated the control loop with a copied VDI, new target VDI and a synthetic nonbootable optical fixture. Screenshot interaction rejected intentionally malformed owned VM XML, while Stop still observed poweroff and Unregister preserved artifacts. See the [control-test record](vbox-control-smoke-2026-11-26.json); this is explicitly not recovery proof.
- No physical disks, raw descriptors or host drives were attached. No actual WinPE rescue ISO or restored Windows system was tested.
- The harness does not implement the Rust engine, production UI, rescue ISO or text recovery program. Those product requirements remain outstanding.

Before a recovery release, boot the actual rescue ISO, identify only expected virtual disks, unlock a known repository, restore to the disposable target, and verify restored contents. Boot the restored image and inspect an actual Windows boot milestone. Save screenshots, image identities, application results and failed steps. Only observed recovery results can establish restore success.
