use ad_engine::{gpt::{build_protective_mbr,build_resized_gpt_pair}, load_whole_disk_bundle,save_whole_disk_bundle,restore_whole_disk_bundle,WholeDiskBundle};
use ad_format::Repository;
use serde_json::{json,Value};
use std::{fs,path::PathBuf};
use uuid::Uuid;
use ad_disk::windows_vss::ClusterRun;
use ad_engine::{backup_allocated_runs,backup_stream_as_snapshot,restore_allocated_runs,verify_snapshot};
use ad_format::{RawGptBackup,WholeDiskPartitionRecord};

fn volume(sandbox:&Sandbox)->(Repository,ad_format::SnapshotManifest) {
    let repo=Repository::init(sandbox.repo(),false,None).unwrap();
    let source=sandbox.0.join("volume.img");
    fs::write(&source,[vec![0x31;4096],vec![0x72;4096]].concat()).unwrap();
    let snapshot=backup_allocated_runs(&repo,&source,4096,8192,&[ClusterRun{start_cluster:0,cluster_count:1},ClusterRun{start_cluster:1,cluster_count:1}],"TEST",None).unwrap();
    (repo,snapshot)
}
fn partitioned_bundle(sandbox:&Sandbox)->(Repository,WholeDiskBundle,Uuid) {
    let (repo,snapshot)=volume(sandbox);
    let bytes=2*1024*1024;
    let type_guid=Uuid::parse_str(ad_engine::gpt::MICROSOFT_BASIC_DATA_GUID).unwrap();
    let spec=ad_engine::gpt::GptPartitionSpec{type_guid,unique_guid:Uuid::new_v4(),start_lba:2048,end_lba:2063,attributes:0,name:"Test".into()};
    let (header,entries,backup)=build_resized_gpt_pair(bytes,Uuid::new_v4(),&[spec]);
    let bundle=WholeDiskBundle{format_version:2,id:Uuid::new_v4(),created_at:chrono::Utc::now(),disk_size_bytes:bytes,raw_gpt:RawGptBackup{source_disk_size_bytes:bytes,first_34_sectors:[build_protective_mbr(bytes).to_vec(),header.to_vec(),entries.clone()].concat(),last_33_sectors:[entries,backup.to_vec()].concat()},partitions:vec![WholeDiskPartitionRecord{partition_number:1,offset_bytes:2048*512,length_bytes:8192,gpt_type_guid:Some(type_guid.to_string()),volume_snapshot_id:snapshot.id}]};
    (repo,bundle,snapshot.id)
}

struct Sandbox(PathBuf);
impl Sandbox { fn new() -> Self { let path=std::env::temp_dir().join(format!("snapgeist-restore-{}",Uuid::new_v4())); fs::create_dir(&path).unwrap(); Self(path) } fn repo(&self)->PathBuf { self.0.join("repo") } }
impl Drop for Sandbox { fn drop(&mut self) { assert!(self.0.starts_with(std::env::temp_dir())); assert!(self.0.file_name().unwrap().to_str().unwrap().starts_with("snapgeist-restore-")); let _=fs::remove_dir_all(&self.0); } }
fn bundle_value(version:u32)->Value {
    let bytes=2*1024*1024u64;
    let (header,entries,backup)=build_resized_gpt_pair(bytes,Uuid::new_v4(),&[]);
    let first=[build_protective_mbr(bytes).to_vec(),header.to_vec(),entries.clone()].concat();
    let last=[entries,backup.to_vec()].concat();
    json!({"format_version":version,"id":Uuid::new_v4(),"created_at":"2026-11-26T00:00:00Z","disk_size_bytes":bytes,"raw_gpt":{"source_disk_size_bytes":bytes,"first_34_sectors":first,"last_33_sectors":last},"partitions":[]})
}

#[test]
fn disk_bundle_codec_writes_explicit_versions_and_rejects_future_records() {
    let sandbox=Sandbox::new(); let repo=Repository::init(sandbox.repo(),false,None).unwrap();
    let bundle:WholeDiskBundle=serde_json::from_value(bundle_value(2)).unwrap();
    let path=save_whole_disk_bundle(&repo,&bundle).unwrap();
    let value:Value=serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    assert_eq!(value["format_version"],2);
    let mut future=value; future["format_version"]=json!(999); fs::write(&path,serde_json::to_vec(&future).unwrap()).unwrap();
    assert!(load_whole_disk_bundle(&repo,bundle.id).is_err());
}

#[test]
fn typed_future_bundle_is_rejected_without_truncating_a_destination() {
    let sandbox=Sandbox::new(); let repo=Repository::init(sandbox.repo(),false,None).unwrap();
    let bundle:WholeDiskBundle=serde_json::from_value(bundle_value(999)).unwrap();
    let target=sandbox.0.join("existing.img"); fs::write(&target,b"preserve existing data").unwrap();
    assert!(restore_whole_disk_bundle(&repo,&bundle,&target,false).is_err());
    assert_eq!(fs::read(&target).unwrap(),b"preserve existing data");
}

#[test]
fn disk_bundle_version_is_checked_before_interpreting_its_payload() {
    let sandbox=Sandbox::new(); let repo=Repository::init(sandbox.repo(),false,None).unwrap();
    let id=Uuid::new_v4(); fs::create_dir(sandbox.repo().join("disks")).unwrap();
    fs::write(sandbox.repo().join("disks").join(format!("{id}.addisk.json")),b"{\"format_version\":999}").unwrap();
    let error=load_whole_disk_bundle(&repo,id).err().unwrap();
    assert!(error.to_string().contains("version"),"{error}");
}

