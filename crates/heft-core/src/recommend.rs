//! Read-only recommendations. Only a live snapshot can validate a candidate.

mod filesystem;
mod git;
mod in_use;
mod process;

use std::collections::{HashMap, HashSet};
use std::ffi::OsString;
use std::fmt;
use std::fs::{self, Metadata};
use std::io;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::Serialize;

use crate::rules::{Category, Confidence, GitScope, RebuildCost, Rule, RuleSet};
use crate::scan::darwin::MaterializationGuard;
use crate::scan::{NodeKind, NodeStatus, ScanTree};

use filesystem::{Duplicate, Protection, checked_metadata, metadata_fingerprint};

#[derive(Clone, Copy)]
struct CancelCheck<'a>(&'a dyn Fn() -> bool);

const NEVER_CANCEL: CancelCheck<'static> = CancelCheck(&|| false);

impl CancelCheck<'_> {
    fn check(self) -> io::Result<()> {
        if (self.0)() {
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "Recommendation check cancelled.",
            ));
        }
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum GitSafety {
    NotARepo,
    Clean,
    DirtyElsewhere,
    Dirty,
    Unpushed,
    Unknown,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum InUse {
    NotInUse,
    InUse,
    Unknown,
    NotChecked,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum RecommendationState {
    Ready,
    NeedsExtraConfirm,
    Locked,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq, Serialize)]
pub struct FileIdentity {
    pub device: u64,
    pub inode: u64,
}

impl From<&Metadata> for FileIdentity {
    fn from(meta: &Metadata) -> Self {
        Self {
            device: meta.dev(),
            inode: meta.ino(),
        }
    }
}

#[derive(Clone, Debug, Serialize)]
pub struct Recommendation {
    pub id: u64,
    #[serde(serialize_with = "serialize_path")]
    pub path: PathBuf,
    pub rule_id: String,
    pub category: Category,
    pub alloc_bytes: u64,
    pub reclaim_estimate_bytes: u64,
    pub confidence: Confidence,
    pub rebuild_cost: RebuildCost,
    pub rebuild_hint: String,
    /// Unix seconds.
    pub last_activity: i64,
    pub git: GitSafety,
    pub in_use: InUse,
    pub score: f64,
    pub state: RecommendationState,
    pub reasons: Vec<String>,
    pub identity: FileIdentity,
}

fn serialize_path<S: serde::Serializer>(path: &Path, serializer: S) -> Result<S::Ok, S::Error> {
    serializer.serialize_str(&path.to_string_lossy())
}

#[derive(Clone, Debug, Serialize)]
pub struct Explanation {
    #[serde(serialize_with = "serialize_path")]
    pub path: PathBuf,
    pub matched_rule_id: Option<String>,
    pub reasons: Vec<String>,
    pub recommendation: Option<Recommendation>,
}

#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub enum RecommendationSort {
    #[default]
    Score,
    Size,
    Age,
    Category,
}

#[derive(Clone, Debug)]
pub struct RecommendationOptions {
    pub home: PathBuf,
    pub ignored_paths: Vec<PathBuf>,
    pub allow_generic_builds: bool,
    pub min_allocated_bytes: u64,
    pub sort: RecommendationSort,
}

impl RecommendationOptions {
    pub fn new(home: impl Into<PathBuf>) -> Self {
        let home = home.into();
        let home = match MaterializationGuard::new() {
            Ok(_guard) => fs::canonicalize(&home).unwrap_or(home),
            Err(_) => home,
        };
        Self {
            home,
            ignored_paths: Vec::new(),
            allow_generic_builds: false,
            min_allocated_bytes: 0,
            sort: RecommendationSort::Score,
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
struct Signature {
    rule: Rule,
    duplicate: Option<Duplicate>,
    artifact: filesystem::Artifact,
    git_signature: Option<[u8; 32]>,
}

pub struct RecommendationSnapshot {
    options: RecommendationOptions,
    items: Vec<Recommendation>,
    signatures: HashMap<u64, Signature>,
}

#[derive(Debug, Eq, PartialEq)]
pub enum RevalidationError {
    NotInSnapshot,
    Locked,
    ConfirmationRequired,
    Changed(String),
}

impl fmt::Display for RevalidationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotInSnapshot => {
                f.write_str("This item is absent from the recommendation snapshot.")
            }
            Self::Locked => f.write_str("This recommendation is locked."),
            Self::ConfirmationRequired => {
                f.write_str("Confirm the extra risk for this recommendation.")
            }
            Self::Changed(reason) => {
                write!(f, "{reason} Refresh recommendations before trying again.")
            }
        }
    }
}

