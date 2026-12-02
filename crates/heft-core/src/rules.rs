//! The built-in and user-extensible cleanup rules.

use std::collections::HashSet;
use std::ffi::OsStr;
use std::fmt;
use std::fs::{self, File, Metadata, OpenOptions};
use std::io::{self, Read};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Component, Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::scan::darwin::{MaterializationGuard, is_dataless};

macro_rules! rule_enum {
    ($name:ident { $($variant:ident => $string:literal),+ $(,)? }) => {
        #[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
        pub enum $name {
            $(#[serde(rename = $string)] $variant),+
        }

        impl $name {
            pub const fn as_str(self) -> &'static str {
                match self {
                    $(Self::$variant => $string),+
                }
            }
        }

        impl fmt::Display for $name {
            fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
                f.write_str(self.as_str())
            }
        }
    };
}

rule_enum!(Category {
    DevBuild => "dev-build",
    DevDeps => "dev-deps",
    DevVenv => "dev-venv",
    AppCache => "app-cache",
    OsCache => "os-cache",
    Toolchain => "toolchain",
    Download => "download",
    Other => "other",
});

rule_enum!(Confidence { High => "high", Medium => "medium", Low => "low" });
rule_enum!(RebuildCost {
    Instant => "instant", Minutes => "minutes", Hours => "hours", Manual => "manual",
});
rule_enum!(GitScope { None => "none", Project => "project", Worktree => "worktree" });

#[derive(Clone, Debug, Deserialize, Eq, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Rule {
    pub id: String,
    pub name: String,
    pub category: Category,
    #[serde(rename = "match")]
    matcher: Matcher,
    pub regenerable: bool,
    pub confidence: Confidence,
    pub rebuild_cost: RebuildCost,
    pub rebuild_hint: String,
    pub requires_idle_days: u32,
    pub protect_if_in_use: bool,
    pub git_scope: GitScope,
}

#[derive(Clone, Debug, Default, Deserialize, Eq, PartialEq)]
#[serde(default, deny_unknown_fields)]
struct Matcher {
    dir_name: Option<String>,
    dir_names: Vec<String>,
    parent_has: Vec<String>,
    parent_has_any: Vec<String>,
    prefer_parent_has_any: Vec<String>,
    contains_any: Vec<String>,
    parent_package_build: bool,
    home_paths: Vec<PathBuf>,
    children_of: Vec<PathBuf>,
    descendants_of: Vec<PathBuf>,
    file_extensions: Vec<String>,
    bundle_id: bool,
    duplicate: bool,
}

#[derive(Clone, Debug, Eq, PartialEq, Serialize)]
pub struct RuleIssue {
    pub path: PathBuf,
    pub message: String,
}

/// Rules are evaluated in order. Valid user rules take precedence. A built-in
/// replaced by a user rule is excluded even if the user rule later fails to match.
#[derive(Clone, Debug)]
pub struct RuleSet {
    rules: Vec<Rule>,
    issues: Vec<RuleIssue>,
    disabled: HashSet<String>,
}

macro_rules! builtins {
    ($($name:literal),+ $(,)?) => {
        [$(include_str!(concat!("../../../rules/builtin/", $name, ".toml"))),+]
    };
}

const BUILTINS: [&str; 20] = builtins!(
    "rust-target",
    "node-modules",
    "python-venv",
    "python-cache",
    "js-framework-cache",
    "js-dist",
    "chromium-style-build",
    "gradle-cache",
    "cocoapods",
    "xcode-derived-data",
    "xcode-ios-device-support",
    "homebrew-cache",
    "npm-pnpm-yarn-cache",
    "pip-uv-cache",
    "cargo-registry",
    "app-cache",
    "trash",
    "duplicate-installers",
    "old-installers",
    // generic-build is last, after any recognized build sentinel.
    "generic-build",
);

impl RuleSet {
    pub fn builtin() -> Self {
        Self {
            rules: BUILTINS
                .iter()
                .map(|text| Rule::parse(text, true).expect("invalid built-in rule"))
                .collect(),
            issues: Vec::new(),
            disabled: HashSet::new(),
        }
    }

    pub fn load(home: &Path) -> Self {
        Self::load_from(&home.join("Library/Application Support/Heft/rules.d"))
    }

    pub fn load_from(directory: &Path) -> Self {
        let mut set = Self::builtin();
        let _materialization = match MaterializationGuard::new() {
            Ok(guard) => guard,
            Err(error) => {
                set.issue(directory.to_owned(), error);
                return set;
            }
        };
        if fs::symlink_metadata(directory).is_ok_and(|metadata| is_dataless(&metadata)) {
            set.issue(
                directory.to_owned(),
                "The rules directory is a cloud placeholder.",
            );
            return set;
        }
        let entries = match fs::read_dir(directory) {
            Ok(entries) => entries,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return set,
            Err(error) => {
                set.issue(directory.to_owned(), error);
                return set;
            }
        };
        let mut paths = Vec::new();
        for entry in entries {
            match entry {
                Ok(entry) if entry.path().extension() == Some(OsStr::new("toml")) => {
                    paths.push(entry.path());
                }
                Ok(_) => {}
                Err(error) => set.issue(directory.to_owned(), error),
            }
        }
        paths.sort();
        let mut custom = Vec::new();
        let mut ids = HashSet::new();
        for path in paths {
            match read_text(&path)
                .map_err(|e| e.to_string())
                .and_then(|text| Rule::parse(&text, false))
            {
                Ok(rule) if ids.insert(rule.id.clone()) => custom.push(rule),
                Ok(rule) => set.issue(path, format!("Duplicate rule ID: {}", rule.id)),
                Err(error) => set.issue(path, error),
            }
        }
        custom.extend(set.rules.into_iter().filter(|rule| !ids.contains(&rule.id)));
        set.rules = custom;
        set
    }

