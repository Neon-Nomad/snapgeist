# Frozen native version-1 fixtures

Captured before format changes on 2026-11-26 using the existing Rust CLI (`ad-cli`). These are actual old-writer repositories, not hand-written examples or output of the new codec.

Both contain the public 36-byte plaintext `Snapgeist public legacy-v1 fixture.\n`. `legacy-v1-raw-key` uses 32 bytes of 0x4f; `legacy-v1-passphrase` uses `snapgeist-public-fixture-passphrase`. Salts/UUIDs/timestamps were generated once by the old writer and are now fixed fixture bytes. Never regenerate or migrate these directories during a test.

Original format source SHA-256: `0c70800c0b52654dfe8a547c3022f138ebe84702235371a20277ef703b22faae`.

Original engine source SHA-256: `92d551754a37ad9356f20a4384d747f0153a3f09ec93240d842e6a1d8080dfb4`.
