use std::collections::HashSet;
use std::fs::{self, Metadata, OpenOptions};
use std::io::{self, Read};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Component, Path, PathBuf};
use std::time::{Duration, Instant};

use sha2::{Digest, Sha256};

use crate::rules::{Category, Rule, RuleSet, open_regular};
use crate::scan::darwin::is_dataless;

use super::{CancelCheck, FileIdentity, NEVER_CANCEL, RecommendationOptions};

const SYSTEM_PATHS: &[&str] = &[
    "/System",
    "/usr",
    "/bin",
    "/sbin",
    "/private/etc",
    "/private/var/db",
    "/Volumes/.timemachine",
    "/Library/Developer/CoreSimulator",
];
const HOME_PATHS: &[&str] = &[
    "Library/Keychains",
    "Library/Mobile Documents",
    "Library/Messages",
    "Library/Mail",
    "Library/Photos",
    "Library/Application Support/AddressBook",
    "Library/Application Support/Heft",
    "Library/Developer/CoreSimulator",
    "Library/Containers/com.docker.docker",
    "Library/Group Containers/group.com.docker",
    ".colima",
    ".docker",
    ".lima",
    ".orbstack",
];
const PERSONAL: &[&str] = &["Documents", "Desktop", "Pictures", "Music", "Movies"];

pub(super) struct Protection {
    home: PathBuf,
    denied: Vec<PathBuf>,
    personal: Vec<PathBuf>,
    trash: Vec<PathBuf>,
    home_device: Option<u64>,
}

impl Protection {
    pub fn new(options: &RecommendationOptions) -> Self {
        let mut denied: Vec<_> = SYSTEM_PATHS.iter().map(PathBuf::from).collect();
        let mut personal = Vec::new();
        let mut trash = Vec::new();
        let mut homes = vec![options.home.clone()];
        if let Some(home) = std::env::var_os("HOME")
            .map(PathBuf::from)
            .filter(|home| home.is_absolute())
        {
            let home = fs::canonicalize(&home).unwrap_or(home);
            if home != options.home {
                homes.push(home);
            }
        }
        for home in homes {
            denied.extend(HOME_PATHS.iter().map(|path| home.join(path)));
            personal.extend(PERSONAL.iter().map(|path| home.join(path)));
            trash.push(home.join(".Trash"));
        }
        let manifest = Path::new(env!("CARGO_MANIFEST_DIR"));
        if let Some(repo) = manifest
            .parent()
            .and_then(Path::parent)
            .filter(|repo| repo.join(".git").exists())
        {
            denied.push(repo.to_owned());
        }
        denied.extend(
            options
                .ignored_paths
                .iter()
                .filter_map(|path| absolute_path(path).ok()),
        );
        Self {
            home: options.home.clone(),
            denied: denied
                .into_iter()
                .map(|path| comparison_path(&path))
                .collect(),
            personal: personal
                .into_iter()
                .map(|path| comparison_path(&path))
                .collect(),
            trash: trash
                .into_iter()
                .map(|path| comparison_path(&path))
                .collect(),
            home_device: fs::metadata(&options.home).ok().map(|meta| meta.dev()),
        }
    }

    pub fn exclusion(&self, path: &Path, rule: Option<&Rule>) -> Option<String> {
        if path
            .components()
            .any(|component| protected_component(component.as_os_str().as_bytes()))
        {
            return Some(
                "This path contains protected repository, photo library or backup data.".into(),
            );
        }
        let path = comparison_path(path);
        if let Some(denied) = self
            .denied
            .iter()
            .find(|denied| path.starts_with(denied) || denied.starts_with(&path))
        {
            return Some(format!(
                "The path is under or contains a protected path: {}.",
                denied.display()
            ));
        }
        if let Some(personal) = self
            .personal
            .iter()
            .find(|parent| path.starts_with(parent) || parent.starts_with(&path))
        {
            let is_development_artifact = rule.is_some_and(|rule| {
                matches!(
                    rule.category,
                    Category::DevBuild | Category::DevDeps | Category::DevVenv
                ) && rule.regenerable
                    && rule.id != "generic-build"
            });
            if personal.starts_with(&path) || (rule.is_some() && !is_development_artifact) {
                return Some(
                    "Only recognized development artifacts inside personal folders are eligible."
                        .into(),
                );
            }
        }
        None
    }

