# Rust Format Versions Implementation Plan

> **For agentic workers:** Use superpowers:executing-plans and superpowers:test-driven-development, implementing inline and reviewing the complete change afterward.

**Goal:** Enforce one Rust format contract across repositories, snapshots and disk bundles, preserving read-only recovery of valid version-1 Rust backups.

**Architecture:** `ad-format` owns all persistent repository/disk-record types and codecs. Validate headers before interpreting payloads or deriving keys. Engine restore preflights metadata and chunk contents before opening a destination.

**Tech stack:** Existing Rust workspace, Serde JSON, BLAKE3, Zstd, Argon2id and XChaCha20-Poly1305; no new runtime dependencies.

**Spec:** `docs/superpowers/specs/2026-11-26-shared-engine-design.md`, format-version milestone; public encoding contract in `docs/format/repository-format.md`.

## Global constraints

- New writes: `format_id: "snapgeist.adimg"`, `format_version: 2`; manifests and bundles explicitly carry version 2.
- Legacy Rust v1 is read-only; never silently migrate it. Reject Node repositories, unsupported versions and unsupported algorithms.
- Version checks precede key derivation and source/target device operations. Existing repositories and destination sentinels survive rejected operations.
- Production format implementation is Rust only. Do not change the frozen Node reference.
- Work only in canonical Downloads workspace. This is not a Git checkout, so no worktree or commits are available.
- The local job log and remaining home-user release requirements remain required subsequent engine work; this milestone does not complete the app.

## Review focus

1. A repository header changed after opening must not bypass checks on an existing handle.
2. Missing version fields are permitted only in records of a validated legacy repository.
3. A malformed later record must block deletion before any earlier snapshot is removed.
4. A direct typed bundle passed to the engine must not bypass header/layout checks.
5. Bad chunks, mappings and unsupported versions must fail before destination truncation or device access.

## Task 1: Capture compatibility fixtures and govern repository access

Files: `crates/ad-format/tests/fixtures/`, `crates/ad-format/tests/versioning.rs`, `crates/ad-format/src/version.rs`, `crates/ad-format/src/lib.rs`, `docs/format/repository-format.md`.

Interfaces: constants `FORMAT_ID`, `CURRENT_FORMAT_VERSION`; `Repository::ensure_writable() -> Result<()>`; repository open/init/chunk APIs retain existing signatures.

- [x] Capture raw-key and passphrase fixtures using the unchanged old Rust CLI before implementation. Record public test credentials and source hashes.
- [x] Write failing tests for new v2 identifiers, unknown/missing/Node config rejection, init overwrite refusal, read-only v1 fixture recovery and existing-handle revalidation.
- [x] Implement strict header/algorithm checks, non-overwriting initialization and read-only enforcement; validate chunk IDs/bounds.
- [x] Run native tests, prove rejection leaves original bytes unchanged.

## Task 2: Version all records through the sole format codec

Files: `crates/ad-format/src/records.rs`, `crates/ad-format/src/lib.rs`, `crates/ad-engine/src/lib.rs`, `crates/ad-engine/src/gpt.rs`, `crates/ad-cli/src/main.rs`, format/engine integration tests.

Interfaces: `RawGptBackup`, `WholeDiskPartitionRecord`, `WholeDiskBundle` move to `ad-format` with engine re-exports; `Repository::{write_disk_bundle,read_disk_bundle,list_disk_bundles,validate_snapshot,validate_disk_bundle}` govern records. Snapshot/bundle structs gain `format_version`.

- [x] Write failing record-version tests, including missing/mismatched versions, typed input and mutation-before-error cases.
- [x] Add version-aware codecs, legacy defaults only under v1, and strip untrusted legacy boot-proof claims. Preflight all records before deletion; protect bundle component snapshots from deletion.
- [x] Delegate engine bundle serialization to `ad-format`; mark all new snapshots/bundles version 2.
- [x] Run full native tests; validate format documentation and captured-fixture hashes.

## Task 3: Preflight restores and verify the complete milestone

Files: `crates/ad-engine/src/lib.rs`, format/disk metadata validation and `crates/ad-engine/tests/versioned_restore.rs`.

Interfaces: existing restore/verify APIs retain signatures; reject invalid version/layout/extent/length data with typed errors before creating or opening a destination.

- [x] Write failing sentinel tests for unsupported versions, malformed bundles, missing chunks and corrupt chunks, plus valid legacy fixture restore.
- [x] Implement preflight for metadata, complete referenced snapshots, chunk lengths/hashes and standard captured GPT layout. Move checks ahead of device access.
- [x] Verify `./scripts/test-native.ps1`, negative cases and CLI smoke flow with file-backed data only.
- [x] Obtain independent review, fix important findings with regression tests, update evidence and progress. No physical disk restore is executed by this milestone's tests.

## Progress and rulings

- Captured v1 fixtures before changing the writer. Old `ad-format/src/lib.rs` SHA-256: `0c70800c0b52654dfe8a547c3022f138ebe84702235371a20277ef703b22faae`; old engine SHA-256: `92d551754a37ad9356f20a4384d747f0153a3f09ec93240d842e6a1d8080dfb4`.
- Interfaces: Task 2 extends the repository validation introduced by Task 1; Task 3 consumes exactly those record validators. No secondary format implementation is introduced.
- Ruling: preserve current file extensions/chunk encoding. This is a version-enforcement milestone, not a premature claim of finished 4Kn, folder metadata, job scheduling, boot proof or rescue support.
- 2026-11-26 (Claude takeover): Tasks 1–3 complete. `./scripts/test-native.ps1` passes 31 tests. GPT layout validation lives in `ad-format/src/gpt_layout.rs` and runs inside `validate_disk_bundle`, so save/load/list/typed restore all enforce it. Restores preflight every component snapshot and chunk before any device/free-space/open call. Chunk writes are atomic; dedup re-verifies existing chunks; delete of an unknown ID fails before GC. CLI smoke flow (file-backed, encrypted) verified with a freshly built `target/x86_64-pc-windows-gnu/debug/snapgeist.exe`; `target/debug/snapgeist.exe` is a stale pre-milestone build.
- Independent review: all five review-focus items verified. Open findings, not fixed in this milestone:
  - **Important:** `backup-disk` estimates disk length from the partition layout (now `+33` sectors, previously off by one). Only exact-fit disks validate; needs `IOCTL_DISK_GET_LENGTH_INFO`. Until then the CLI stops before imaging with a clear error.
  - **Important:** raw-device restores never compare destination capacity with `disk_size_bytes`; a smaller target loses its partition table before the backup-GPT write fails. Needs a device-length query.
  - **Important (pre-existing):** the VSS heuristic in `backup-disk` images every >2 GiB OS-disk partition from the C: shadow; data/recovery partitions can receive C: data. Needs real partition-to-volume mapping.
  - Minor: chunks are re-read after the destination is truncated (no GC lease/lock); legacy v1 bundles with estimated geometry will be refused by strict GPT validation.