#[test]
fn all_chunks_are_checked_before_a_volume_destination_is_opened() {
    let sandbox=Sandbox::new(); let (repo,snapshot)=volume(&sandbox);
    let id=&snapshot.partitions[0].chunks[1].id;
    let path=sandbox.repo().join("chunks").join(&id[..2]).join(id);
    let mut bytes=fs::read(&path).unwrap(); *bytes.last_mut().unwrap()^=1; fs::write(&path,bytes).unwrap();
    let target=sandbox.0.join("sentinel.img"); fs::write(&target,b"leave this file intact").unwrap();
    assert!(restore_allocated_runs(&repo,snapshot.id,&target).is_err());
    assert_eq!(fs::read(&target).unwrap(),b"leave this file intact");
    let absent=sandbox.0.join("not-created.img");
    assert!(restore_allocated_runs(&repo,snapshot.id,&absent).is_err());
    assert!(!absent.exists());
}

#[test]
fn retained_disk_bundles_protect_their_component_snapshots() {
    let sandbox=Sandbox::new(); let (repo,bundle,id)=partitioned_bundle(&sandbox);
    save_whole_disk_bundle(&repo,&bundle).unwrap();
    assert!(repo.delete_snapshot_and_gc(id).is_err());
    assert!(verify_snapshot(&repo,id).unwrap().passed);
}

#[test]
fn malformed_gpt_or_missing_partition_records_never_touch_a_target() {
    let sandbox=Sandbox::new(); let (repo,bundle,_)=partitioned_bundle(&sandbox);
    let target=sandbox.0.join("sentinel.img");
    for kind in 0..5 {
        let mut bad=bundle.clone();
        match kind { 0=>bad.raw_gpt.first_34_sectors[512]^=1, 1=>bad.raw_gpt.first_34_sectors[512+16]^=1, 2=>bad.raw_gpt.last_33_sectors[0]^=1, 3=>bad.partitions[0].offset_bytes+=512, _=>bad.partitions.clear() }
        fs::write(&target,b"preserve target").unwrap();
        assert!(restore_whole_disk_bundle(&repo,&bad,&target,false).is_err(),"accepted bad GPT case {kind}");
        assert_eq!(fs::read(&target).unwrap(),b"preserve target");
    }
}

#[test]
fn missing_component_snapshot_is_detected_before_writing_gpt() {
    let sandbox=Sandbox::new(); let (repo,bundle,id)=partitioned_bundle(&sandbox);
    repo.delete_snapshot_and_gc(id).unwrap();
    let target=sandbox.0.join("sentinel.img"); fs::write(&target,b"preserve target").unwrap();
    assert!(restore_whole_disk_bundle(&repo,&bundle,&target,false).is_err());
    assert_eq!(fs::read(&target).unwrap(),b"preserve target");
}

#[test]
fn a_corrupt_deduplicated_chunk_cannot_publish_another_verified_backup() {
    let sandbox=Sandbox::new(); let (repo,snapshot)=volume(&sandbox);
    let id=&snapshot.partitions[0].chunks[0].id;
    fs::write(sandbox.repo().join("chunks").join(&id[..2]).join(id),b"corrupt existing chunk").unwrap();
    let previous_count=repo.list_snapshots().unwrap().len();
    assert!(backup_allocated_runs(&repo,&sandbox.0.join("volume.img"),4096,8192,&[ClusterRun{start_cluster:0,cluster_count:1}],"TEST",None).is_err());
    assert_eq!(repo.list_snapshots().unwrap().len(),previous_count);
}

#[test]
fn legacy_repositories_reject_backup_before_accessing_the_source() {
    let fixture=PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../ad-format/tests/fixtures/legacy-v1-raw-key");
    let repo=Repository::open(fixture,Some([0x4f;32])).unwrap();
    let sandbox=Sandbox::new();
    let error=backup_stream_as_snapshot(&repo,&sandbox.0.join("does-not-exist"),"TEST",None).err().unwrap();
    assert!(error.to_string().contains("read-only"),"{error}");
}

#[test]
fn a_valid_bundle_restores_its_gpt_and_partition_data() {
    let sandbox=Sandbox::new(); let (repo,bundle,_)=partitioned_bundle(&sandbox);
    let target=sandbox.0.join("restored.img");
    assert_eq!(restore_whole_disk_bundle(&repo,&bundle,&target,false).unwrap(),8192);
    let data=fs::read(&target).unwrap();
    assert_eq!(&data[..34*512],bundle.raw_gpt.first_34_sectors.as_slice());
    assert_eq!(&data[2048*512..2048*512+8192],fs::read(sandbox.0.join("volume.img")).unwrap());
    assert_eq!(&data[data.len()-33*512..],bundle.raw_gpt.last_33_sectors.as_slice());
}

#[test]
fn a_frozen_legacy_v1_snapshot_still_restores_to_a_file() {
    let fixture=PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../ad-format/tests/fixtures/legacy-v1-passphrase");
    let repo=Repository::open_with_passphrase(fixture,"snapgeist-public-fixture-passphrase").unwrap();
    let snapshot=repo.list_snapshots().unwrap().remove(0);
    let sandbox=Sandbox::new(); let target=sandbox.0.join("legacy-restored.bin");
    restore_allocated_runs(&repo,snapshot.id,&target).unwrap();
    assert_eq!(fs::read(&target).unwrap(),b"Snapgeist public legacy-v1 fixture.\n");
}
