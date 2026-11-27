use ad_format::{Repository, SnapshotManifest};
use serde_json::{json, Value};
use std::{fs, path::{Path, PathBuf}};
use uuid::Uuid;

const PLAINTEXT: &[u8] = b"Snapgeist public legacy-v1 fixture.\n";

struct Sandbox(PathBuf);
impl Sandbox {
    fn new() -> Self {
        let path = std::env::temp_dir().join(format!("snapgeist-version-{}", Uuid::new_v4()));
        fs::create_dir(&path).unwrap();
        Self(path)
    }
    fn repo(&self) -> PathBuf { self.0.join("repository") }
}
impl Drop for Sandbox {
    fn drop(&mut self) {
        assert!(self.0.starts_with(std::env::temp_dir()));
        assert!(self.0.file_name().unwrap().to_str().unwrap().starts_with("snapgeist-version-"));
        let _ = fs::remove_dir_all(&self.0);
    }
}
fn copy_tree(source: &Path, destination: &Path) {
    fs::create_dir_all(destination).unwrap();
    for entry in fs::read_dir(source).unwrap() {
        let entry = entry.unwrap();
        if entry.file_type().unwrap().is_dir() { copy_tree(&entry.path(), &destination.join(entry.file_name())); }
        else { fs::copy(entry.path(), destination.join(entry.file_name())).unwrap(); }
    }
}
fn contents(root: &Path) -> Vec<(PathBuf, Vec<u8>)> {
    fn walk(root: &Path, path: &Path, output: &mut Vec<(PathBuf, Vec<u8>)>) {
        for entry in fs::read_dir(path).unwrap() {
            let entry = entry.unwrap();
            if entry.file_type().unwrap().is_dir() { walk(root, &entry.path(), output); }
            else { output.push((entry.path().strip_prefix(root).unwrap().into(), fs::read(entry.path()).unwrap())); }
        }
    }
    let mut output = Vec::new(); walk(root, root, &mut output); output.sort_by(|a,b| a.0.cmp(&b.0)); output
}
fn config(path: &Path) -> Value { serde_json::from_slice(&fs::read(path.join("repo.json")).unwrap()).unwrap() }
fn write_config(path: &Path, value: &Value) { fs::write(path.join("repo.json"), serde_json::to_vec(value).unwrap()).unwrap(); }

#[test]
fn new_repositories_have_a_distinct_enforced_v2_header() {
    let sandbox = Sandbox::new();
    Repository::init(sandbox.repo(), false, None).unwrap();
    let value = config(&sandbox.repo());
    assert_eq!(value["format_version"], 2);
    assert_eq!(value["format_id"], "snapgeist.adimg");
}

#[test]
fn rejects_future_missing_malformed_and_misidentified_repository_headers() {
    let sandbox = Sandbox::new();
    Repository::init(sandbox.repo(), false, None).unwrap();
    let original = config(&sandbox.repo());
    for version in [json!(0), json!(999), json!("2"), Value::Null] {
        let mut bad = original.clone(); bad["format_version"] = version;
        write_config(&sandbox.repo(), &bad);
        assert!(Repository::open(sandbox.repo(), None).is_err(), "accepted {bad}");
    }
    let mut missing = original.clone(); missing.as_object_mut().unwrap().remove("format_version");
    write_config(&sandbox.repo(), &missing);
    assert!(Repository::open(sandbox.repo(), None).is_err());
    for id in [Value::Null, json!("another-product")] {
        let mut bad = original.clone(); bad["format_version"] = json!(2); bad["format_id"] = id;
        write_config(&sandbox.repo(), &bad);
        assert!(Repository::open(sandbox.repo(), None).is_err());
    }
}

#[test]
fn version_rejection_precedes_passphrase_derivation() {
    let sandbox = Sandbox::new();
    Repository::init(sandbox.repo(), true, Some([7;32])).unwrap();
    let mut bad = config(&sandbox.repo()); bad["format_version"] = json!(999); bad["kdf"] = json!("argon2id"); bad["kdf_salt_hex"] = json!("invalid");
    write_config(&sandbox.repo(), &bad);
    let error = Repository::open_with_passphrase(sandbox.repo(), "public test passphrase").err().unwrap();
    assert!(error.to_string().to_lowercase().contains("version"), "{error}");
}

#[test]
fn refuses_overwriting_a_repository_or_nonempty_directory() {
    let sandbox = Sandbox::new();
    Repository::init(sandbox.repo(), true, Some([4;32])).unwrap();
    let before = contents(&sandbox.repo());
    assert!(Repository::init(sandbox.repo(), false, None).is_err());
    assert!(Repository::init_with_passphrase(sandbox.repo(), "different public key").is_err());
    assert_eq!(before, contents(&sandbox.repo()));
    let occupied = sandbox.0.join("occupied"); fs::create_dir(&occupied).unwrap(); fs::write(occupied.join("keep.txt"),b"keep").unwrap();
    assert!(Repository::init(&occupied,false,None).is_err());
    assert!(!occupied.join("repo.json").exists());
}

