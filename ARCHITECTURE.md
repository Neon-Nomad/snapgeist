# Snapgeist Architecture

## 1. Core Design Principles

1. **Chainless Snapshots (Content-Addressed Storage)**:
   Traditional imaging tools (including Macrium Reflect) rely on full + incremental/differential *chains*. If one link is corrupted or deleted, downstream backups break.
   Snapgeist splits disks/partitions/files into fixed-or-CDC chunks (default 4 MiB for disk blocks, FastCDC for files), hashes them with **BLAKE3**, compresses with **Zstd**, and encrypts with **XChaCha20-Poly1305** (or AES-256-GCM).
   Each backup produces a self-contained **Snapshot Manifest** (`.orsnap`) referencing chunk IDs. Deleting *any* snapshot only decrements reference counts and runs garbage collection on unreferenced chunks.

2. **Windows-First Live Imaging**:
   - **VSS (Volume Shadow Copy Service)**: Captures consistent point-in-time snapshots of live NTFS/ReFS volumes while the user keeps working.
   - **Smart Sector Copy**: Reads volume allocation bitmaps (`FSCTL_GET_VOLUME_BITMAP`) so unallocated/free clusters are skipped during imaging and cloning.
   - **Partition & Boot Awareness**: Full GPT and MBR layout capture, EFI System Partition (ESP), and BCD repair hooks.

3. **Proof-of-Boot (Automated Restore Verification)**:
   - Stage 1 (Immediate): Every backup verifies chunk BLAKE3 hashes and AEAD tags after write.
   - Stage 2 (Scheduled): Spins up an isolated VM (QEMU / Hyper-V) attaching the snapshot via a read-only virtual block device / VHDX projection, boots to the OS login/health check, captures a screenshot + boot telemetry, and records a signed verification receipt in the local health log.

4. **Ransomware Defense**:
   - **Zero-trust encryption**: Master key derived via Argon2id / Windows DPAPI + recovery key.
   - **Immutable / Append-only targets**: Repository protocol separates *create snapshot* from *prune/gc* permissions so a compromised endpoint cannot delete existing snapshots.
   - **Pre-backup Anomaly Guard**: Compares entropy/rename-rate/modified-block ratio against historical baseline; pauses & alerts if bulk encryption is detected.

5. **MCP Server (`or-mcp`)**:
   - Exposes read/search/restore tools over stdio/JSON-RPC:
     - `list_snapshots`
     - `search_snapshot_files`
     - `verify_snapshot`
     - `restore_files` (with explicit user confirmation / staging directory)

---

## 2. `.orimg` Repository Layout

```
<repo-root>/
├── repo.json               # Repository metadata, cipher suite, chunker config, KDF params
├── chunks/
│   └── <ab>/<blake3-hex>   # Encrypted + compressed chunk blobs
├── snapshots/
│   └── <timestamp>-<id>.orsnap.json  # Signed manifest: disk layout, partitions, chunk list, parent hint
├── proofs/
│   └── <snapshot-id>/
│       ├── verify.json     # Integrity & Proof-of-Boot result
│       └── boot.png        # Screenshot from automated VM boot test
└── locks/
```

---

## 3. Phased Roadmap

> The milestone order set on 2026-11-26 is in [PRODUCT.md](PRODUCT.md#roadmap-owner-decision-2026-11-26): WinPE rescue, then SSD cloning, then the desktop application. Where the table below differs, PRODUCT.md takes precedence.

| Phase | Milestone | Key Deliverables |
|-------|-----------|------------------|
| **P0** | Foundation & Scaffolding | Rust workspace, versioned `.adimg` format (v2), disk/VSS layer, CLI, MCP server |
| **P0.5 (Complete)** | Whole-disk correctness and whole-system recovery qualification | Real disk geometry and identity, volume-to-partition mapping, non-destructive restore preflight; restored Windows 11 boot qualified 2026-11-26 ([QUALIFICATION.md](QUALIFICATION.md)) |
| **P1** | Local Disk & File Backup + Detect | Windows `DeviceIoControl` + VSS snapshotter, smart sector copy, Zstd+BLAKE3+AEAD chunk store, schedule service; read-only SMART/NVMe drive health and health-driven protection recommendations (v1.0 requirement) |
| **P2** | Recover & Move | Live disk-to-disk clone (including larger-to-smaller), file/folder browser & virtual drive mount (WinFsp), WinPE rescue USB builder |
| **P3** | Prove & Defend | Automated QEMU/Hyper-V Proof-of-Boot with screenshot, ransomware bulk-change detector, alerts |
| **P4** | Ecosystem & Fleet | Read-only `.mrimg` / `.vhdx` importer, NAS/S3/B2/SMB targets, Family/Small-Office fleet dashboard, MCP natural-language restore |

---

## 4. Drive health (Detect) — v1.0 requirement

A read-only `ad-disk` health module queries each physical disk through the Windows storage stack: `IOCTL_STORAGE_QUERY_PROPERTY` (storage-protocol NVMe SMART/health log, device temperature property) and ATA SMART pass-through for SATA devices. It returns a typed report in which every metric is `Available(value)` or `Unavailable(reason)`. Unavailable never maps to healthy. Device-reported thresholds drive warnings where present.

The engine combines that report with the job log and snapshot verification state into recommendations: back up now, plan replacement, offer migration, or advise specialized recovery for a severely failing drive. It never starts destructive operations or intensive scans on its own. The desktop and rescue UIs render the same engine output. See PRODUCT.md for the metric list and recommendation table.

## 5. Interface principle

The desktop UI is a Windows-native system utility (Fluent conventions, Segoe UI, menus, toolbars, dialogs, disk/partition maps with health indicators, system light/dark mode), not a web dashboard. UI code holds no backup semantics; it calls the shared engine directly.
