//! Persistent disk metadata belongs to the format crate, not a UI or engine adapter.
use chrono::{DateTime,Utc};
use serde::{Deserialize,Serialize};
use uuid::Uuid;

#[derive(Debug,Clone,Serialize,Deserialize)]
pub struct RawGptBackup {
    pub source_disk_size_bytes:u64,
    pub first_34_sectors:Vec<u8>,
    pub last_33_sectors:Vec<u8>,
}

#[derive(Debug,Clone,Serialize,Deserialize)]
pub struct WholeDiskPartitionRecord {
    pub partition_number:u32,
    pub offset_bytes:u64,
    pub length_bytes:u64,
    pub gpt_type_guid:Option<String>,
    pub volume_snapshot_id:Uuid,
}

#[derive(Debug,Clone,Serialize,Deserialize)]
pub struct WholeDiskBundle {
    #[serde(default="crate::version::legacy_record_version")]
    pub format_version:u32,
    pub id:Uuid,
    pub created_at:DateTime<Utc>,
    pub disk_size_bytes:u64,
    pub raw_gpt:RawGptBackup,
    pub partitions:Vec<WholeDiskPartitionRecord>,
}