impl std::error::Error for RevalidationError {}

#[derive(Debug, Eq, PartialEq)]
pub struct ValidatedCandidate {
    pub path: PathBuf,
    pub identity: FileIdentity,
    pub rule_id: String,
    pub alloc_bytes: u64,
}

impl RecommendationSnapshot {
    fn empty(options: &RecommendationOptions) -> Self {
        Self {
            options: options.clone(),
            items: Vec::new(),
            signatures: HashMap::new(),
        }
    }

    pub fn items(&self) -> &[Recommendation] {
        &self.items
    }

    /// Recheck one item from this snapshot immediately before a move.
    /// Success provides the exact path and identity for the caller to use.
    pub fn revalidate(
        &self,
        id: u64,
        extra_confirmed: bool,
        rules: &RuleSet,
    ) -> Result<ValidatedCandidate, RevalidationError> {
        let original = self
            .items
            .iter()
            .find(|item| item.id == id)
            .ok_or(RevalidationError::NotInSnapshot)?;
        match original.state {
            RecommendationState::Locked => return Err(RevalidationError::Locked),
            RecommendationState::NeedsExtraConfirm if !extra_confirmed => {
                return Err(RevalidationError::ConfirmationRequired);
            }
            _ => {}
        }
        let original_signature = self.signatures.get(&id).ok_or(RevalidationError::Locked)?;
        let _guard = MaterializationGuard::new()
            .map_err(|error| changed(format!("Could not disable cloud downloads. {error}")))?;
        let protection = Protection::new(&self.options);
        let context = AssessmentContext {
            rules,
            protection: &protection,
            options: &self.options,
            cancel: NEVER_CANCEL,
        };
        let duplicate = original_signature.duplicate.as_ref();
        if let Some(expected) = duplicate {
            if filesystem::duplicate(&original.path, &expected.path, &protection).as_ref()
                != Some(expected)
            {
                return Err(changed("The matching installer copy changed."));
            }
        }
        let mut git = git::Inspector::default();
        let assessment = assess(&original.path, &context, &mut git, duplicate, None)
            .map_err(|error| changed(error.to_string()))?;
        let (current, signature) = assessment
            .candidate
            .ok_or_else(|| changed(assessment.reasons.join(" ")))?;
        if current.identity != original.identity {
            return Err(changed("The device or inode changed."));
        }
        if current.rule_id != original.rule_id
            || signature
                .as_ref()
                .is_none_or(|signature| signature.rule != original_signature.rule)
            || current.confidence != original.confidence
        {
            return Err(changed("The matching rule or its evidence changed."));
        }
        if current.in_use != InUse::NotInUse {
            return Err(changed(current.reasons.join(" ")));
        }
        if current.git != original.git
            || signature
                .as_ref()
                .and_then(|signature| signature.git_signature)
                .is_none()
            || signature
                .as_ref()
                .and_then(|signature| signature.git_signature)
                != original_signature.git_signature
        {
            return Err(changed("Git state changed or could not be verified."));
        }
        if current.state != original.state || current.last_activity != original.last_activity {
            return Err(changed("Eligibility or project activity changed."));
        }
        if signature.as_ref() != Some(original_signature) {
            return Err(changed("Files in the candidate changed."));
        }
        // The external inspections can take seconds. Check the tree again
        // after they finish to catch changes during that interval.
        let metadata =
            checked_metadata(&original.path).map_err(|error| changed(error.to_string()))?;
        let final_artifact = filesystem::artifact(&original.path, &metadata, NEVER_CANCEL)
            .map_err(|error| changed(error.to_string()))?;
        if final_artifact != original_signature.artifact {
            return Err(changed(
                "Files in the candidate changed during revalidation.",
            ));
        }
        Ok(ValidatedCandidate {
            path: original.path.clone(),
            identity: original.identity,
            rule_id: original.rule_id.clone(),
            alloc_bytes: original.alloc_bytes,
        })
    }
}

