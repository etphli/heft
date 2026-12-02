use std::fs::{self, File, FileTimes};
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, SystemTime};

use heft_core::recommend::{
    GitSafety, InUse, Recommendation, RecommendationOptions, RecommendationSnapshot,
    RecommendationState, RevalidationError, explain_path, recommendations,
};
use heft_core::rules::{Confidence, RuleSet};
use heft_core::scan::{ScanOptions, scan};
use tempfile::TempDir;

struct Fixture {
    _directory: TempDir,
    home: PathBuf,
    options: RecommendationOptions,
}

impl Fixture {
    fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let home = directory.path().canonicalize().unwrap();
        Self {
            _directory: directory,
            options: RecommendationOptions::new(home.clone()),
            home,
        }
    }

    fn write(&self, name: &str, contents: &str) -> PathBuf {
        let path = self.home.join(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(&path, contents).unwrap();
        path
    }

    fn rules(&self, id: &str, contents: &str) -> RuleSet {
        self.write(
            &format!("Library/Application Support/Heft/rules.d/{id}.toml"),
            contents,
        );
        RuleSet::load(&self.home)
    }

    fn snapshot(&self, root: &Path, rules: &RuleSet) -> RecommendationSnapshot {
        let tree = scan(&[root.to_owned()], ScanOptions::default()).unwrap();
        recommendations(&tree, rules, &self.options)
    }

    fn rust_project(&self) -> PathBuf {
        self.write("project/Cargo.toml", "[workspace]");
        self.write("project/target/debug/cache", "output");
        self.home.join("project")
    }
}

fn item<'a>(snapshot: &'a RecommendationSnapshot, path: &Path) -> &'a Recommendation {
    snapshot
        .items()
        .iter()
        .find(|item| item.path == path)
        .unwrap_or_else(|| {
            panic!(
                "Missing recommendation for {}: {:?}",
                path.display(),
                snapshot.items()
            );
        })
}

fn no_idle_rules(fixture: &Fixture) -> RuleSet {
    let text = include_str!("../../../rules/builtin/rust-target.toml");
    fixture.rules(
        "rust-target",
        &text.replace("requires_idle_days = 7", "requires_idle_days = 0"),
    )
}

