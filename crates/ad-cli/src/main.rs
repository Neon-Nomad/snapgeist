use anyhow::Result;
use clap::{Parser, Subcommand};
use ad_disk::{DiskProvider, MockDiskProvider};
use ad_engine::{
    backup_allocated_runs, backup_stream_as_snapshot, compute_health_summary, load_whole_disk_bundle,
    restore_allocated_runs_as_vhd, restore_allocated_runs_with_options, run_proof_of_boot, verify_snapshot,
};
use ad_format::Repository;
use std::path::PathBuf;
use std::time::Instant;
use uuid::Uuid;

#[derive(Parser)]
#[command(name = "snapgeist", about = "Snapgeist: chainless, self-verifying disk & file backup")]
struct Cli {
    /// Passphrase for Argon2id encrypted repositories (or set SNAPGEIST_PASSPHRASE)
    #[arg(long, global = true, env = "SNAPGEIST_PASSPHRASE")]
    passphrase: Option<String>,
    /// Use the hardcoded insecure test key (TEST-ONLY; anyone can decrypt!)
    #[arg(long, global = true, default_value_t = false)]
    insecure_test_key: bool,
    #[command(subcommand)]
    command: Commands,
}

#[derive(Subcommand)]
enum Commands {
    /// Initialize a new `.adimg` backup repository
    Init {
        #[arg(long)]
        repo: PathBuf,
        #[arg(long, default_value_t = false)]
        encrypted: bool,
    },
    /// List detected disks, partitions, and SMART health
    Disks,
    /// Back up a file or volume stream into the repository
    Backup {
        #[arg(long)]
        repo: PathBuf,
        #[arg(long)]
        source: PathBuf,
        #[arg(long)]
        label: Option<String>,
    },
    /// Back up a live Windows volume via VSS + FSCTL_GET_VOLUME_BITMAP (requires Administrator)
    BackupVolume {
        #[arg(long)]
        repo: PathBuf,
        /// Volume root, e.g. C:\
        #[arg(long, default_value = "C:\\")]
        volume: String,
    },
    /// Restore a volume snapshot to a raw image, target volume, or mountable `.vhd`
    RestoreVolume {
        #[arg(long)]
        repo: PathBuf,
        #[arg(long)]
        id: Uuid,
        #[arg(long)]
        target: PathBuf,
        /// Append a Fixed VHD footer so the restored image mounts/boots in Hyper-V & Disk Management
        #[arg(long, default_value_t = false)]
        vhd: bool,
        /// Allow dismount without lock if FSCTL_LOCK_VOLUME fails after retries
        #[arg(long, default_value_t = false)]
        force: bool,
    },
    /// Back up a whole GPT disk (every partition, each mapped to its own volume; requires Administrator)
    BackupDisk {
        #[arg(long)]
        repo: PathBuf,
        /// Physical disk number (as in \\.\PhysicalDriveN)
        #[arg(long)]
        disk: u32,
    },
    /// List whole-disk bundles in the repository
    ListBundles {
        #[arg(long)]
        repo: PathBuf,
    },
    /// Show a disk's real geometry, identity, volume map and (if permitted) backup plan. Read-only.
    DiskInfo {
        #[arg(long)]
        disk: u32,
    },
    /// Restore a whole-disk bundle to a new image file, an existing image (in place) or \\.\PhysicalDriveN
    RestoreDisk {
        #[arg(long)]
        repo: PathBuf,
        #[arg(long)]
        id: Uuid,
        #[arg(long)]
        target: PathBuf,
        /// Append a Fixed VHD footer (new image files only)
        #[arg(long, default_value_t = false)]
        vhd: bool,
        /// Capacity in bytes for a new image file (default: the source disk's size)
        #[arg(long)]
        target_size: Option<u64>,
        /// Diagnostic: do not ask Windows to re-read the restored partition table (fresh disks only)
        #[arg(long, hide = true, default_value_t = false)]
        diagnostic_skip_layout_refresh: bool,
    },
    /// List snapshots in the repository
    List {
        #[arg(long)]
        repo: PathBuf,
    },
    /// Verify every chunk of a snapshot
    Verify {
        #[arg(long)]
        repo: PathBuf,
        #[arg(long)]
        id: Uuid,
    },
    /// Run a Proof-of-Boot verification on a snapshot
    ProveBoot {
        #[arg(long)]
        repo: PathBuf,
        #[arg(long)]
        id: Uuid,
    },
    /// Delete any snapshot without breaking others (chainless GC)
    Delete {
        #[arg(long)]
        repo: PathBuf,
        #[arg(long)]
        id: Uuid,
    },
    /// Show the human-friendly protection status
    Health {
        #[arg(long)]
        repo: PathBuf,
    },
}

fn insecure_test_key_bytes() -> [u8; 32] {
    eprintln!("WARNING: Using --insecure-test-key! Anyone with Snapgeist can decrypt this repository.");
    [0x4F; 32]
}