fn changed(reason: impl Into<String>) -> RevalidationError {
    RevalidationError::Changed(reason.into())
}

pub fn recommendations(
    tree: &ScanTree,
    rules: &RuleSet,
    options: &RecommendationOptions,
) -> RecommendationSnapshot {
    recommendations_cancellable(tree, rules, options, NEVER_CANCEL.0)
        .expect("the non-cancellable recommendation check cannot be interrupted")
}

/// Compute recommendations, discarding all results if the caller cancels.
pub fn recommendations_cancellable(
    tree: &ScanTree,
    rules: &RuleSet,
    options: &RecommendationOptions,
    cancelled: &dyn Fn() -> bool,
) -> io::Result<RecommendationSnapshot> {
    let cancel = CancelCheck(cancelled);
    cancel.check()?;
    let mut result = RecommendationSnapshot::empty(options);
    let Ok(_guard) = MaterializationGuard::new() else {
        return Ok(result);
    };
    let protection = Protection::new(options);
    let context = AssessmentContext {
        rules,
        protection: &protection,
        options,
        cancel,
    };
    let candidates = candidates(tree, rules, options, cancel)?;
    let duplicates = duplicates(
        candidates.iter().map(|candidate| candidate.path.as_path()),
        rules,
        &protection,
        cancel,
    )?;
    let mut git = git::Inspector::default();
    let mut paths_seen = HashSet::new();
    for scan in candidates {
        cancel.check()?;
        if !paths_seen.insert(scan.path.clone()) {
            continue;
        }
        let duplicate = duplicates.get(&scan.path);
        let assessment = assess(&scan.path, &context, &mut git, duplicate, Some(&scan))?;
        if let Some((mut item, signature)) = assessment.candidate {
            static NEXT_ID: AtomicU64 = AtomicU64::new(1);
            item.id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
            if let Some(signature) = signature.filter(|_| item.state != RecommendationState::Locked)
            {
                result.signatures.insert(item.id, signature);
            }
            result.items.push(item);
        }
    }
    result.items.sort_by(|a, b| {
        let order = match options.sort {
            RecommendationSort::Score => b.score.total_cmp(&a.score),
            RecommendationSort::Size => b.alloc_bytes.cmp(&a.alloc_bytes),
            RecommendationSort::Age => a.last_activity.cmp(&b.last_activity),
            RecommendationSort::Category => a
                .category
                .as_str()
                .cmp(b.category.as_str())
                .then(b.score.total_cmp(&a.score)),
        };
        order.then(a.path.cmp(&b.path))
    });
    cancel.check()?;
    Ok(result)
}

pub fn explain_path(path: &Path, rules: &RuleSet, options: &RecommendationOptions) -> Explanation {
    let path = filesystem::absolute_path(path).unwrap_or_else(|_| path.to_owned());
    let _guard = match MaterializationGuard::new() {
        Ok(guard) => guard,
        Err(error) => {
            return Explanation {
                path,
                matched_rule_id: None,
                reasons: vec![format!("Could not disable cloud downloads. {error}")],
                recommendation: None,
            };
        }
    };
    let protection = Protection::new(options);
    let context = AssessmentContext {
        rules,
        protection: &protection,
        options,
        cancel: NEVER_CANCEL,
    };
    let mut git = git::Inspector::default();
    let duplicate = if protection.in_downloads(&path)
        && path.file_name().is_some_and(|name| {
            rules
                .enabled()
                .any(|rule| rule.needs_duplicate() && rule.possible_file(name))
        }) {
        filesystem::download_peers(&path, &options.home.join("Downloads"))
            .ok()
            .and_then(|peers| {
                duplicates(
                    peers.iter().map(PathBuf::as_path),
                    rules,
                    &protection,
                    NEVER_CANCEL,
                )
                .ok()?
                .remove(&path)
            })
    } else {
        None
    };
    let assessment = assess(&path, &context, &mut git, duplicate.as_ref(), None)
        .expect("the non-cancellable explanation cannot be interrupted");
    let recommendation = assessment.candidate.map(|(item, _)| item);
    Explanation {
        path,
        matched_rule_id: recommendation.as_ref().map(|item| item.rule_id.clone()),
        reasons: assessment.reasons,
        recommendation,
    }
}

