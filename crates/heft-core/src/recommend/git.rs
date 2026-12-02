use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::fs;
use std::io;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;
use std::time::Duration;

use sha2::{Digest, Sha256};

use crate::scan::darwin::is_dataless;

use super::{CancelCheck, GitSafety, metadata_fingerprint, process};

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct Evidence {
    pub state: GitSafety,
    pub root: Option<PathBuf>,
    pub activity: i64,
    pub details: Vec<String>,
    pub signature: Option<[u8; 32]>,
}

struct Repository {
    signature: Sha256,
    activity: i64,
    status: Vec<u8>,
    details: Vec<String>,
}

#[derive(Default)]
pub(super) struct Inspector {
    repositories: HashMap<PathBuf, Result<Repository, String>>,
}

impl Inspector {
    pub fn inspect(&mut self, candidate: &Path, cancel: CancelCheck<'_>) -> Evidence {
        let root = match owning_worktree(candidate) {
            Ok(Some(root)) => root,
            Ok(None) => {
                return Evidence {
                    state: GitSafety::NotARepo,
                    root: None,
                    activity: 0,
                    details: vec![],
                    signature: Some([0; 32]),
                };
            }
            Err(error) => return unknown(None, error.to_string()),
        };
        let relative = match candidate.strip_prefix(&root) {
            Ok(relative) if !relative.as_os_str().is_empty() => relative,
            _ => return unknown(Some(root), "Candidate is a worktree root.".into()),
        };

        match tracked(cancel, &root, relative) {
            Ok(true) => {
                return Evidence {
                    state: GitSafety::Dirty,
                    root: Some(root),
                    activity: 0,
                    details: vec!["Git tracks one or more paths inside this candidate.".into()],
                    signature: None,
                };
            }
            Ok(false) => {}
            Err(error) => return unknown(Some(root), error),
        }
        let mut ignore_path = OsString::from("./");
        ignore_path.push(relative);
        let ignored = match git(
            cancel,
            &root,
            [
                OsStr::new("check-ignore"),
                OsStr::new("-q"),
                OsStr::new("--"),
                ignore_path.as_os_str(),
            ],
        ) {
            Ok(output) if output.status.success() && output.stderr.is_empty() => true,
            Ok(output) if output.status.code() == Some(1) && output.stderr.is_empty() => false,
            Ok(output) => return unknown(Some(root), output_error(&output)),
            Err(error) => return unknown(Some(root), error),
        };

        let repository = match self
            .repositories
            .entry(root.clone())
            .or_insert_with(|| repository(cancel, &root))
        {
            Ok(repository) => repository,
            Err(message) => return unknown(Some(root), message.clone()),
        };
        let dirty_elsewhere = repository.status.split(|byte| *byte == 0).any(|line| {
            let Some(path) = line.get(3..).filter(|_| line.get(2) == Some(&b' ')) else {
                return false;
            };
            let status_path = Path::new(OsStr::from_bytes(path));
            !status_path.starts_with(relative)
        });
        let mut signature = repository.signature.clone();
        signature.update([u8::from(ignored)]);
        let mut details = repository.details.clone();
        details.push(if ignored {
            "Git ignores this artifact and tracks no files inside it.".into()
        } else {
            "Git tracks no files inside this artifact.".into()
        });
        if dirty_elsewhere {
            details.push("Git reports changes elsewhere in the worktree.".into());
        }
        Evidence {
            state: if dirty_elsewhere {
                GitSafety::DirtyElsewhere
            } else {
                GitSafety::Clean
            },
            root: Some(root),
            activity: repository.activity,
            details,
            signature: Some(signature.finalize().into()),
        }
    }
}

fn unknown(root: Option<PathBuf>, reason: String) -> Evidence {
    Evidence {
        state: GitSafety::Unknown,
        root,
        activity: 0,
        signature: None,
        details: vec![format!("Git safety could not be verified. {reason}")],
    }
}

fn owning_worktree(candidate: &Path) -> io::Result<Option<PathBuf>> {
    for parent in candidate.parent().into_iter().flat_map(Path::ancestors) {
        match fs::symlink_metadata(parent.join(".git")) {
            Ok(meta) if is_dataless(&meta) => {
                return Err(io::Error::other("Git metadata is a cloud placeholder."));
            }
            Ok(meta) if meta.is_file() || meta.is_dir() => return Ok(Some(parent.to_owned())),
            Ok(_) => return Err(io::Error::other("Unsupported Git metadata at an ancestor.")),
            Err(error) if error.kind() == io::ErrorKind::NotFound => (),
            Err(error) => return Err(error),
        }
    }
    Ok(None)
}

fn tracked(cancel: CancelCheck<'_>, root: &Path, relative: &Path) -> Result<bool, String> {
    // Ignore pathspec metacharacters in the disk path and guard case aliases
    // on case-insensitive APFS volumes.
    let mut pathspec = b":(top,icase,literal)".to_vec();
    pathspec.extend_from_slice(relative.as_os_str().as_bytes());
    let pathspec = OsString::from_vec(pathspec);
    let index = checked_git(
        cancel,
        root,
        ["ls-files", "--cached", "-z", "--"]
            .map(OsStr::new)
            .into_iter()
            .chain([pathspec.as_os_str()]),
    )?;
    if !index.is_empty() {
        return Ok(true);
    }
    let staged_deletions = checked_git(
        cancel,
        root,
        [
            "diff",
            "--cached",
            "--name-only",
            "--no-renames",
            "--no-ext-diff",
            "--no-textconv",
            "--diff-filter=D",
            "-z",
            "--",
        ]
        .map(OsStr::new)
        .into_iter()
        .chain([pathspec.as_os_str()]),
    )?;
    Ok(!staged_deletions.is_empty())
}