    pub fn in_trash(&self, path: &Path) -> bool {
        let path = comparison_path(path);
        self.trash
            .iter()
            .any(|trash| path.starts_with(trash) || trash.starts_with(&path))
    }

    pub fn cross_volume(&self, meta: &Metadata) -> bool {
        self.home_device != Some(meta.dev())
    }

    pub fn in_downloads(&self, path: &Path) -> bool {
        path.starts_with(self.home.join("Downloads"))
    }
}

fn comparison_path(path: &Path) -> PathBuf {
    let bytes = path.as_os_str().as_bytes().to_ascii_lowercase();
    PathBuf::from(std::ffi::OsString::from_vec(bytes))
}

fn protected_component(name: &[u8]) -> bool {
    name.eq_ignore_ascii_case(b".git")
        || name.eq_ignore_ascii_case(b"backups.backupdb")
        || name.eq_ignore_ascii_case(b".timemachine")
        || ends_with_ignore_ascii_case(name, b".photoslibrary")
}

fn ends_with_ignore_ascii_case(bytes: &[u8], suffix: &[u8]) -> bool {
    bytes
        .len()
        .checked_sub(suffix.len())
        .is_some_and(|start| bytes[start..].eq_ignore_ascii_case(suffix))
}

pub(super) fn absolute_path(path: &Path) -> io::Result<PathBuf> {
    let path = std::path::absolute(path)?;
    if path
        .components()
        .any(|component| matches!(component, Component::ParentDir))
    {
        return Err(io::Error::other("Parent components are not allowed."));
    }
    for alias in ["/var", "/tmp", "/etc"] {
        if path.starts_with(alias) && path != Path::new(alias) {
            return Ok(Path::new("/private").join(path.strip_prefix("/").expect("absolute path")));
        }
    }
    Ok(path)
}

pub(super) fn checked_metadata(path: &Path) -> io::Result<Metadata> {
    if !path.is_absolute()
        || path.to_str().is_none()
        || path
            .components()
            .any(|component| matches!(component, Component::ParentDir))
    {
        return Err(io::Error::other(
            "Expected an absolute, UTF-8 path without parent components.",
        ));
    }
    // Event-only opens do not read file contents. O_NOFOLLOW_ANY excludes
    // symlinks at every path component, including ancestors.
    let handle = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_EVTONLY | libc::O_NONBLOCK | libc::O_NOFOLLOW_ANY)
        .open(path)?;
    let metadata = handle.metadata()?;
    if is_dataless(&metadata) {
        return Err(io::Error::other("The path is a cloud placeholder."));
    }
    if !metadata.is_dir() && !metadata.is_file() {
        return Err(io::Error::other("Expected an ordinary file or directory."));
    }
    Ok(metadata)
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct Artifact {
    digest: [u8; 32],
    pub bytes: u64,
    pub activity: i64,
}

pub(super) fn artifact(
    path: &Path,
    metadata: &Metadata,
    cancel: CancelCheck<'_>,
) -> io::Result<Artifact> {
    cancel.check()?;
    if path.parent().is_some_and(|parent| {
        fs::symlink_metadata(parent).is_ok_and(|meta| meta.dev() != metadata.dev())
    }) {
        return Err(io::Error::other("The candidate is a volume mount point."));
    }
    let mut walk = ArtifactWalk {
        cancel,
        hash: Sha256::new(),
        device: metadata.dev(),
        bytes: 0,
        activity: i64::MIN,
        hard_links: HashSet::new(),
        deadline: Instant::now() + Duration::from_secs(12),
    };
    walk.visit(path, metadata)?;
    let current = checked_metadata(path)?;
    if metadata_fingerprint(&current) != metadata_fingerprint(metadata) {
        return Err(io::Error::other("The candidate changed during inspection."));
    }
    Ok(Artifact {
        digest: walk.hash.finalize().into(),
        bytes: walk.bytes,
        activity: walk.activity,
    })
}