struct ScannedCandidate {
    path: PathBuf,
    alloc_bytes: u64,
    complete: bool,
    dataless: bool,
}

fn candidates(
    tree: &ScanTree,
    rules: &RuleSet,
    options: &RecommendationOptions,
    cancel: CancelCheck<'_>,
) -> io::Result<Vec<ScannedCandidate>> {
    let enabled: Vec<_> = rules.enabled().collect();
    let mut output = Vec::new();
    let mut pending: Vec<_> = tree.roots().iter().map(|&id| (id, None)).collect();
    while let Some((id, parent)) = pending.pop() {
        cancel.check()?;
        let Some(name) = tree.node_name(id) else {
            continue;
        };
        let kind = tree.node_kind(id);
        if kind == Some(NodeKind::Directory) {
            for child in tree.child_ids(id) {
                cancel.check()?;
                pending.push((child, Some(name)));
            }
        }
        let alloc_bytes = tree.node_alloc_bytes(id).unwrap_or(0);
        if alloc_bytes < options.min_allocated_bytes {
            continue;
        }
        let possible = match kind {
            Some(NodeKind::Directory) => enabled.iter().any(|rule| {
                rule.possible_directory(name, parent, |sentinel| {
                    tree.child_ids(id).any(|child| {
                        tree.node_name(child).is_some_and(|name| {
                            if let Some(prefix) = sentinel.strip_suffix('*') {
                                name.as_encoded_bytes().starts_with(prefix.as_bytes())
                            } else {
                                name == sentinel
                            }
                        })
                    })
                })
            }),
            Some(NodeKind::File) => enabled.iter().any(|rule| rule.possible_file(name)),
            _ => false,
        };
        if possible {
            let (Some(path), Some(disk), Some(summary)) =
                (tree.node_path(id), tree.node_disk_path(id), tree.node(id))
            else {
                continue;
            };
            if path != disk {
                // The scanner may have used the Data-volume path. Only use its
                // public alias when macOS gives both paths the same identity.
                let aliases = fs::symlink_metadata(&path)
                    .ok()
                    .zip(fs::symlink_metadata(&disk).ok())
                    .is_some_and(|(a, b)| FileIdentity::from(&a) == FileIdentity::from(&b));
                if !aliases {
                    continue;
                }
            }
            output.push(ScannedCandidate {
                path,
                alloc_bytes,
                complete: summary.status == NodeStatus::Complete,
                dataless: summary.is_dataless,
            });
        }
    }
    Ok(output)
}

fn duplicates<'a>(
    paths: impl IntoIterator<Item = &'a Path>,
    rules: &RuleSet,
    protection: &Protection,
    cancel: CancelCheck<'_>,
) -> io::Result<HashMap<PathBuf, Duplicate>> {
    let Some(rule) = rules.enabled().find(|rule| rule.needs_duplicate()) else {
        return Ok(HashMap::new());
    };
    let mut groups: HashMap<(OsString, u64), Vec<PathBuf>> = HashMap::new();
    for path in paths {
        cancel.check()?;
        let Some(name) = path.file_name().filter(|name| rule.possible_file(name)) else {
            continue;
        };
        if !protection.in_downloads(path) || protection.exclusion(path, None).is_some() {
            continue;
        }
        let Ok(meta) = checked_metadata(path) else {
            continue;
        };
        if meta.is_file() && meta.len() != 0 {
            groups
                .entry((name.to_owned(), meta.len()))
                .or_default()
                .push(path.to_owned());
        }
    }
    let mut result = HashMap::new();
    for group in groups.values_mut().filter(|group| group.len() > 1) {
        group.sort();
        group.dedup();
        let mut originals = HashMap::new();
        for path in group {
            cancel.check()?;
            let copy = filesystem::installer_digest(path, cancel);
            cancel.check()?;
            let Ok(Some(copy)) = copy else {
                continue;
            };
            if let Some(original) = originals.get(&copy.digest) {
                result.insert(path.clone(), Duplicate::new(original, &copy));
            } else {
                originals.insert(copy.digest, copy);
            }
        }
    }
    Ok(result)
}

