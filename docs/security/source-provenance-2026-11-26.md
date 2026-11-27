# Working-copy and source-content check

Checked 2026-11-26 before format-version changes.

## Canonical working copy

The canonical project for this session is **`%USERPROFILE%\Downloads\anchordisk`**, the workspace specified by the user and the location of all current edits, tests and new documentation. Its directory is a normal directory, not a junction or symbolic link.

The earlier **`%USERPROFILE%\.gemini\antigravity\scratch\anchordisk`** also exists as a separate normal directory. It is a legacy copy and is not used as a runtime/build source. It has not been merged, moved, deleted or modified during this check. No content was imported from it as part of this audit. Project scripts resolve the active root from their own location. An old path in the desktop's development-tool cache is historical metadata, not a source import.

The source comparison found 43 shared project files, 17 with identical hashes; 26 differ, and the canonical copy has additional audit, design and VM-test files. That evidence confirms the two paths are separate copies, not interchangeable aliases. It is not a certification of the original provenance of every implementation line.

## Notes and Git-history result

No decompiled Macrium notes or decompiler-named source artifacts were found in the inspected source/configuration/documentation of either copy. Filename and plaintext checks included Macrium, decompilation, reverse engineering, dnSpy, ILSpy and Ghidra terms. The initial source inventory covered 53 canonical files and 43 legacy files; the subsequently added audit document and test-case additions were checked separately.

The Macrium mentions in that source snapshot were reviewed: the public product comparison in `ARCHITECTURE.md`, the home-user product objective, and the user-supplied screenshot description in the shared-engine design. These are not decompiled implementation notes. The synthetic raw-disk descriptor strings in VM rejection tests are test input, not Macrium code.

Both `git -C <project-root> rev-parse --show-toplevel` commands report **not a Git repository**. Neither project copy has accessible local project Git history. Therefore there is no local Snapgeist commit history to inspect or rewrite here. This check cannot establish what might exist in an absent remote repository or previously deleted history. The separately fetched third-party `mcp-virtualbox` checkout under `.superpowers/audits` is not Snapgeist's history.

The source check excludes generated `target`, dependency `node_modules`, built `dist`, `.superpowers` tooling/test artifacts, and legacy encrypted/demo/E2E backup directories. It does not claim to inspect encrypted backup contents or to certify generated binaries. These exclusions are not source imports. The exact source hashes, exclusions, matched lines and copy comparison are retained locally in `.superpowers/audits/source-provenance-2026-11-26.json`.

## VM negative-test clarification

The earlier 32-test suite rejected disguised descriptors and VMDK formats and had foreign-media checks, but did not have a dedicated test with an existing, otherwise-valid VDI in a different folder. That gap is now explicit coverage, rather than retroactively claiming it existed.

The current suite has **34 passing tests**, including:

- `rejects a valid VDI attached from outside the test-session folder allowlist`: first accepts the owned configuration, proves the foreign VDI is valid, substitutes that existing outside-session image, and rejects the attachment.
- `rejects a raw-disk descriptor renamed as a VDI`: rejects a padded 1024-byte descriptor with a `.vdi` name, so the check is not merely rejecting a short file.
- `rejects an existing VMDK file as a VM hard disk input`: creates the actual `.vmdk` fixture and checks for the format-rejection error before any VirtualBox invocation.

There are additional checks for device paths, UUIDs, UNC/mapped drives, extra storage, VMDK backend/registry formats and source/target slot swaps. Outside-session source images may be read and copied into the session; they are never attached directly. The distinction is essential for using a caller-provided backup image safely.

## Engine job log

`PRODUCT.md` and the shared-engine design now require a local Rust-engine job log with job ID/operation, start and completion times, success/failure status and actionable errors. Running/cancelled/interrupted states, restart persistence, offline inspection and credential redaction are required too. This is specified engine work, not a claim that the existing VM-session JSON implements it.