struct ArtifactWalk<'a> {
    cancel: CancelCheck<'a>,
    hash: Sha256,
    device: u64,
    bytes: u64,
    activity: i64,
    hard_links: HashSet<u64>,
    deadline: Instant,
}

impl ArtifactWalk<'_> {
    fn visit(&mut self, path: &Path, meta: &Metadata) -> io::Result<()> {
        self.cancel.check()?;
        if Instant::now() >= self.deadline {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "The candidate tree took too long to verify.",
            ));
        }
        if meta.dev() != self.device {
            return Err(io::Error::other(
                "The candidate contains a volume mount point.",
            ));
        }
        if is_dataless(meta) {
            return Err(io::Error::other(format!(
                "The candidate contains a cloud placeholder at {}.",
                path.display()
            )));
        }
        if !meta.is_file() && !meta.is_dir() && !meta.is_symlink() {
            return Err(io::Error::other(
                "The candidate contains a socket or other special file.",
            ));
        }
        let name = path.file_name().unwrap_or_default().as_bytes();
        self.hash.update((name.len() as u64).to_le_bytes());
        self.hash.update(name);
        self.hash.update(metadata_fingerprint(meta));
        self.activity = self.activity.max(meta.mtime());

        if !(meta.is_file() && meta.nlink() > 1 && !self.hard_links.insert(meta.ino())) {
            self.bytes = self.bytes.saturating_add(meta.blocks().saturating_mul(512));
        }
        if meta.is_dir() {
            let mut children = Vec::new();
            for entry in fs::read_dir(path)? {
                self.cancel.check()?;
                children.push(entry?);
            }
            children.sort_unstable_by_key(|entry| entry.file_name());
            for child in children {
                self.cancel.check()?;
                let child_path = child.path();
                let name = child.file_name();
                if protected_component(name.as_bytes()) {
                    return Err(io::Error::other(format!(
                        "The candidate contains protected data at {}.",
                        child_path.display()
                    )));
                }
                self.visit(&child_path, &fs::symlink_metadata(&child_path)?)?;
            }
            if metadata_fingerprint(&fs::symlink_metadata(path)?) != metadata_fingerprint(meta) {
                return Err(io::Error::other("The directory changed during inspection."));
            }
        }
        self.hash.update([0xff]);
        Ok(())
    }
}

pub(super) fn metadata_fingerprint(meta: &Metadata) -> [u8; 80] {
    let mut bytes = [0; 80];
    for (chunk, value) in bytes.chunks_exact_mut(8).zip([
        meta.dev(),
        meta.ino(),
        u64::from(meta.mode()),
        meta.len(),
        meta.mtime() as u64,
        meta.mtime_nsec() as u64,
        meta.ctime() as u64,
        meta.ctime_nsec() as u64,
        meta.blocks(),
        meta.nlink(),
    ]) {
        chunk.copy_from_slice(&value.to_le_bytes());
    }
    bytes
}