struct AssessmentContext<'a> {
    rules: &'a RuleSet,
    protection: &'a Protection,
    options: &'a RecommendationOptions,
    cancel: CancelCheck<'a>,
}

struct Assessment {
    candidate: Option<(Recommendation, Option<Signature>)>,
    reasons: Vec<String>,
}

fn view_only(reason: impl Into<String>) -> Assessment {
    Assessment {
        candidate: None,
        reasons: vec![reason.into()],
    }
}

fn assess(
    path: &Path,
    context: &AssessmentContext<'_>,
    git: &mut git::Inspector,
    duplicate: Option<&Duplicate>,
    scan: Option<&ScannedCandidate>,
) -> io::Result<Assessment> {
    let AssessmentContext {
        rules,
        protection,
        options,
        cancel,
    } = *context;
    cancel.check()?;
    if let Some(reason) = protection.exclusion(path, None) {
        return Ok(view_only(reason));
    }
    let metadata = match checked_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) => return Ok(view_only(format!("Cannot verify the path. {error}"))),
    };
    let Some((rule, confidence)) = rules.enabled().find_map(|rule| {
        rule.matches(path, &metadata, &options.home, duplicate.is_some())
            .map(|confidence| (rule, confidence))
    }) else {
        return Ok(view_only(
            "No enabled cleanup rule matches this path and its sentinels.",
        ));
    };
    if let Some(reason) = protection.exclusion(path, Some(rule)) {
        return Ok(view_only(reason));
    }

    let mut reasons = vec![format!("Matches {} ({}).", rule.name, rule.id)];
    let mut last_activity = metadata.mtime();
    let mut locked = false;
    if rule.id == "generic-build" && !options.allow_generic_builds {
        reasons.push("This build directory has no recognized sentinel. Generic builds are view-only by default.".into());
        locked = true;
    }
    if protection.in_trash(path) {
        reasons
            .push("Already in Trash. In Heft, use History to empty selected items that Heft moved and verified.".into());
        locked = true;
    }
    if scan.is_some_and(|scan| !scan.complete || scan.dataless) {
        reasons.push(
            "The scan did not verify all of this candidate or it is a cloud placeholder.".into(),
        );
        locked = true;
    }
    let artifact = match filesystem::artifact(path, &metadata, cancel) {
        Ok(artifact) => {
            last_activity = last_activity.max(artifact.activity);
            Some(artifact)
        }
        Err(error) => {
            reasons.push(format!("Cannot verify the candidate's files. {error}"));
            locked = true;
            None
        }
    };

    cancel.check()?;
    let git_evidence = if artifact.is_some() {
        git.inspect(path, cancel)
    } else {
        git::Evidence {
            state: GitSafety::Unknown,
            root: None,
            activity: 0,
            details: Vec::new(),
            signature: None,
        }
    };
    cancel.check()?;
    if matches!(git_evidence.state, GitSafety::Dirty | GitSafety::Unknown) {
        locked = true;
    }
    reasons.extend(git_evidence.details);
    last_activity = last_activity.max(git_evidence.activity);
    let local_project = (rule.git_scope != GitScope::None)
        .then(|| path.parent())
        .flatten();
    let git_project = git_evidence.root.as_deref();
    let project = git_project.or(local_project);
    for activity_root in project.into_iter().chain(
        local_project.filter(|root| project != Some(*root) && rule.git_scope == GitScope::Project),
    ) {
        if locked {
            break;
        }
        match filesystem::project_activity(activity_root, path, rules, &options.home, cancel) {
            Ok(activity) => last_activity = last_activity.max(activity),
            Err(error) => {
                reasons.push(format!("Project activity could not be verified. {error}"));
                locked = true;
            }
        }
    }
    cancel.check()?;
    let staleness = staleness_factor(current_timestamp(), last_activity, rule.requires_idle_days);
    if staleness == 0.0 {
        reasons.push(format!(
            "The candidate or project has activity within the last {} days.",
            rule.requires_idle_days
        ));
        locked = true;
    }

    let (in_use, usage_reasons) = if locked {
        (InUse::NotChecked, Vec::new())
    } else {
        in_use::inspect(path, metadata.is_dir(), project, cancel)
    };
    cancel.check()?;
    reasons.extend(usage_reasons);
    locked |= matches!(in_use, InUse::InUse | InUse::Unknown);
    let cross_volume = protection.cross_volume(&metadata);
    if cross_volume {
        reasons
            .push("This item is on a different volume. Moving it to Trash may copy data.".into());
    }
    if rule.rebuild_cost == RebuildCost::Hours {
        reasons.push("Rebuilding this artifact can take hours.".into());
    }
    if !rule.regenerable {
        reasons.push("This rule cannot guarantee that the files can be recreated.".into());
    }
    if let Some(duplicate) = duplicate.filter(|_| rule.needs_duplicate()) {
        reasons.push(format!(
            "Verified matching installer at {}.",
            duplicate.path.display()
        ));
    }
    let state = if locked {
        RecommendationState::Locked
    } else if confidence != Confidence::High
        || rule.rebuild_cost == RebuildCost::Hours
        || !rule.regenerable
        || cross_volume
    {
        RecommendationState::NeedsExtraConfirm
    } else {
        RecommendationState::Ready
    };

    let alloc_bytes = scan
        .map(|scan| scan.alloc_bytes)
        .or_else(|| artifact.as_ref().map(|artifact| artifact.bytes))
        .unwrap_or(0);
    let item = Recommendation {
        id: 0,
        path: path.to_owned(),
        rule_id: rule.id.clone(),
        category: rule.category,
        alloc_bytes,
        reclaim_estimate_bytes: alloc_bytes,
        confidence,
        rebuild_cost: rule.rebuild_cost,
        rebuild_hint: rule.rebuild_hint.clone(),
        last_activity,
        git: git_evidence.state,
        in_use,
        score: score(alloc_bytes, staleness, confidence, rule.rebuild_cost),
        state,
        reasons: reasons.clone(),
        identity: FileIdentity::from(&metadata),
    };
    let signature = artifact.map(|artifact| Signature {
        rule: rule.clone(),
        duplicate: duplicate.filter(|_| rule.needs_duplicate()).cloned(),
        artifact,
        git_signature: git_evidence.signature,
    });
    Ok(Assessment {
        candidate: Some((item, signature)),
        reasons,
    })
}

