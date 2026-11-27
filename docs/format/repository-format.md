# Snapgeist native repository format

This document specifies the Rust versioning milestone. Version numbers identify encoding and required recovery semantics, independently of the app version. The frozen Node prototype is a different, unsupported format.

## Versions and identification

New repositories use `repo.json` with `format_id: "snapgeist.adimg"` and integer `format_version: 2`. Every new snapshot and disk bundle has integer `format_version: 2`. Unknown identifiers, missing repository versions, unknown versions, malformed headers, unsupported algorithms and mismatched record versions are errors, before writes or destination access.

Legacy native repositories have `format_version: 1`, snake_case native fields and `compression: "zstd-3"`, without a format identifier. They are recovery-only: listing, chunk verification and restore are permitted; new chunks/snapshots/bundles, deletion, pruning and metadata updates are refused. Their snapshot/bundle versions may be absent and then mean 1, only within that validated v1 repository. No missing-field default is allowed for records in v2 repositories. No automatic or in-place migration is performed. Older prototype readers did not enforce versions and cannot be retroactively given forward-compatibility guarantees.

Reject camelCase Node/scrypt/deflate repositories even though the prototype used a similar suffix and version number. Do not reinterpret or rewrite them.

## Directory and JSON records

The directory suffix is descriptive, not a type detector; existing `.orimg`/`.adimg` paths remain readable according to metadata.

```text
repo.json
chunks/<first-two-hex-digits>/<64-lowercase-hex-BLAKE3>
snapshots/<YYYYMMDDTHHMMSSZ>-<snapshot-uuid>.orsnap.json
disks/<bundle-uuid>.addisk.json
proofs/
locks/
```

JSON is UTF-8. UUIDs use standard hyphenated text; timestamps use RFC 3339 UTC. Integers represent exact bytes or offsets, not floating-point quantities. Unknown additive fields may be ignored only when required recovery semantics do not change. Incompatible metadata, cipher/compression/KDF semantics or interpretation require a new format version.

Repository fields: `format_id` (v2), `format_version`, `repo_id`, `created_at`, positive bounded `chunk_size` (default 4194304), `compression: "zstd-3"`, `encrypted`, `kdf`, `kdf_salt_hex`. Encrypted KDFs are `argon2id` with a 16-byte hex salt or `raw-key` with an externally supplied 32-byte key; unencrypted repositories have no KDF/salt. Public fixture keys are test-only. Argon2id uses version 0x13, memory 19456 KiB, iterations 2, parallelism 1, output 32 bytes. Do not silently change defaults under an existing format version.

## Chunk encoding

The chunk name is BLAKE3 of plaintext. Compress plaintext using Zstd level 3. For encrypted repositories use XChaCha20-Poly1305: the first 24 bytes of keyed BLAKE3(key, plaintext chunk hash bytes) are the nonce. Stored bytes are nonce (24 bytes), ciphertext, then the 16-byte authentication tag produced by the AEAD implementation. Unencrypted chunks contain only Zstd data. Decrypt/authenticate, decompress with the configured bound and compare the complete plaintext hash on read. Chunk IDs must be exactly 64 lowercase hexadecimal characters; they are not paths. Writers publish chunks atomically (temporary file, then rename) and, when deduplicating against an existing chunk, decode and verify it rather than trusting its presence.

## Snapshot mapping

Snapshot fields: `format_version`, `id`, `created_at`, `hostname`, `kind` (`WholeDisk`, `Partition`, `FilesAndFolders`), optional `disk_model`, `disk_size_bytes`, `partitions`, `total_plain_bytes`, `total_stored_bytes`, optional `verified_at` and `proof_of_boot`.

Each partition has `index`, optional `label`, `filesystem`, `total_bytes`, `used_bytes` and `chunks`. A chunk reference has `id`, `offset`, `plain_len` and `stored_len`. Offsets are relative to the partition/stream; references must be ordered, non-overlapping, non-overflowing and within declared bounds. Sparse unreferenced ranges restore as zeroes in newly created image files. Referenced plaintext lengths must match decoded data. Versioning does not make the existing stream-only `FilesAndFolders` schema into a complete folder-backup format.

## Whole-disk bundles

Fields: `format_version`, `id`, `created_at`, `disk_size_bytes`, `raw_gpt` and `partitions`. `raw_gpt` contains `source_disk_size_bytes`, `first_34_sectors` and `last_33_sectors` as byte arrays. A partition record contains `partition_number`, `offset_bytes`, `length_bytes`, optional `gpt_type_guid` and `volume_snapshot_id`.

This encoding captures standard Windows GPT geometry with 512-byte logical sectors and 128 entries of 128 bytes: first 34 sectors contain protective MBR/primary GPT/entries; last 33 contain backup entries/header. It does not establish 4Kn support. Validate GPT signatures, checksums, reciprocal geometry, partition records and all referenced snapshot mappings before destination access. Concretely: the protective MBR has signature `55 AA` and type `0xEE`; primary (LBA 1) and backup (last LBA) headers have revision 1.0, size 92, valid header CRCs, reciprocal `my_lba`/`alternate_lba` derived from `disk_size_bytes`, entry arrays at LBA 2 and last-33, 128 × 128-byte entries and valid entry-array CRCs; both headers and entry arrays agree; every non-empty entry lies in the usable range without overlap. Each non-empty entry must correspond to exactly one partition record with identical byte offset and length (matched by extent, not by Windows partition number) and, when the record states one, the same type GUID. `disk_size_bytes` is the true device length reported by the storage stack (`IOCTL_DISK_GET_DRIVE_GEOMETRY_EX`), never an estimate from partition boundaries; trailing unallocated space is normal. On restore to a destination of a different capacity, the reader re-targets the GPT: partition entries, disk GUID and partition GUIDs are preserved byte for byte, while the alternate-header LBA, last usable LBA, backup entry-array LBA, protective-MBR size and both header CRCs are recomputed. The minimum destination is (highest partition last LBA + 34) sectors. Destinations with logical sectors other than 512 bytes are refused. Refuse unsupported/inconsistent captures; versioning cannot recover data an old writer never captured correctly.

Keep every component snapshot of a retained disk bundle. A deletion must validate all relevant metadata before removing anything and must refuse to delete a referenced component snapshot. Crash-safe transactions and concurrent garbage-collection leases remain additional reliability work; this document does not claim they already exist.

## Limits of integrity and proof

Chunk hashes and encryption tags protect chunk contents. JSON manifests/bundles are not currently signed or AEAD-authenticated; do not claim authenticated mappings or protection against arbitrary metadata substitution. An integrity result is not proof of successful guest boot. Historical synthetic boot-proof fields in v1 are not trusted boot evidence and must not appear as a demonstrated restore. Real isolated VM receipts and local engine job logs are separate required engine work.

## Compatibility fixtures

`crates/ad-format/tests/fixtures/legacy-v1-raw-key` and `legacy-v1-passphrase` were captured using the unchanged Rust writer before this milestone. Their plaintext is `Snapgeist public legacy-v1 fixture.\n` (36 bytes). Raw test key: 32 bytes of 0x4f; public test passphrase: `snapgeist-public-fixture-passphrase`. These are public test credentials, never defaults for protecting user data. Captured random salt/UUID/time/chunk bytes remain fixed; tests read these exact fixtures rather than regenerate them using the new writer. The implementation plan records original source hashes.