    pub fn rules(&self) -> &[Rule] {
        &self.rules
    }

    pub fn issues(&self) -> &[RuleIssue] {
        &self.issues
    }

    pub fn disable(&mut self, id: &str) {
        self.disabled.insert(id.to_owned());
    }

    pub(crate) fn enabled(&self) -> impl Iterator<Item = &Rule> {
        self.rules
            .iter()
            .filter(|rule| !self.disabled.contains(&rule.id))
    }

    fn issue(&mut self, path: PathBuf, error: impl fmt::Display) {
        self.issues.push(RuleIssue {
            path,
            message: error.to_string(),
        });
    }
}

impl Rule {
    fn parse(text: &str, builtin: bool) -> Result<Self, String> {
        let rule: Self = toml::from_str(text).map_err(|error| error.to_string())?;
        let m = &rule.matcher;
        if rule.id.is_empty()
            || !rule
                .id
                .bytes()
                .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'-')
            || rule.name.trim().is_empty()
            || rule.rebuild_hint.trim().is_empty()
        {
            return Err("A rule needs a lowercase rule ID, name and rebuild hint.".into());
        }
        if m.dir_name.is_none()
            && m.dir_names.is_empty()
            && m.contains_any.is_empty()
            && m.home_paths.is_empty()
            && m.children_of.is_empty()
            && m.descendants_of.is_empty()
        {
            return Err(
                "A rule needs a directory name, contained sentinel, or home-relative path.".into(),
            );
        }
        let names = m
            .dir_name
            .iter()
            .chain(&m.dir_names)
            .chain(&m.contains_any)
            .chain(&m.parent_has)
            .chain(&m.parent_has_any)
            .chain(&m.prefer_parent_has_any)
            .chain(&m.file_extensions);
        if names.into_iter().any(|name| !valid_name(name)) {
            return Err("Names, extensions and sentinels must be single path components.".into());
        }
        if m.home_paths
            .iter()
            .chain(&m.children_of)
            .chain(&m.descendants_of)
            .any(|path| !valid_relative(path))
        {
            return Err(
                "Rule paths must be relative to home and consist of ordinary path components."
                    .into(),
            );
        }
        if m.duplicate
            && (m.file_extensions.is_empty() || m.descendants_of != [Path::new("Downloads")])
        {
            return Err("Duplicate rules require file extensions and a Downloads scope.".into());
        }
        if !m.file_extensions.is_empty()
            && m.home_paths.is_empty()
            && m.children_of.is_empty()
            && m.descendants_of.is_empty()
        {
            return Err("File extensions require a home-relative location.".into());
        }
        if !builtin
            && m.dir_name
                .iter()
                .chain(&m.dir_names)
                .any(|name| matches!(name.as_str(), "build" | "out" | "dist"))
            && m.parent_has.is_empty()
            && m.parent_has_any.is_empty()
            && m.contains_any.is_empty()
            && !m.parent_package_build
            && m.home_paths.is_empty()
        {
            return Err(
                "A generic build directory name requires a project sentinel or exact path.".into(),
            );
        }
        Ok(rule)
    }

    pub(crate) fn possible_file(&self, name: &OsStr) -> bool {
        !self.matcher.file_extensions.is_empty()
            && Path::new(name).extension().is_some_and(|extension| {
                self.matcher
                    .file_extensions
                    .iter()
                    .any(|expected| extension.eq_ignore_ascii_case(expected))
            })
    }

    pub(crate) fn possible_directory(
        &self,
        name: &OsStr,
        parent: Option<&OsStr>,
        has_child: impl Fn(&str) -> bool,
    ) -> bool {
        let m = &self.matcher;
        m.file_extensions.is_empty()
            && (m
                .dir_name
                .iter()
                .chain(&m.dir_names)
                .any(|value| OsStr::new(value) == name)
                || m.home_paths
                    .iter()
                    .any(|path| path.file_name() == Some(name))
                || m.children_of
                    .iter()
                    .any(|path| parent.is_none() || path.file_name() == parent)
                || !m.descendants_of.is_empty()
                || m.contains_any.iter().any(|name| has_child(name)))
    }

    pub(crate) fn needs_duplicate(&self) -> bool {
        self.matcher.duplicate
    }

    pub(crate) fn matches(
        &self,
        path: &Path,
        meta: &Metadata,
        home: &Path,
        has_duplicate: bool,
    ) -> Option<Confidence> {
        if is_dataless(meta) {
            return None;
        }
        let m = &self.matcher;
        let name = path.file_name()?;
        let parent = path.parent()?;
        let file_rule = !m.file_extensions.is_empty();
        if (file_rule && (!meta.is_file() || !self.possible_file(name)))
            || (!file_rule && !meta.is_dir())
            || (m.duplicate && !has_duplicate)
            || (m.bundle_id && !bundle_id(name))
        {
            return None;
        }
        if (m.dir_name.is_some() || !m.dir_names.is_empty())
            && !m
                .dir_name
                .iter()
                .chain(&m.dir_names)
                .any(|expected| OsStr::new(expected) == name)
        {
            return None;
        }
        if !m.home_paths.is_empty()
            && !m
                .home_paths
                .iter()
                .any(|expected| path == home.join(expected))
        {
            return None;
        }
        if !m.children_of.is_empty()
            && !m
                .children_of
                .iter()
                .any(|expected| parent == home.join(expected))
        {
            return None;
        }
        if !m.descendants_of.is_empty()
            && !m.descendants_of.iter().any(|expected| {
                let expected = home.join(expected);
                path != expected && path.starts_with(expected)
            })
        {
            return None;
        }
        if !m
            .parent_has
            .iter()
            .all(|sentinel| sentinel_exists(parent, sentinel))
            || (!m.parent_has_any.is_empty()
                && !m
                    .parent_has_any
                    .iter()
                    .any(|name| sentinel_exists(parent, name)))
            || (!m.contains_any.is_empty()
                && !m
                    .contains_any
                    .iter()
                    .any(|name| sentinel_exists(path, name)))
            || (m.parent_package_build && !package_has_build(parent))
        {
            return None;
        }
        if self.confidence == Confidence::High
            && !m.prefer_parent_has_any.is_empty()
            && !m
                .prefer_parent_has_any
                .iter()
                .any(|name| sentinel_exists(parent, name))
        {
            return Some(Confidence::Medium);
        }
        Some(self.confidence)
    }
}