fn current_timestamp() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |duration| duration.as_secs() as i64)
}

fn staleness_factor(now: i64, activity: i64, idle_days: u32) -> f64 {
    let age_in_days = now.saturating_sub(activity).max(0) as f64 / 86_400.0;
    if age_in_days < f64::from(idle_days) {
        return 0.0;
    }
    (1.0 + (age_in_days - f64::from(idle_days)) / f64::from(idle_days.max(1))).min(4.0)
}

fn score(bytes: u64, staleness: f64, confidence: Confidence, cost: RebuildCost) -> f64 {
    let confidence = match confidence {
        Confidence::High => 1.0,
        Confidence::Medium => 0.5,
        Confidence::Low => 0.1,
    };
    let penalty = match cost {
        RebuildCost::Instant => 1.0,
        RebuildCost::Minutes => 1.2,
        RebuildCost::Hours => 3.0,
        RebuildCost::Manual => 2.0,
    };
    bytes as f64 * staleness * confidence / penalty
}

#[cfg(test)]
mod scoring_tests {
    use super::*;

    #[test]
    fn idle_ramp_and_rebuild_penalties() {
        let day = 86_400;
        assert_eq!(staleness_factor(7 * day - 1, 0, 7), 0.0);
        assert_eq!(staleness_factor(7 * day, 0, 7), 1.0);
        assert_eq!(staleness_factor(14 * day, 0, 7), 2.0);
        assert_eq!(staleness_factor(100 * day, 0, 7), 4.0);
        assert!(
            score(10_000, 2.0, Confidence::High, RebuildCost::Minutes)
                > score(10_000, 2.0, Confidence::High, RebuildCost::Hours)
        );
        assert!(
            score(10_000, 2.0, Confidence::Medium, RebuildCost::Minutes)
                > score(10_000, 2.0, Confidence::Low, RebuildCost::Minutes)
        );
    }
}