fn git(root: &Path, args: &[&str]) {
    let output = Command::new("/usr/bin/git")
        .env_clear()
        .env("PATH", "/usr/bin:/bin")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .current_dir(root)
        .args([
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=fixture@example.test",
        ])
        .args(args)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{args:?}: {}",
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn known_artifacts_match_and_unknown_paths_stay_view_only() {
    let fixture = Fixture::new();
    fixture.write("demo/Cargo.toml", "[workspace]");
    fixture.write("demo/target/debug/example", "artifact");
    fixture.write("demo/build/example", "source or output, unknown");
    fixture.write("demo/other/example", "unknown");
    fixture.write("gn/out/args.gn", "is_debug = false");
    fixture.write("node/package.json", r#"{"scripts":{"build":"tool build"}}"#);
    fixture.write("node/dist/bundle.js", "bundle");
    fixture.write("node/node_modules/lib/index.js", "dependency");
    fixture.write("python/env/pyvenv.cfg", "home = /usr/bin");
    let snapshot = fixture.snapshot(&fixture.home, &RuleSet::builtin());
    let rules = snapshot
        .items()
        .iter()
        .map(|item| item.rule_id.as_str())
        .collect::<std::collections::BTreeSet<_>>();
    assert_eq!(
        rules,
        [
            "chromium-style-build",
            "generic-build",
            "js-dist",
            "node-modules",
            "python-venv",
            "rust-target"
        ]
        .into()
    );
    let generic = item(&snapshot, &fixture.home.join("demo/build"));
    assert_eq!(generic.state, RecommendationState::Locked);
    assert!(
        generic
            .reasons
            .iter()
            .any(|reason| reason.contains("sentinel"))
    );
    assert_eq!(
        item(&snapshot, &fixture.home.join("python/env")).confidence,
        Confidence::Medium
    );
    assert_eq!(
        item(&snapshot, &fixture.home.join("node/node_modules")).confidence,
        Confidence::Medium
    );
}

#[test]
fn deny_list_survives_rules_aliases_and_nested_repositories() {
    let fixture = Fixture::new();
    fixture.write("Library/Mail/work/Cargo.toml", "");
    fixture.write("Library/Mail/work/target/cache", "mail");
    fixture.write("Pictures/sample.PHOTOSLIBRARY/Cargo.toml", "");
    fixture.write("Pictures/sample.PHOTOSLIBRARY/target/cache", "photo");
    fixture.write("project/target/vendor/.GiT/config", "nested repo");
    fixture.write("project/Cargo.toml", "");
    fixture.write("Documents/valid/Cargo.toml", "");
    fixture.write("Documents/valid/target/cache", "ordinary artifact");
    std::os::unix::fs::symlink(
        fixture.home.join("Library/Mail"),
        fixture.home.join("mail-alias"),
    )
    .unwrap();
    let rules = no_idle_rules(&fixture);
    let snapshot = fixture.snapshot(&fixture.home, &rules);
    assert_eq!(snapshot.items().len(), 2);
    let nested = item(&snapshot, &fixture.home.join("project/target"));
    assert_eq!(nested.state, RecommendationState::Locked);
    assert!(
        nested
            .reasons
            .iter()
            .any(|reason| reason.contains("protected data"))
    );
    let artifact = fixture.home.join("Documents/valid/target");
    assert_eq!(item(&snapshot, &artifact).state, RecommendationState::Ready);

    for path in ["/System", "/usr/local", "/private/var/db", "/bin", "/sbin"]
        .map(PathBuf::from)
        .into_iter()
        .chain([
            fixture.home.join("Library/Mail/work/target"),
            fixture.home.join("Pictures/sample.PHOTOSLIBRARY/target"),
            fixture.home.join("mail-alias/work/target"),
        ])
    {
        assert!(
            explain_path(&path, &rules, &fixture.options)
                .recommendation
                .is_none(),
            "{}",
            path.display()
        );
    }
}

#[test]
fn tracked_artifacts_and_staged_removals_are_locked_in_linked_worktree() {
    let fixture = Fixture::new();
    let project = fixture.rust_project();
    git(&project, &["init", "-q"]);
    git(&project, &["add", "Cargo.toml", "target/debug/cache"]);
    git(&project, &["commit", "-qm", "fixture"]);
    let worktree = fixture.home.join("linked");
    git(
        &project,
        &[
            "worktree",
            "add",
            "-q",
            "--detach",
            worktree.to_str().unwrap(),
        ],
    );
    let rules = no_idle_rules(&fixture);
    let target = worktree.join("target");
    for stage_removal in [false, true] {
        if stage_removal {
            git(&worktree, &["rm", "-q", "--cached", "target/debug/cache"]);
        }
        let snapshot = fixture.snapshot(&worktree, &rules);
        let artifact = item(&snapshot, &target);
        assert_eq!(artifact.state, RecommendationState::Locked);
        assert_eq!(artifact.git, GitSafety::Dirty);
        assert!(
            artifact
                .reasons
                .iter()
                .any(|reason| reason.contains("Git tracks"))
        );
        assert_eq!(
            snapshot.revalidate(artifact.id, true, &rules),
            Err(RevalidationError::Locked)
        );
    }
}

#[test]
fn idle_ignored_artifact_in_linked_worktree_can_be_revalidated() {
    let fixture = Fixture::new();
    let project = fixture.rust_project();
    fixture.write("project/.gitignore", "target/\n");
    git(&project, &["init", "-q"]);
    git(&project, &["add", "Cargo.toml", ".gitignore"]);
    git(&project, &["commit", "-qm", "fixture"]);
    let worktree = fixture.home.join("linked");
    git(
        &project,
        &[
            "worktree",
            "add",
            "-q",
            "--detach",
            worktree.to_str().unwrap(),
        ],
    );
    let target = worktree.join("target");
    fixture.write("linked/target/debug/cache", "ignored cache");
    fixture.write("linked/notes.txt", "untracked only outside target");
    let rules = no_idle_rules(&fixture);
    let snapshot = fixture.snapshot(&worktree, &rules);
    let artifact = item(&snapshot, &target);
    assert_eq!(
        artifact.state,
        RecommendationState::Ready,
        "{:?}",
        artifact.reasons
    );
    assert_eq!(artifact.git, GitSafety::DirtyElsewhere);
    assert!(
        artifact
            .reasons
            .iter()
            .any(|reason| reason.contains("detached HEAD"))
    );
    assert_eq!(
        snapshot
            .revalidate(artifact.id, false, &rules)
            .unwrap()
            .path,
        target
    );
    git(&worktree, &["add", "-f", "target/debug/cache"]);
    assert!(matches!(
        snapshot.revalidate(artifact.id, true, &rules),
        Err(RevalidationError::Changed(_))
    ));
}

#[test]
fn lsof_locks_open_files_and_rechecks_before_use() {
    let fixture = Fixture::new();
    let project = fixture.rust_project();
    let target = project.join("target");
    let rules = no_idle_rules(&fixture);
    let snapshot = fixture.snapshot(&project, &rules);
    let before = item(&snapshot, &target);
    assert_eq!(
        before.state,
        RecommendationState::Ready,
        "{:?}",
        before.reasons
    );
    let file = File::open(target.join("debug/cache")).unwrap();
    let after = fixture.snapshot(&project, &rules);
    let held = item(&after, &target);
    assert_eq!(held.state, RecommendationState::Locked);
    assert_eq!(held.in_use, InUse::InUse);
    assert!(
        held.reasons
            .iter()
            .any(|reason| reason.contains("In use by"))
    );
    let error = snapshot.revalidate(before.id, true, &rules).unwrap_err();
    assert!(error.to_string().contains("In use by"), "{error}");
    drop(file);
    assert!(snapshot.revalidate(before.id, false, &rules).is_ok());
}

#[test]
fn revalidation_rejects_rule_changes_content_changes_and_replacement() {
    let fixture = Fixture::new();
    let project = fixture.rust_project();
    let target = project.join("target");
    let rules = no_idle_rules(&fixture);
    let snapshot = fixture.snapshot(&project, &rules);
    let id = item(&snapshot, &target).id;
    let other_snapshot = fixture.snapshot(&project, &rules);
    assert_eq!(
        other_snapshot.revalidate(id, true, &rules),
        Err(RevalidationError::NotInSnapshot)
    );
    assert!(snapshot.revalidate(id, false, &rules).is_ok());
    // Changing a rule rejects the old selection even when its match remains the same.
    let mut disabled = rules.clone();
    disabled.disable("rust-target");
    assert!(matches!(
        snapshot.revalidate(id, true, &disabled),
        Err(RevalidationError::Changed(_))
    ));
    let cache = target.join("debug/cache");
    fs::write(&cache, "edited").unwrap();
    assert!(matches!(
        snapshot.revalidate(id, false, &rules),
        Err(RevalidationError::Changed(_))
    ));
    fs::rename(&target, project.join("previous-target")).unwrap();
    fixture.write("project/target/debug/cache", "new artifact");
    let error = snapshot.revalidate(id, true, &rules).unwrap_err();
    assert!(error.to_string().contains("inode"), "{error}");
}

#[test]
fn recent_project_mtime_locks_an_old_artifact() {
    let fixture = Fixture::new();
    let project = fixture.rust_project();
    let target = project.join("target");
    let old = SystemTime::now() - Duration::from_secs(90 * 86_400);
    for path in [&target, &target.join("debug"), &target.join("debug/cache")] {
        File::open(path)
            .unwrap()
            .set_times(FileTimes::new().set_modified(old))
            .unwrap();
    }
    let snapshot = fixture.snapshot(&project, &RuleSet::builtin());
    let artifact = item(&snapshot, &target);
    assert_eq!(artifact.state, RecommendationState::Locked);
    assert_eq!(artifact.score, 0.0);
    assert!(
        artifact
            .reasons
            .iter()
            .any(|reason| reason.contains("activity within"))
    );
}

#[test]
fn duplicate_installer_needs_confirmation_and_a_verified_remaining_copy() {
    let fixture = Fixture::new();
    fixture.write("Downloads/a/installer.dmg", "same contents");
    let duplicate = fixture.write("Downloads/b/installer.dmg", "same contents");
    fixture.write("Downloads/c/installer.dmg", "diff contents");
    let rules = RuleSet::builtin();
    let snapshot = fixture.snapshot(&fixture.home.join("Downloads"), &rules);
    assert_eq!(snapshot.items().len(), 1);
    let artifact = item(&snapshot, &duplicate);
    assert_eq!(artifact.rule_id, "duplicate-installers");
    assert_eq!(artifact.state, RecommendationState::NeedsExtraConfirm);
    assert_eq!(
        explain_path(&duplicate, &rules, &fixture.options)
            .matched_rule_id
            .as_deref(),
        Some("duplicate-installers")
    );
    assert_eq!(
        snapshot.revalidate(artifact.id, false, &rules),
        Err(RevalidationError::ConfirmationRequired)
    );
    assert!(snapshot.revalidate(artifact.id, true, &rules).is_ok());
    fixture.write("Downloads/a/installer.dmg", "changed copy");
    assert!(matches!(
        snapshot.revalidate(artifact.id, true, &rules),
        Err(RevalidationError::Changed(_))
    ));
}

#[test]
fn current_project_tool_locks_an_artifact_from_a_nested_working_directory() {
    let fixture = Fixture::new();
    let project = fixture.rust_project();
    fixture.write("project/src/marker", "");
    // The system make launcher may still be selecting a toolchain after spawn.
    // The recipe signals that make is running, then waits for stdin to close.
    let makefile = fixture.write("Makefile", "all:\n\t@echo ready; read reply || true\n");
    let mut running = Command::new("/usr/bin/make")
        .arg("-f")
        .arg(makefile)
        .env("TMPDIR", &fixture.home)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .current_dir(project.join("src"))
        .spawn()
        .unwrap();
    let mut ready = String::new();
    BufReader::new(running.stdout.take().unwrap())
        .read_line(&mut ready)
        .unwrap();
    assert_eq!(ready.trim(), "ready");
    let target = project.join("target");
    let rules = no_idle_rules(&fixture);
    let snapshot = fixture.snapshot(&project, &rules);
    drop(running.stdin.take());
    assert!(running.wait().unwrap().success());
    let artifact = item(&snapshot, &target);
    assert_eq!(artifact.in_use, InUse::InUse, "{:?}", artifact.reasons);
    assert_eq!(artifact.state, RecommendationState::Locked);
    assert!(
        artifact
            .reasons
            .iter()
            .any(|reason| reason.contains("make"))
    );
}

#[test]
fn unknown_git_never_validates_a_move_even_after_extra_confirmation() {
    let fixture = Fixture::new();
    let project = fixture.rust_project();
    let target = project.join("target");
    let rules = no_idle_rules(&fixture);
    let before = fixture.snapshot(&project, &rules);
    let id = item(&before, &target).id;
    assert!(before.revalidate(id, false, &rules).is_ok());

    fixture.write("project/.git", "invalid worktree pointer");
    let error = before.revalidate(id, true, &rules).unwrap_err();
    assert!(
        error
            .to_string()
            .contains("Git safety could not be verified"),
        "{error}"
    );

    let snapshot = fixture.snapshot(&project, &rules);
    let artifact = item(&snapshot, &target);
    assert_eq!(artifact.git, GitSafety::Unknown);
    assert_eq!(artifact.state, RecommendationState::Locked);
    assert_eq!(
        snapshot.revalidate(artifact.id, true, &rules),
        Err(RevalidationError::Locked)
    );
}

#[test]
fn trash_explanation_describes_scoped_empty() {
    let fixture = Fixture::new();
    fixture.write(".Trash/example.txt", "existing Trash item");
    let explanation = explain_path(
        &fixture.home.join(".Trash"),
        &RuleSet::builtin(),
        &fixture.options,
    );
    let artifact = explanation.recommendation.unwrap();
    assert_eq!(artifact.rule_id, "trash");
    assert_eq!(artifact.state, RecommendationState::Locked);
    assert!(
        artifact.reasons.iter().any(|reason| {
            reason.contains("History") && reason.contains("Heft moved and verified")
        }),
        "{:?}",
        artifact.reasons
    );
}

#[test]
fn malformed_rules_are_reported_and_directory_or_symlink_sentinels_do_not_match() {
    let fixture = Fixture::new();
    let project = fixture.rust_project();
    fixture.write(
        "Library/Application Support/Heft/rules.d/rust-target.toml",
        "id = false",
    );
    fixture.write("fake-project/Cargo.toml/subfile", "");
    fixture.write("fake-project/target/debug/cache", "");
    fixture.write("alias-project/target/debug/cache", "");
    std::os::unix::fs::symlink(
        project.join("Cargo.toml"),
        fixture.home.join("alias-project/Cargo.toml"),
    )
    .unwrap();
    let rules = RuleSet::load(&fixture.home);
    assert_eq!(rules.issues().len(), 1);
    assert!(rules.issues()[0].path.ends_with("rust-target.toml"));
    let snapshot = fixture.snapshot(&fixture.home, &rules);
    assert_eq!(snapshot.items().len(), 1, "{:?}", snapshot.items());
    assert_eq!(snapshot.items()[0].path, project.join("target"));
}
