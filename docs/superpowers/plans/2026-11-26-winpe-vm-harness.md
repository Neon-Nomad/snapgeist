# WinPE VM Harness Implementation Plan

> **For agentic workers:** Use superpowers:executing-plans and superpowers:test-driven-development to implement task by task.

**Goal:** Evaluate a pinned chryaner/mcp-virtualbox revision and implement the user's authorized VBoxManage fallback when its tools cannot enforce image-only storage.

**Architecture:** Review upstream source without installing or starting it. Use generated ownership UUIDs and exact configuration allowlists for disposable test sessions. A local PowerShell module validates paths, standalone VDI structures, optical media and saved/effective VM configuration; a constrained action script operates only its owned VM. Windows reuse of an existing VBoxSVC was observed, so a separate registry is not claimed or relied on.

**Tech stack:** Windows PowerShell 5.1, Pester 3, installed VirtualBox 7.2.22.

**Spec:** User directive: review code first, pin a version, prohibit physical disks, allow VDI/VHDX image files only, and fall back to screenshotpng/keyboardputscancode. Shared-engine design remains authoritative for production scope; this harness does not implement a backup format.

## Global constraints

- No upstream MCP installation, launch or connection if disk restrictions cannot be established.
- No raw disks, raw VMDK descriptors, medium UUID inputs, host optical drives, USB passthrough, shared folders or network devices.
- Hard disks attached by the harness are standalone VDI files. This is a supported subset of the permitted VDI/VHDX policy; writable VHDX support is not assumed. Rescue media is a copied regular ISO file.
- Sources are copied by file I/O, with fresh identity fields on the owned copy before VBoxManage sees them. Generated VMs use owned UUIDs and fixed storage slots. Never delete or reuse existing user VMs. `VBOX_USER_HOME` does not provide isolation with an existing Windows service.
- Screenshots are observations, not automatic proof of successful recovery. Guest Additions, SSH and WinRM are not prerequisites.
- This workspace is not a Git repository; work in place and record progress here. Do not initialize Git or claim commits.

## Review focus

1. A VMDK renamed `.vdi` must fail content validation.
2. Differencing images and nonzero parent references must not pull in external storage.
3. Device paths, UNC paths, alternate streams and reparse points must fail before VBoxManage sees them.
4. VM configuration changes, extra storage or host integration must fail before startup or input.
5. Invalid scancodes and foreign session IDs must fail without VM mutation.

## Task 1: Validation boundary

Files: create `scripts/virtualbox/Snapgeist.VmTest.psm1` and `scripts/virtualbox/Snapgeist.VmTest.Tests.ps1`.

Interfaces: `Resolve-SnapgeistLocalFile -Path -Extension`; `Assert-SnapgeistVdi -Path`; `Assert-SnapgeistVmConfig -XmlPath -ExpectedUuid -DiskPaths -IsoPath`; `ConvertTo-SnapgeistScancode -Bytes`.

- [x] Write Pester regressions for the five review-focus conditions and positive regular standalone VDI/config/key cases.
- [x] Run the tests and observe missing validation behavior.
- [x] Implement fail-closed local-file/header/XML/scancode checks.
- [x] Re-run tests and require no failures.

## Task 2: Disposable VM action script

Files: create `scripts/vbox-rescue.ps1`; modify `scripts/e2e-vbox-efi-boot.ps1` to use the constrained harness rather than arbitrary disk attachment and VM replacement.

Interfaces: `vbox-rescue.ps1 -Action New|Start|Screenshot|Keys|Stop|Info|Unregister -SessionId <guid>`; New also accepts `-RescueIsoPath`, optional `-SourceImagePath` and `-TargetSizeMB`. New can omit ISO for a disk boot test, but must have at least an ISO or source image. Generated target is always a standalone VDI.

- [x] Add script validation tests: reject foreign/invalid sessions and source media before any VM creation.
- [x] Implement fixed commands, generated UUID ownership, staged image copies, disabled host integration, repeat saved/effective validation and PNG/scancode evidence.
- [x] Run Pester tests and a real disposable blank-VDI EFI smoke test using only newly generated files; inspect screen, deliver harmless key input, stop it and confirm no user VM changes.
- [x] Do not claim WinPE recovery without a real rescue ISO and recovery flow.

## Task 3: Audit record and instructions

Files: `docs/security/mcp-virtualbox-review.md`, `scripts/virtualbox/upstream-review.json`, `docs/testing/winpe-virtualbox.md`.

- [x] Record exact tag/commit, source citations, reviewed paths and rejection rationale; pin approved=false so the record cannot be mistaken for installation permission.
- [x] Document commands, constraints, VHDX limitation and unverified WinPE/system recovery.
- [x] Perform code review and final verification; record results and remaining product work.

## Progress

- Source review: tag v1.0.1 resolves to e821a757b8325cd110c350ad88946becf5d7c83c. Current 1.1.0 source at b2cf66b18468033561ea5d7243d6cfcaedf145f3 has the same unrestricted media-attachment boundary. Neither revision is approved for connection.

- Task 1: complete. Red/green validation tests cover local media, headers/maps, paths, XML and effective settings.
- Task 2: complete. Live image-only EFI control loop observed; ownership-only shutdown succeeded with damaged saved XML; test VMs unregistered with all files retained. User registry matches the original baseline.
- Task 3: complete. Pinned source review records upstream as not approved. Independent code review findings were fixed; final Pester verification: 32 passed, 0 failed. Artifact digests match retained screenshots.
- Real WinPE recovery, the clickable desktop mockup, Rust format versioning, native desktop integration and all broader home-user release gates remain outstanding. The six additional recovery requirements are recorded in PRODUCT.md and the shared-engine design. This testing milestone does not complete the product goal.