#[test]
fn frozen_v1_raw_key_and_passphrase_fixtures_are_readable_but_never_mutated() {
    for kind in ["raw-key","passphrase"] {
        let sandbox = Sandbox::new();
        copy_tree(&Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures").join(format!("legacy-v1-{kind}")), &sandbox.repo());
        let before = contents(&sandbox.repo());
        let repo = if kind == "raw-key" { Repository::open(sandbox.repo(),Some([0x4f;32])).unwrap() }
            else { Repository::open_with_passphrase(sandbox.repo(),"snapgeist-public-fixture-passphrase").unwrap() };
        let snapshots = repo.list_snapshots().unwrap();
        assert_eq!(snapshots.len(),1);
        assert_eq!(repo.get_chunk(&snapshots[0].partitions[0].chunks[0].id).unwrap(),PLAINTEXT);
        assert!(repo.put_chunk(b"must not be written").is_err());
        assert!(repo.write_snapshot(&snapshots[0]).is_err());
        assert!(repo.delete_snapshot_and_gc(snapshots[0].id).is_err());
        assert_eq!(before,contents(&sandbox.repo()));
    }
}

#[test]
fn open_handles_recheck_headers_before_reading_or_writing_chunks() {
    let sandbox = Sandbox::new();
    let repo = Repository::init(sandbox.repo(),false,None).unwrap();
    let (id,_) = repo.put_chunk(b"original data").unwrap();
    let mut bad = config(&sandbox.repo()); bad["format_version"] = json!(999); write_config(&sandbox.repo(),&bad);
    let before = contents(&sandbox.repo());
    assert!(repo.get_chunk(&id).is_err());
    assert!(repo.put_chunk(b"other data").is_err());
    assert_eq!(before,contents(&sandbox.repo()));
}

#[test]
fn unsupported_algorithms_and_node_schema_are_not_native_repositories() {
    let sandbox = Sandbox::new();
    Repository::init(sandbox.repo(),false,None).unwrap();
    let original = config(&sandbox.repo());
    let mut wrong = original; wrong["compression"] = json!("deflate"); write_config(&sandbox.repo(),&wrong);
    assert!(Repository::open(sandbox.repo(),None).is_err());
    write_config(&sandbox.repo(),&json!({"formatVersion":1,"product":"AnchorDisk","repoId":Uuid::new_v4(),"chunkSize":1048576,"compression":"deflate","encrypted":true,"kdf":"scrypt"}));
    assert!(Repository::open(sandbox.repo(),None).is_err());
}

fn snapshot_value(version: u32) -> Value {
    json!({"format_version":version,"id":Uuid::new_v4(),"created_at":"2026-11-26T00:00:00Z","hostname":"TEST","kind":"Partition","disk_model":null,"disk_size_bytes":0,"partitions":[],"total_plain_bytes":0,"total_stored_bytes":0,"verified_at":null,"proof_of_boot":null})
}

#[test]
fn new_snapshot_records_emit_versions_and_typed_writes_reject_future_versions() {
    let sandbox = Sandbox::new(); let repo = Repository::init(sandbox.repo(),false,None).unwrap();
    let snapshot: SnapshotManifest = serde_json::from_value(snapshot_value(2)).unwrap();
    let path = repo.write_snapshot(&snapshot).unwrap();
    let written: Value = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
    assert_eq!(written["format_version"],2);
    let future: SnapshotManifest = serde_json::from_value(snapshot_value(999)).unwrap();
    assert!(repo.write_snapshot(&future).is_err());
}

#[test]
fn snapshot_readers_reject_missing_future_and_mismatched_versions() {
    let sandbox = Sandbox::new(); let repo = Repository::init(sandbox.repo(),false,None).unwrap();
    let path = sandbox.repo().join("snapshots/test.orsnap.json");
    for version in [Some(999),Some(1),None] {
        let mut value = snapshot_value(version.unwrap_or(2));
        if version.is_none() { value.as_object_mut().unwrap().remove("format_version"); }
        fs::write(&path,serde_json::to_vec(&value).unwrap()).unwrap();
        assert!(repo.list_snapshots().is_err(),"accepted {value}");
    }
}

#[test]
fn malformed_later_records_block_deletion_before_any_snapshot_is_removed() {
    let sandbox = Sandbox::new(); let repo = Repository::init(sandbox.repo(),false,None).unwrap();
    let snapshot: SnapshotManifest = serde_json::from_value(snapshot_value(2)).unwrap(); repo.write_snapshot(&snapshot).unwrap();
    fs::write(sandbox.repo().join("snapshots/later.orsnap.json"),serde_json::to_vec(&snapshot_value(999)).unwrap()).unwrap();
    let before = contents(&sandbox.repo());
    assert!(repo.delete_snapshot_and_gc(snapshot.id).is_err());
    assert_eq!(before,contents(&sandbox.repo()));
}

#[test]
fn legacy_synthetic_boot_proofs_are_not_replayed_as_success() {
    let sandbox = Sandbox::new();
    copy_tree(&Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/legacy-v1-raw-key"),&sandbox.repo());
    let path = fs::read_dir(sandbox.repo().join("snapshots")).unwrap().next().unwrap().unwrap().path();
    let mut value: Value = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    value["proof_of_boot"] = json!({"tested_at":"2026-11-26T00:00:00Z","passed":true,"hypervisor":"Ready","boot_duration_ms":4120,"screenshot_rel_path":null,"notes":"synthetic historical claim"});
    fs::write(&path,serde_json::to_vec(&value).unwrap()).unwrap();
    let before = contents(&sandbox.repo());
    let repo = Repository::open(sandbox.repo(),Some([0x4f;32])).unwrap();
    assert!(repo.list_snapshots().unwrap()[0].proof_of_boot.is_none());
    assert_eq!(before,contents(&sandbox.repo()));
}

#[test]
fn deleting_an_unknown_snapshot_fails_without_garbage_collection() {
    let sandbox = Sandbox::new(); let repo = Repository::init(sandbox.repo(),false,None).unwrap();
    repo.put_chunk(b"unreferenced but present").unwrap();
    let before = contents(&sandbox.repo());
    assert!(repo.delete_snapshot_and_gc(Uuid::new_v4()).is_err());
    assert_eq!(before,contents(&sandbox.repo()));
}
