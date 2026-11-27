# Local Windows GNU Rust tests

From the canonical workspace:

```powershell
./scripts/test-native.ps1
```

This uses the installed `stable-x86_64-pc-windows-gnu` Rust toolchain and a portable C compiler extracted under the workspace. It restores process environment variables afterward; no system PATH or service is changed. The legacy `.gemini` project is not used.

## Compiler pin

- Upstream: [skeeto/w64devkit v2.11.0](https://github.com/skeeto/w64devkit/releases/tag/v2.11.0).
- Asset: `w64devkit-x64-2.11.0.7z.exe`.
- SHA-256, checked against the GitHub release asset digest before extraction: `54c2bb9962e8a30c8270e34c5efc3d5fee579f53087fa7d435b95fbba2af7b2b`.
- Extracted using the installed 7-Zip to `.superpowers/tools/w64devkit-2.11.0/`, containing `w64devkit/bin/gcc.exe` and `ar.exe`.

The complete compiler is used for C dependencies and binutils. Rust's own bundled GNU linker is used for Rust linking. Using the portable GCC directly as the Rust linker failed to find `libgcc_eh`; that support library is present in Rust's self-contained toolchain. No library shims or application-source workarounds were introduced.

## Baseline evidence, 2026-11-26

`cargo test --workspace` passed before format changes: **8 tests, 0 failures**. Three tests cover pure bitmap/path/safety checks in `ad-disk`, three cover image-file allocated-run/GPT/VDI behavior in `ad-engine`, and two cover chunk/encryption/chainless repository behavior in `ad-format`. CLI/MCP targets compiled but have no unit tests. Two unused-workspace-dependency warnings remain.

This is a native unit-test baseline. It is not evidence of physical-disk imaging, VSS on a live system, WinPE boot, cloning or a successful Windows recovery. The separate VirtualBox tests also do not replace those release gates.
