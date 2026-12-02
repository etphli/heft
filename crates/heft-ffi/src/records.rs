#[derive(Clone, PartialEq, Eq, uniffi::Record)]
pub struct ScanProgress {
    pub files_seen: u64,
    pub allocated_bytes: u64,
    pub current_path: String,
}

#[derive(uniffi::Record)]
pub struct NodeSummary {
    pub id: u32,
    pub name: String,
    pub path: String,
    pub allocated_bytes: u64,
    pub file_count: u64,
    pub is_directory: bool,
    pub status: ScanNodeStatus,
    pub is_unreadable: bool,
    pub is_dataless: bool,
}

#[derive(uniffi::Record)]
pub struct NameSearchPage {
    pub nodes: Vec<NodeSummary>,
    pub total_matches: u32,
}

#[derive(uniffi::Enum)]
pub enum ScanNodeStatus {
    Complete,
    UnreadablePrivacy,
    IoError,
    MountSkipped,
    DuplicateDirectory,
}

#[derive(Clone, Default, uniffi::Record)]
pub struct ScanCoverage {
    pub unreadable_privacy: u64,
    pub io_errors: u64,
    pub mounts_skipped: u64,
    pub dataless: u64,
}

#[derive(uniffi::Record)]
pub struct PathExplanation {
    pub matched_rule_id: Option<String>,
    pub reasons: Vec<String>,
}

#[derive(uniffi::Record)]
pub struct FileIdentity {
    pub device: u64,
    pub inode: u64,
}

#[derive(uniffi::Enum)]
pub enum RecommendationState {
    Ready,
    NeedsExtraConfirm,
    Locked,
}

#[derive(uniffi::Record)]
pub struct Recommendation {
    pub id: u64,
    pub path: String,
    pub rule_id: String,
    pub category: String,
    pub allocated_bytes: u64,
    pub reclaim_estimate_bytes: u64,
    pub confidence: String,
    pub rebuild_cost: String,
    pub rebuild_hint: String,
    pub last_activity: i64,
    pub git: String,
    pub in_use: String,
    pub score: f64,
    pub state: RecommendationState,
    pub reasons: Vec<String>,
    pub identity: FileIdentity,
}

#[derive(uniffi::Record)]
pub struct RuleSummary {
    pub id: String,
    pub name: String,
    pub category: String,
    pub confidence: String,
    pub match_count: u64,
    pub allocated_bytes: u64,
}

#[derive(uniffi::Record)]
pub struct LayoutBuffer {
    pub geometry: Vec<u8>,
    pub colors: Vec<u8>,
    pub node_ids: Vec<u8>,
}