fn repository(cancel: CancelCheck<'_>, root: &Path) -> Result<Repository, String> {
    // Status can run a user-configured clean filter. A repository with any
    // such driver stays unknown because inspection may not execute its code.
    let filters = git(
        cancel,
        root,
        [
            "config",
            "--includes",
            "--name-only",
            "--get-regexp",
            "^filter\\.",
        ],
    )?;
    if filters.status.success() || filters.status.code() != Some(1) || !filters.stderr.is_empty() {
        return Err(
            "The repository uses a Git filter or its configuration could not be read.".into(),
        );
    }

    let directory = checked_git(cancel, root, ["rev-parse", "--absolute-git-dir"])?;
    let Some(directory) = directory.strip_suffix(b"\n") else {
        return Err("Git did not return a metadata path.".into());
    };
    let directory = Path::new(OsStr::from_bytes(directory));
    if !directory.is_absolute() {
        return Err("Git metadata path is not absolute.".into());
    }
    let mut signature = Sha256::new();
    signature.update(directory.as_os_str().as_bytes());
    let head = git(cancel, root, ["rev-parse", "--verify", "--quiet", "HEAD"])?;
    if !head.stderr.is_empty() || !matches!(head.status.code(), Some(0 | 1)) {
        return Err(output_error(&head));
    }
    signature.update(&head.stdout);
    let mut activity = 0;
    for name in ["HEAD", "index", "logs/HEAD"] {
        match fs::symlink_metadata(directory.join(name)) {
            Ok(meta) if meta.is_file() && !is_dataless(&meta) => {
                signature.update(metadata_fingerprint(&meta));
                activity = activity.max(meta.mtime());
            }
            Err(error) if name != "HEAD" && error.kind() == io::ErrorKind::NotFound => {
                signature.update([0]);
            }
            _ => return Err(format!("Could not inspect Git metadata: {name}.")),
        }
    }

    let mut details = Vec::new();
    if fs::symlink_metadata(root.join(".git")).is_ok_and(|meta| meta.is_file()) {
        let worktrees = checked_git(cancel, root, ["worktree", "list", "--porcelain", "-z"])?;
        let mut records = worktrees.split(|byte| *byte == 0);
        let Some(record) = records.find(|field| {
            field
                .strip_prefix(b"worktree ")
                .is_some_and(|path| Path::new(OsStr::from_bytes(path)) == root)
        }) else {
            return Err("Git did not list the linked worktree.".into());
        };
        signature.update(record);
        for field in records.take_while(|field| !field.is_empty()) {
            signature.update(field);
            for (flag, message) in [
                (
                    b"locked".as_slice(),
                    "Git marks this linked worktree as locked.",
                ),
                (
                    b"prunable".as_slice(),
                    "Git marks this linked worktree as prunable.",
                ),
                (
                    b"detached".as_slice(),
                    "This linked worktree has a detached HEAD.",
                ),
            ] {
                if field == flag
                    || field
                        .strip_prefix(flag)
                        .is_some_and(|rest| rest.starts_with(b" "))
                {
                    details.push(message.to_owned());
                }
            }
        }
    }

    let status = checked_git(
        cancel,
        root,
        [
            "status",
            "--porcelain=v1",
            "-z",
            "--no-renames",
            "--untracked-files=normal",
            "--ignore-submodules=all",
        ],
    )?;
    signature.update(&status);
    Ok(Repository {
        signature,
        activity,
        status,
        details,
    })
}

fn checked_git(
    cancel: CancelCheck<'_>,
    root: &Path,
    args: impl IntoIterator<Item = impl AsRef<OsStr>>,
) -> Result<Vec<u8>, String> {
    let output = git(cancel, root, args)?;
    if output.status.success() && output.stderr.is_empty() {
        Ok(output.stdout)
    } else {
        Err(output_error(&output))
    }
}

fn git(
    cancel: CancelCheck<'_>,
    root: &Path,
    args: impl IntoIterator<Item = impl AsRef<OsStr>>,
) -> Result<process::Output, String> {
    static GIT: OnceLock<Option<&'static Path>> = OnceLock::new();
    let executable = GIT
        .get_or_init(|| {
            [
                "/Library/Developer/CommandLineTools/usr/bin/git",
                "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
                "/usr/bin/git",
            ]
            .into_iter()
            .map(Path::new)
            .find(|path| path.is_file())
        })
        .ok_or_else(|| "Git is unavailable.".to_owned())?;
    let mut command = Command::new(executable);
    command
        .current_dir("/")
        .arg("-C")
        .arg(root)
        .args([
            "-c",
            "core.fsmonitor=false",
            "-c",
            "core.untrackedCache=false",
            "-c",
            "core.hooksPath=/dev/null",
            "-c",
            "core.precomposeUnicode=true",
        ])
        .args(args);
    process::run(&mut command, Duration::from_secs(3), cancel).map_err(|error| error.to_string())
}

fn output_error(output: &process::Output) -> String {
    let stderr = String::from_utf8_lossy(&output.stderr);
    if let Some(line) = stderr.lines().next().filter(|line| !line.is_empty()) {
        line.chars().take(240).collect()
    } else {
        format!("Git exited with {}.", output.status)
    }
}
