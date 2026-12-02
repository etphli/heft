use std::collections::BTreeSet;
use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::process::Command;
use std::time::Duration;

use super::{CancelCheck, InUse, process};

const PROJECT_COMMANDS: &str = "/^(cargo|ninja|node|bun|deno|rustc|python|java|gradle|xcode|code|cursor|zed|swift|clang|make|gnumake|gmake)/i";

pub(super) fn inspect(
    path: &Path,
    directory: bool,
    project: Option<&Path>,
    cancel: CancelCheck<'_>,
) -> (InUse, Vec<String>) {
    let mut command = lsof();
    command.arg("-Fpc0");
    if directory {
        command.arg("+D").arg(path);
    } else {
        command.arg("--").arg(path);
    }
    let mut processes = match names(&mut command, cancel) {
        Ok(processes) => processes,
        Err(reason) => return unknown(reason),
    };
    if let Some(project) = project.filter(|project| *project != path && processes.is_empty()) {
        let candidates = match project_names(project, cancel) {
            Ok(processes) => processes,
            Err(reason) => return unknown(reason),
        };
        processes.extend(candidates);
    }
    if processes.is_empty() {
        (InUse::NotInUse, vec![])
    } else {
        (
            InUse::InUse,
            vec![format!(
                "In use by {}.",
                processes.into_iter().collect::<Vec<_>>().join(", ")
            )],
        )
    }
}

fn lsof() -> Command {
    let mut command = Command::new("/usr/sbin/lsof");
    command.current_dir("/").args(["-nP"]);
    command
}

fn names(command: &mut Command, cancel: CancelCheck<'_>) -> Result<BTreeSet<String>, String> {
    let result =
        process::run(command, Duration::from_secs(6), cancel).map_err(|err| err.to_string())?;
    let names: BTreeSet<String> = result
        .stdout
        .split(|byte| *byte == 0)
        .filter_map(|field| {
            let field = field.strip_prefix(b"\n").unwrap_or(field);
            field
                .strip_prefix(b"c")
                .filter(|name| !name.is_empty())
                .map(|name| String::from_utf8_lossy(name).into_owned())
        })
        .collect();
    if !names.is_empty() {
        return Ok(names);
    }
    lsof_status(&result)?;
    Ok(names)
}

fn project_names(project: &Path, cancel: CancelCheck<'_>) -> Result<BTreeSet<String>, String> {
    let mut command = lsof();
    command.args(["-Fpcn0", "-c", PROJECT_COMMANDS]);
    let result = process::run(&mut command, Duration::from_secs(6), cancel)
        .map_err(|err| err.to_string())?;
    lsof_status(&result)?;
    let mut names = BTreeSet::new();
    let mut process = None;
    for field in result.stdout.split(|byte| *byte == 0) {
        let field = field.strip_prefix(b"\n").unwrap_or(field);
        match field.split_first() {
            Some((b'p', _)) => process = None,
            Some((b'c', name)) => process = Some(name),
            Some((b'n', path)) if Path::new(OsStr::from_bytes(path)).starts_with(project) => {
                if let Some(name) = process {
                    names.insert(String::from_utf8_lossy(name).into_owned());
                }
            }
            _ => (),
        }
    }
    Ok(names)
}

fn lsof_status(result: &process::Output) -> Result<(), String> {
    // Apple's lsof exits 1 with no output when there are no matches.
    let no_matches = result.status.code() == Some(1) && result.stdout.is_empty();
    if result.stderr.is_empty() && (result.status.success() || no_matches) {
        return Ok(());
    }
    Err(String::from_utf8_lossy(&result.stderr)
        .lines()
        .next()
        .unwrap_or("Unexpected output.")
        .chars()
        .take(240)
        .collect())
}

fn unknown(reason: String) -> (InUse, Vec<String>) {
    (
        InUse::Unknown,
        vec![format!("Open-file status could not be verified. {reason}")],
    )
}
