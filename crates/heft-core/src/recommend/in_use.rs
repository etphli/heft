use std::collections::BTreeSet;
use std::path::Path;
use std::process::Command;
use std::time::Duration;

use super::{InUse, process};

pub(super) fn inspect(
    path: &Path,
    directory: bool,
    project: Option<&Path>,
) -> (InUse, Vec<String>) {
    let mut command = lsof();
    if directory {
        command.arg("+D").arg(path);
    } else {
        command.arg("--").arg(path);
    }
    let mut processes = match names(&mut command) {
        Ok(processes) => processes,
        Err(reason) => return unknown(reason),
    };
    if let Some(project) = project.filter(|project| *project != path) {
        let candidates = match names(lsof().args(["-a", "-d", "cwd", "--"]).arg(project)) {
            Ok(processes) => processes,
            Err(reason) => return unknown(reason),
        };
        processes.extend(candidates.into_iter().filter(|command| {
            let command = command.to_ascii_lowercase();
            [
                "cargo", "ninja", "node", "bun", "deno", "rustc", "python", "java", "gradle",
                "xcode", "code", "zed", "swift", "clang", "make",
            ]
            .iter()
            .any(|owner| command.starts_with(owner))
        }));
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
    command.current_dir("/").args(["-nP", "-Fpc0"]);
    command
}

fn names(command: &mut Command) -> Result<BTreeSet<String>, String> {
    let result = process::run(command, Duration::from_secs(6)).map_err(|err| err.to_string())?;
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
    // Apple's lsof exits 1 with no output when there are no matches.
    if result.stdout.is_empty()
        && result.stderr.is_empty()
        && matches!(result.status.code(), Some(0 | 1))
    {
        Ok(names)
    } else {
        let detail: String = String::from_utf8_lossy(&result.stderr)
            .lines()
            .next()
            .unwrap_or("Unexpected output.")
            .chars()
            .take(240)
            .collect();
        Err(detail)
    }
}

fn unknown(reason: String) -> (InUse, Vec<String>) {
    (
        InUse::Unknown,
        vec![format!("Open-file status could not be verified. {reason}")],
    )
}