fn open_repo(repo: &PathBuf, passphrase: Option<&str>, insecure_test_key: bool) -> Result<Repository> {
    if let Some(pw) = passphrase {
        return Ok(Repository::open_with_passphrase(repo, pw)?);
    }
    if insecure_test_key {
        return Ok(Repository::open(repo, Some(insecure_test_key_bytes()))?);
    }
    let r = Repository::open(repo, None)?;
    if r.config().encrypted {
        anyhow::bail!("Repository is encrypted. Supply --passphrase <PASS> (or SNAPGEIST_PASSPHRASE), or --insecure-test-key for throwaway tests.");
    }
    Ok(r)
}

fn main() -> Result<()> {
    let cli = Cli::parse();
    let legacy_passphrase = std::env::var("ANCHORDISK_PASSPHRASE").ok();
    let pw = cli.passphrase.as_deref().or(legacy_passphrase.as_deref());
    let test_key = cli.insecure_test_key;

    match cli.command {
        Commands::Init { repo, encrypted } => {
            let r = if encrypted {
                if let Some(p) = pw {
                    Repository::init_with_passphrase(&repo, p)?
                } else if test_key {
                    Repository::init(&repo, true, Some(insecure_test_key_bytes()))?
                } else {
                    anyhow::bail!("Encrypted repositories require --passphrase <PASS> (or SNAPGEIST_PASSPHRASE). Use --insecure-test-key only for throwaway tests.");
                }
            } else {
                Repository::init(&repo, false, None)?
            };
            println!("Initialized Snapgeist repository {} at {}", r.config().repo_id, repo.display());
        }
        Commands::Disks => {
            let provider = MockDiskProvider;
            let disks = provider.list_disks()?;
            println!("{}", serde_json::to_string_pretty(&disks)?);
        }
        Commands::Backup { repo, source, label } => {
            let r = open_repo(&repo, pw, test_key)?;
            let host = std::env::var("COMPUTERNAME").unwrap_or_else(|_| "WORKSTATION".into());
            let snap = backup_stream_as_snapshot(&r, &source, &host, label)?;
            println!("Created snapshot {} ({} bytes -> {} bytes stored)", snap.id, snap.total_plain_bytes, snap.total_stored_bytes);
        }
        Commands::BackupVolume { repo, volume } => {
            #[cfg(windows)]
            {
                use ad_disk::windows_vss::native::{
                    create_vss_shadow, delete_vss_shadow, query_cluster_size, query_volume_bitmap,
                };
                let r = open_repo(&repo, pw, test_key)?;
                let host = std::env::var("COMPUTERNAME").unwrap_or_else(|_| "WORKSTATION".into());
                let cluster_size = query_cluster_size(&volume)?;
                let t0 = Instant::now();
                let shadow = create_vss_shadow(&volume)?;
                println!("Created VSS shadow copy: {} ({})", shadow.id, shadow.device_path);
                let res = (|| -> Result<_> {
                    let (total_clusters, runs) = query_volume_bitmap(&shadow.device_path)?;
                    let total_bytes = total_clusters * cluster_size;
                    let snap = backup_allocated_runs(
                        &r,
                        std::path::Path::new(&shadow.device_path),
                        cluster_size,
                        total_bytes,
                        &runs,
                        &host,
                        Some(volume.clone()),
                    )?;
                    Ok(snap)
                })();
                let del_res = delete_vss_shadow(&shadow.id);
                if del_res.is_ok() {
                    println!("Deleted VSS shadow copy: {}", shadow.id);
                }
                let snap = res?;
                let secs = t0.elapsed().as_secs_f64().max(0.001);
                let mbps = (snap.total_plain_bytes as f64 / (1024.0 * 1024.0)) / secs;
                println!(
                    "VSS smart-sector snapshot {} created ({} bytes allocated -> {} bytes stored, {mbps:.1} MB/s)",
                    snap.id, snap.total_plain_bytes, snap.total_stored_bytes
                );
            }
            #[cfg(not(windows))]
            {
                let _ = (repo, volume);
                anyhow::bail!("backup-volume is only supported on Windows");
            }
        }
        Commands::RestoreVolume { repo, id, target, vhd, force } => {
            let r = open_repo(&repo, pw, test_key)?;
            let t0 = Instant::now();
            let written = if vhd {
                restore_allocated_runs_as_vhd(&r, id, &target)?
            } else {
                restore_allocated_runs_with_options(&r, id, &target, force)?
            };
            let secs = t0.elapsed().as_secs_f64().max(0.001);
            let mbps = (written as f64 / (1024.0 * 1024.0)) / secs;
            println!("Restored {written} bytes ({mbps:.1} MB/s) from snapshot {id} to {}", target.display());
        }
        Commands::BackupDisk { repo, disk } => {
            #[cfg(windows)]
            {
                let r = open_repo(&repo, pw, test_key)?;
                let host = std::env::var("COMPUTERNAME").unwrap_or_else(|_| "WORKSTATION".into());
                let report = ad_engine::disk_backup::backup_physical_disk(&r, disk, &host, &mut |line| println!("{line}"))?;
                println!("Whole-disk bundle {} saved ({} partitions, {} bytes).", report.bundle.id, report.bundle.partitions.len(), report.bundle.disk_size_bytes);
            }
            #[cfg(not(windows))]
            {
                let _ = (repo, disk);
                anyhow::bail!("backup-disk is only supported on Windows");
            }
        }
        Commands::ListBundles { repo } => {
            let r = open_repo(&repo, pw, test_key)?;
            let bundles: Vec<_> = r.list_disk_bundles()?.into_iter().map(|b| serde_json::json!({
                "id": b.id,
                "created_at": b.created_at,
                "disk_size_bytes": b.disk_size_bytes,
                "required_destination_bytes": ad_engine::disk_plan::required_destination_bytes(&b.raw_gpt).ok(),
                "partitions": b.partitions.iter().map(|p| serde_json::json!({
                    "partition_number": p.partition_number, "offset_bytes": p.offset_bytes, "length_bytes": p.length_bytes,
                    "gpt_type_guid": p.gpt_type_guid, "volume_snapshot_id": p.volume_snapshot_id,
                })).collect::<Vec<_>>(),
            })).collect();
            println!("{}", serde_json::to_string_pretty(&bundles)?);
        }
        Commands::DiskInfo { disk } => {
            #[cfg(windows)]
            {
                let path = format!(r"\\.\PhysicalDrive{disk}");
                let identity = ad_disk::windows_topology::query_disk_identity(&path)?;
                let volumes: Vec<_> = ad_disk::windows_topology::enumerate_volumes()?.into_iter().filter(|v| v.touches_disk(disk)).collect();
                let plan = match ad_engine::disk_backup::plan_physical_disk_backup(disk) {
                    Ok(plan) => serde_json::json!(plan.iter().map(|p| serde_json::json!({
                        "partition_number": p.partition.partition_number,
                        "offset_bytes": p.partition.offset_bytes,
                        "length_bytes": p.partition.length_bytes,
                        "gpt_type_guid": p.partition.gpt_type_guid.to_string(),
                        "method": format!("{:?}", p.method),
                    })).collect::<Vec<_>>()),
                    Err(e) => serde_json::json!({ "unavailable": e.to_string() }),
                };
                println!("{}", serde_json::to_string_pretty(&serde_json::json!({ "identity": identity, "volumes": volumes, "backup_plan": plan }))?);
            }
            #[cfg(not(windows))]
            {
                let _ = disk;
                anyhow::bail!("disk-info is only supported on Windows");
            }
        }
        Commands::RestoreDisk { repo, id, target, vhd, target_size, diagnostic_skip_layout_refresh } => {
            let r = open_repo(&repo, pw, test_key)?;
            let bundle = load_whole_disk_bundle(&r, id)?;
            let t0 = Instant::now();
            let report = ad_engine::restore_whole_disk_bundle_with(&r, &bundle, &target, &ad_engine::DiskRestoreOptions { append_vhd_footer: vhd, new_image_bytes: target_size, skip_layout_refresh: diagnostic_skip_layout_refresh })?;
            let secs = t0.elapsed().as_secs_f64().max(0.001);
            let mbps = (report.bytes_written as f64 / (1024.0 * 1024.0)) / secs;
            println!("Restored whole-disk bundle {id} ({} bytes, {mbps:.1} MB/s) to {} (destination {} bytes; {} bytes required; source disk {} bytes). Read-back verified {} bytes before the new layout was published.",
                report.bytes_written, target.display(), report.destination_bytes, report.required_bytes, report.source_disk_bytes, report.verified_bytes);
        }
        Commands::List { repo } => {
            let r = open_repo(&repo, pw, test_key)?;
            let snaps = r.list_snapshots()?;
            println!("{}", serde_json::to_string_pretty(&snaps)?);
        }
        Commands::Verify { repo, id } => {
            let r = open_repo(&repo, pw, test_key)?;
            let report = verify_snapshot(&r, id)?;
            println!("{}", serde_json::to_string_pretty(&report)?);
        }
        Commands::ProveBoot { repo, id } => {
            let r = open_repo(&repo, pw, test_key)?;
            let proof = run_proof_of_boot(&r, id)?;
            println!("{}", serde_json::to_string_pretty(&proof)?);
        }
        Commands::Delete { repo, id } => {
            let r = open_repo(&repo, pw, test_key)?;
            let removed = r.delete_snapshot_and_gc(id)?;
            println!("Deleted snapshot {id}; garbage-collected {removed} unreferenced chunks.");
        }
        Commands::Health { repo } => {
            let r = open_repo(&repo, pw, test_key)?;
            let health = compute_health_summary(&r)?;
            println!("{}", health.message);
        }
    }
    Ok(())
}
