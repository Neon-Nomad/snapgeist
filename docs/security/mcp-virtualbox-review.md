# chryaner/mcp-virtualbox assessment

Reviewed 2026-11-26 for Snapgeist WinPE rescue automation.

## Decision and exact pins

Do not connect the upstream MCP server for these tests. We cannot confirm that it cannot attach physical disks: its media-attachment tools do not enforce the required image-only policy. This is an unsuitable permission boundary for this task, not evidence of malicious intent.

- **Primary source review, performed first:** commit [`b2cf66b18468033561ea5d7243d6cfcaedf145f3`](https://github.com/chryaner/mcp-virtualbox/commit/b2cf66b18468033561ea5d7243d6cfcaedf145f3), whose `package.json` says **1.1.0**. This is the checked-out revision that was read for the lifecycle, process invocation, screen/input, guest-control, network execution and mouse web-service behavior. A 1.1.0 release tag was not observed; a package version in source is not proof of npm publication.
- **Additional tagged-release comparison, performed second:** **v1.0.1**, peeled commit [`e821a757b8325cd110c350ad88946becf5d7c83c`](https://github.com/chryaner/mcp-virtualbox/commit/e821a757b8325cd110c350ad88946becf5d7c83c). Its package metadata and lifecycle attachment/configuration handlers were inspected, and relevant diffs to the primary revision were checked. This was a targeted comparison of the unsafe boundary, not a replacement of the primary reviewed revision or a claim of an equally broad complete-package review.
- Earlier summaries foregrounding v1.0.1 were ambiguous: the review did not switch from 1.1.0 to 1.0.1. Both exact commits were examined with the scopes above. Findings in the table below link the tagged comparison where applicable; the same unrestricted attachment boundary exists in the primary revision.
- `scripts/virtualbox/upstream-review.json` records both commits with their roles/scopes and `approvedForConnection: false`. **There is no selected or installed MCP runtime version.** The operational backend is the local VBoxManage fallback, not either upstream MCP revision.
- Fetched source without installing dependencies, building or executing the server. Upstream runtime tests, npm tarball equivalence/provenance and its dependency supply chain were not certified. Floating `npx -y mcp-virtualbox` is not approved.

## Findings

| Finding | Source evidence and consequence |
| --- | --- |
| Unrestricted media | [`lifecycle.ts`, v1.0.1](https://github.com/chryaner/mcp-virtualbox/blob/e821a757b8325cd110c350ad88946becf5d7c83c/src/tools/lifecycle.ts#L227): `vm_attach_media` accepts `medium: z.string()` and passes it directly to `storageattach --medium`. No local-file, binary-format, parent-chain or extension restriction. A raw-disk VMDK or registered raw medium can be supplied, subject to host permissions. No physical attachment was performed to demonstrate this. |
| No test VM ownership boundary | Lifecycle handlers accept arbitrary VM names/UUIDs. There is no generated-session allowlist or pre-boot attachment audit. Delete defaults to deleting VM files. Restricting usage to screenshot/key tools alone would still not prove that an existing VM has safe storage. |
| Arbitrary configuration and host integration | `vm_modify` forwards arbitrary `modifyvm` arguments. Shared folders default to writable; new VMs use NAT. These capabilities exceed offline rescue testing needs. |
| Useful screen/input control | [`display.ts`](https://github.com/chryaner/mcp-virtualbox/blob/e821a757b8325cd110c350ad88946becf5d7c83c/src/tools/display.ts) returns PNGs from `screenshotpng`. [`input.ts`](https://github.com/chryaner/mcp-virtualbox/blob/e821a757b8325cd110c350ad88946becf5d7c83c/src/tools/input.ts) sends PS/2 scancodes. These operations do not require Guest Additions and are retained in our fallback. |
| Unnecessary remote execution | Guest execution/copy, SSH and WinRM tools are registered with the screen tools. [`network-exec.ts`](https://github.com/chryaner/mcp-virtualbox/blob/e821a757b8325cd110c350ad88946becf5d7c83c/src/tools/network-exec.ts) accepts caller-selected hosts, accepts every SSH host key and uses Basic authentication over HTTP for WinRM. WinPE text recovery does not require these capabilities. |
| Shell handling is better than string execution | [`vbox.ts`](https://github.com/chryaner/mcp-virtualbox/blob/e821a757b8325cd110c350ad88946becf5d7c83c/src/vbox.ts) uses `execFile`, avoiding shell-string interpretation. This does not restrict which media VirtualBox can attach. Full-argument debug logs can expose guest credentials. |
| Current source retains the disk issue | Diffing lifecycle code between v1.0.1 and b2cf66b shows Guest Additions ISO handling changes, not a storage policy. The newer mouse web service binds loopback and creates authentication credentials; it does not constrain the disk tools. |

Oracle documents [raw host disk access through VMDK descriptors](https://docs.oracle.com/en/virtualization/virtualbox/7.2/user/AdvancedTopics.html). Absence of a dedicated physical-disk tool is therefore insufficient. A filename ending in `.vdi` also needs content validation.

## Fallback implementation

Use `scripts/vbox-rescue.ps1`: New, Start, Screenshot, Keys, Stop, Info and Unregister only. Unregister operates on a confirmed powered-off owned test UUID and never deletes its files. There is no arbitrary VBoxManage argument passthrough, supplied VM name, medium UUID input, guest command tool, USB control or shared-folder command.

Each session has a generated UUID and files under `.superpowers/vbox-tests/<uuid>`. Ownership is atomically journaled before staging/registration; failed setup retains its ID, state and error. Source VDIs are copied using file I/O, given new UUIDs on the owned copy, and validated before VirtualBox sees that copy. VirtualBox never interprets or attaches the original source. Targets are newly created. ISOs are copied as optical media. Reject device namespaces, UNC/mapped-network drives, alternate streams, reparse points, forged VDI banners, invalid geometry/allocation maps, differencing types and parent UUIDs. Plain optical images require ISO9660 descriptors and a zero-filled reserved system area; VISO, hybrid/nonzero-system-area and UDF-only inputs are rejected. Require the VDI disk backend and RAW optical backend. Saved XML and effective VM settings must match exact image paths and source/target/optical slots before startup or input. Network adapters, USB, serial ports, clipboard, drag and drop and remote display are disabled; shared folders, extra storage and snapshots are refused.

Shutdown deliberately checks ownership without requiring readable/valid disk contents or a complete safe storage configuration, so corrupted media cannot prevent stopping an already-running owned VM. A stopped result requires an observed `poweroff` state. Cleanup unregisters only that stopped owned VM and preserves evidence.

Only the validated subset of standalone VDI 1.1 hard disks is supported: canonical Oracle/Sun banner, 512-byte sectors, 1 MiB blocks, no extra block bytes, consistent map/bounds and at most 16 TiB virtual capacity. This is a subset of the owner's VDI/VHDX policy. VHDX is not implemented in this harness; do not substitute VHD, VMDK, iSCSI or physical disks. The locally installed VirtualBox lists a VHDX backend, but its presence is not proof of writable rescue-target support.

**Windows service limitation:** with Manager open, changing `VBOX_USER_HOME` still reused the current user's service/registry in the smoke test. The harness does not rely on that variable or claim registry isolation. Generated test VMs can appear in Manager; the script restricts actions to its own UUID, saved configuration and effective settings. It does not replace or delete user VMs.

This is a constrained automation wrapper, not an OS security sandbox. It cannot stop a malicious same-user process from editing scripts/configuration or racing validation, and does not protect against a VirtualBox vulnerability or administrator bypass. Use normal user privileges. Keep production host devices outside the VM configuration.

## Evidence and limits

The validation suite covers image signatures, parent references, physical/UNC/stream paths, directory junctions, external XML entities, VM identity, extra devices, host integration, effective settings and scancode validation.

A real blank-VDI EFI test established screenshot capture, image inspection and scancode input: the first screenshot showed no bootable device, Enter was sent, and a later screenshot showed the firmware menu. The VM was then powered off. Screenshot results always report `bootVerified: false`.

This establishes the control loop, not a successful WinPE boot or Windows restore. No rescue ISO was supplied to this test. The recovery program, rescue image and restored-system boot evidence remain required. See [testing instructions](../testing/winpe-virtualbox.md).