pub(super) fn project_activity(
    root: &Path,
    candidate: &Path,
    rules: &RuleSet,
    home: &Path,
    cancel: CancelCheck<'_>,
) -> io::Result<i64> {
    let deadline = Instant::now() + Duration::from_secs(2);
    let mut pending = vec![(root.to_owned(), 0)];
    let mut newest = i64::MIN;
    let root_device = checked_metadata(root)?.dev();
    while let Some((directory, depth)) = pending.pop() {
        cancel.check()?;
        for child in fs::read_dir(directory)? {
            cancel.check()?;
            if Instant::now() >= deadline {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "The project activity check timed out.",
                ));
            }
            let child = child?;
            let path = child.path();
            if path == candidate || protected_component(child.file_name().as_bytes()) {
                continue;
            }
            let metadata = fs::symlink_metadata(&path)?;
            if metadata.dev() != root_device {
                continue;
            }
            if metadata.is_file() {
                newest = newest.max(metadata.mtime());
            } else if depth < 2
                && metadata.is_dir()
                && !rules
                    .enabled()
                    .any(|rule| rule.matches(&path, &metadata, home, false).is_some())
            {
                if is_dataless(&metadata) {
                    return Err(io::Error::other(format!(
                        "The project contains a cloud placeholder directory at {}.",
                        path.display()
                    )));
                }
                pending.push((path, depth + 1));
            }
        }
    }
    Ok(newest)
}

pub(super) struct InstallerDigest {
    path: PathBuf,
    pub digest: [u8; 32],
    identity: FileIdentity,
}

pub(super) fn download_peers(candidate: &Path, downloads: &Path) -> io::Result<Vec<PathBuf>> {
    let meta = checked_metadata(downloads)?;
    let deadline = Instant::now() + Duration::from_secs(2);
    let mut pending = vec![downloads.to_owned()];
    let mut peers = Vec::new();
    while let Some(directory) = pending.pop() {
        for entry in fs::read_dir(directory)? {
            if Instant::now() >= deadline {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "Downloads inspection timed out.",
                ));
            }
            let entry = entry?;
            let path = entry.path();
            let child = fs::symlink_metadata(&path)?;
            if child.dev() != meta.dev()
                || is_dataless(&child)
                || protected_component(entry.file_name().as_bytes())
            {
                continue;
            }
            if child.is_dir() {
                pending.push(path);
            } else if child.is_file()
                && Some(entry.file_name().as_os_str()) == candidate.file_name()
            {
                peers.push(path);
            }
        }
    }
    Ok(peers)
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct Duplicate {
    pub path: PathBuf,
    digest: [u8; 32],
    original_identity: FileIdentity,
}

impl Duplicate {
    pub fn new(original: &InstallerDigest, candidate: &InstallerDigest) -> Self {
        Self {
            path: original.path.clone(),
            digest: candidate.digest,
            original_identity: original.identity,
        }
    }
}

pub(super) fn duplicate(
    candidate: &Path,
    original: &Path,
    protection: &Protection,
) -> Option<Duplicate> {
    if candidate == original
        || candidate.file_name() != original.file_name()
        || !protection.in_downloads(original)
        || protection.exclusion(original, None).is_some()
    {
        return None;
    }
    let original = installer_digest(original, NEVER_CANCEL).ok().flatten()?;
    let candidate = installer_digest(candidate, NEVER_CANCEL).ok().flatten()?;
    (original.digest == candidate.digest).then(|| Duplicate::new(&original, &candidate))
}

pub(super) fn installer_digest(
    path: &Path,
    cancel: CancelCheck<'_>,
) -> io::Result<Option<InstallerDigest>> {
    cancel.check()?;
    let metadata = checked_metadata(path)?;
    if !metadata.is_file() || metadata.len() == 0 {
        return Ok(None);
    }
    let mut file = open_regular(path)?;
    if metadata_fingerprint(&file.metadata()?) != metadata_fingerprint(&metadata) {
        return Ok(None);
    }
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut hash = Sha256::new();
    let mut buffer = [0; 64 * 1024];
    loop {
        cancel.check()?;
        if Instant::now() >= deadline {
            return Ok(None);
        }
        let length = file.read(&mut buffer)?;
        if length == 0 {
            break;
        }
        hash.update(&buffer[..length]);
    }
    if metadata_fingerprint(&file.metadata()?) != metadata_fingerprint(&metadata) {
        return Ok(None);
    }
    Ok(Some(InstallerDigest {
        path: path.to_owned(),
        digest: hash.finalize().into(),
        identity: FileIdentity::from(&metadata),
    }))
}