fn valid_name(name: &str) -> bool {
    !name.is_empty()
        && name != "*"
        && !name.strip_suffix('*').unwrap_or(name).contains('*')
        && !name.contains(['/', '\0'])
        && name != "."
        && name != ".."
}

fn valid_relative(path: &Path) -> bool {
    !path.as_os_str().is_empty()
        && path
            .components()
            .all(|part| matches!(part, Component::Normal(_)))
        && !path.as_os_str().as_encoded_bytes().contains(&0)
}

fn bundle_id(name: &OsStr) -> bool {
    let Some(name) = name.to_str() else {
        return false;
    };
    name.contains('.')
        && name.split('.').all(|part| {
            !part.is_empty()
                && part
                    .bytes()
                    .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
        })
}

fn sentinel_exists(base: &Path, name: &str) -> bool {
    let requires_file = name == "Podfile" || name.contains('.') || name.ends_with('*');
    let valid = |meta: Metadata| {
        !is_dataless(&meta) && (meta.is_file() || (!requires_file && meta.is_dir()))
    };
    if let Some(prefix) = name.strip_suffix('*') {
        fs::read_dir(base).is_ok_and(|entries| {
            entries.flatten().any(|entry| {
                entry
                    .file_name()
                    .as_encoded_bytes()
                    .starts_with(prefix.as_bytes())
                    && fs::symlink_metadata(entry.path()).is_ok_and(valid)
            })
        })
    } else {
        fs::symlink_metadata(base.join(name)).is_ok_and(valid)
    }
}

fn package_has_build(parent: &Path) -> bool {
    let Ok(text) = read_text(&parent.join("package.json")) else {
        return false;
    };
    let Ok(package) = serde_json::from_str::<serde_json::Value>(&text) else {
        return false;
    };
    package
        .get("scripts")
        .and_then(|scripts| scripts.get("build"))
        .and_then(|build| build.as_str())
        .is_some_and(|script| !script.trim().is_empty())
}

pub(crate) fn open_regular(path: &Path) -> io::Result<File> {
    // The caller holds the materialization guard across the open and read.
    ensure_local_file(&fs::symlink_metadata(path)?)?;
    // O_NONBLOCK avoids hanging if a regular file is replaced with a FIFO.
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW_ANY | libc::O_NONBLOCK)
        .open(path)?;
    ensure_local_file(&file.metadata()?)?;
    Ok(file)
}

fn ensure_local_file(metadata: &Metadata) -> io::Result<()> {
    if is_dataless(metadata) {
        return Err(io::Error::other("The file is a cloud placeholder."));
    }
    if !metadata.is_file() {
        return Err(io::Error::other("Expected a regular file."));
    }
    Ok(())
}

fn read_text(path: &Path) -> io::Result<String> {
    const LIMIT: u64 = 1024 * 1024;
    let mut text = String::new();
    open_regular(path)?
        .take(LIMIT + 1)
        .read_to_string(&mut text)?;
    if text.len() as u64 > LIMIT {
        return Err(io::Error::other(
            "File exceeds the 1 MiB configuration limit.",
        ));
    }
    Ok(text)
}
