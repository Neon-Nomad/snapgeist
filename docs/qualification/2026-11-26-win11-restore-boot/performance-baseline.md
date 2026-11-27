# Performance baseline: whole-system qualification, 2026-11-26

This is a **measurement to improve on, not a performance claim**. It was taken with an **unoptimized debug build** in a constrained VM, and it must not be quoted as Snapgeist's speed. All figures come from the existing logs and the repository on disk. No extra test was run to produce them.

## Capacity vs. data actually processed

| Quantity | Bytes | Size |
| --- | ---: | ---: |
| Virtual disk capacity | 68,719,476,736 | 64.0 GiB |
| MSR partition (raw copy) | 16,759,808 | 16.0 MiB |
| EFI system partition (raw copy) | 104,857,600 | 100.0 MiB |
| C: partition size | 67,398,270,976 | 62.8 GiB |
| C: allocated data captured via shadow copy | 18,246,860,800 | 17.0 GiB |
| Recovery partition size | 1,198,522,368 | 1.12 GiB |
| Recovery: used space (size minus 388,968,448 free) | 809,553,920 | 772 MiB |
| Recovery: allocated data captured | 838,979,584 | 800 MiB |
| **Total captured (= bytes restored)** | **19,207,457,792** | **17.9 GiB (28.0 % of capacity)** |
| Bytes read back after restore (data + both GPT copies, 34,304 B) | 19,207,492,096 | 17.9 GiB |
| **Repository on disk (compressed, encrypted, incl. metadata)** | **8,041,333,784** | **7.49 GiB (41.9 % of captured)** |
| Chunk references / unique chunk files | 4,672 / 4,080 | |

The engine logs no separate "bytes read from source" counter. By design, allocation-aware capture reads the allocated clusters, so the captured total is the data read for the shadow-copied volumes. The small difference between used space and captured data on the recovery volume reflects NTFS metadata. It has not been investigated further.

## Timings (host clock, from the harness step log)

| Phase | Start | End | Duration | Effective throughput |
| --- | --- | --- | --- | --- |
| Backup (shadow copies + capture + compress + encrypt + write) | 16:44:46 | 17:10:57 | 26 min 11 s | 12.2 MB/s captured; 5.1 MB/s written to repository |
| Verify (decrypt + hash every chunk, 4 partitions) | 17:10:57 | 17:28:12 | 17 min 15 s | 18.6 MB/s |
| Restore (decrypt + decompress + write + full read-back) | 17:28:13 | 18:15:08 | 46 min 55 s | 6.8 MB/s restored (engine reported 6.5 MiB/s); 13.6 MB/s counting read-back |
| *Harness only:* hash all 154,725 source files | 15:49:39 | 16:44:43 | 55 min | not Snapgeist |
| *Harness only:* hash all restored files | 18:15:09 | ~19:13 | ~58 min | not Snapgeist |

MB = 10^6 bytes, MiB = 2^20 bytes.

## Conditions that limit these numbers

- **Debug build:** Rust code with no compiler optimization (`x86_64-pc-windows-gnu`, `debug` profile). Compression, hashing and encryption are typically much slower unoptimized.
- **1 virtual CPU:** the Windows guest was limited to 1 vCPU (2 vCPUs hung the UEFI firmware on this host). The backup ran on the host.
- **No hardware virtualization:** VirtualBox ran on Windows' hypervisor platform, without VT-x.
- **One physical drive** held the source VHD, the repository and the restore target at the same time, so reads and writes competed.
- **Files, not raw disks:** source and destination were VHD files attached by Windows, not physical disks.

## Questions for the performance milestone (roadmap phase 8)

- Rerun the same backup and restore with a release build before investigating anything else.
- Restore wrote and read back 38.4 GB in 47 min. Check whether read-back verification can overlap with writing.
- Backup throughput (12 MB/s) is far below disk speed. Profile compression and encryption, and check whether chunk processing is single-threaded.
- Measure source, repository and target on separate physical drives.
