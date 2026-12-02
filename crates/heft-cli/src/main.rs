use std::{
    io::{self, BufWriter, Write},
    path::PathBuf,
    process::ExitCode,
    time::Instant,
};

use clap::{Parser, Subcommand};
use heft_core::recommend::{RecommendationOptions, explain_path, recommendations};
use heft_core::rules::RuleSet;
use heft_core::scan::{NodeId, NodeKind, NodeStatus, NodeSummary, ScanOptions, ScanTree, scan};
use serde::Serialize;

const RECOMMENDATION_PREFERENCES: &str = "Uses built-in rules and user rule files in ~/Library/Application Support/Heft/rules.d. \
The app's ignored paths and disabled rules apply only in the app.";

#[derive(Parser)]
#[command(version, about = "Explore allocated disk space on macOS")]
struct Args {
    #[arg(long, global = true, value_parser = clap::value_parser!(u8).range(1..=64))]
    threads: Option<u8>,
    #[arg(long, global = true)]
    json: bool,
    #[command(subcommand)]
    command: Command,
}

#[derive(Subcommand)]
enum Command {
    /// Summarize a scan and report directories macOS would not let Heft read.
    Scan { paths: Vec<PathBuf> },
    /// List the largest directories by allocated bytes.
    Top {
        paths: Vec<PathBuf>,
        #[arg(short = 'n', long, default_value_t = 30)]
        limit: usize,
    },
    /// Evaluate known cleanup rules and show safety checks without changing files.
    #[command(after_help = RECOMMENDATION_PREFERENCES)]
    Recommend { paths: Vec<PathBuf> },
    /// Explain the rule match and safety checks for one path.
    #[command(after_help = RECOMMENDATION_PREFERENCES)]
    Explain { path: PathBuf },
}

#[derive(Serialize)]
struct Row {
    path: String,
    #[serde(flatten)]
    node: NodeSummary,
}

impl Row {
    fn get(tree: &ScanTree, id: NodeId) -> Self {
        Self {
            path: tree.node_path(id).unwrap().to_string_lossy().into_owned(),
            node: tree.node(id).unwrap(),
        }
    }
}

#[derive(Serialize)]
struct ScanReport {
    elapsed_seconds: f64,
    entries: usize,
    files: u64,
    files_per_second: f64,
    allocated_bytes: u64,
    apparent_bytes: u64,
    unreadable_directories: usize,
    roots: Vec<Row>,
    issues: Vec<Row>,
}

impl ScanReport {
    fn new(tree: &ScanTree, elapsed_seconds: f64) -> Self {
        let roots: Vec<_> = tree.roots().iter().map(|&id| Row::get(tree, id)).collect();
        let issues: Vec<_> = tree
            .node_ids()
            .filter(|&id| tree.node_status(id).unwrap().is_error())
            .map(|id| Row::get(tree, id))
            .collect();
        let files = roots.iter().map(|row| row.node.file_count).sum();
        Self {
            elapsed_seconds,
            entries: tree.len(),
            files,
            files_per_second: files as f64 / elapsed_seconds.max(f64::EPSILON),
            allocated_bytes: roots
                .iter()
                .map(|row| row.node.alloc_bytes)
                .fold(0, u64::saturating_add),
            apparent_bytes: roots
                .iter()
                .map(|row| row.node.apparent_bytes)
                .fold(0, u64::saturating_add),
            unreadable_directories: issues
                .iter()
                .filter(|row| {
                    row.node.kind == NodeKind::Directory
                        && row.node.status == NodeStatus::UnreadablePrivacy
                })
                .count(),
            roots,
            issues,
        }
    }
}

fn main() -> ExitCode {
    let mut out = BufWriter::new(io::stdout().lock());
    match run(Args::parse(), &mut out).and_then(|()| out.flush()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) if error.kind() == io::ErrorKind::BrokenPipe => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("heft-cli: {error}");
            ExitCode::FAILURE
        }
    }
}

fn run(args: Args, out: &mut impl Write) -> io::Result<()> {
    let paths = match &args.command {
        Command::Scan { paths } | Command::Top { paths, .. } | Command::Recommend { paths } => {
            paths
        }
        Command::Explain { path } => {
            let (rules, options) = recommendation_context()?;
            let explanation = explain_path(path, &rules, &options);
            if args.json {
                return write_json(out, &explanation);
            }
            writeln!(out, "{:?}", explanation.path)?;
            for reason in &explanation.reasons {
                writeln!(out, "  {reason}")?;
            }
            return Ok(());
        }
    };
    let start = Instant::now();
    let tree = scan(
        paths,
        ScanOptions {
            threads: args.threads.map(usize::from),
        },
    )?;
    let elapsed = start.elapsed().as_secs_f64();
    match args.command {
        Command::Scan { .. } => {
            let report = ScanReport::new(&tree, elapsed);
            if args.json {
                return write_json(out, &report);
            }
            writeln!(
                out,
                "{} allocated bytes · {} files · {:.2}s",
                report.allocated_bytes, report.files, elapsed
            )?;
            for root in report.roots {
                writeln!(out, "{:>16}  {:?}", root.node.alloc_bytes, root.path)?;
            }
            for issue in report.issues {
                let message = if issue.node.status == NodeStatus::UnreadablePrivacy {
                    "unreadable (permissions or macOS privacy)"
                } else {
                    "metadata or enumeration failed"
                };
                writeln!(out, "{message}: {:?}", issue.path)?;
            }
            if report.unreadable_directories > 0 {
                writeln!(
                    out,
                    "Check directory permissions or grant Full Disk Access in System Settings."
                )?;
            }
        }
        Command::Top { limit, .. } => {
            let top = top_directories(&tree, limit);
            if args.json {
                return write_json(out, &top);
            }
            writeln!(out, "Allocated bytes  Directory")?;
            for row in top {
                writeln!(out, "{:>15}  {:?}", row.node.alloc_bytes, row.path)?;
            }
        }
        Command::Recommend { .. } => {
            let (rules, options) = recommendation_context()?;
            let snapshot = recommendations(&tree, &rules, &options);
            if args.json {
                return write_json(out, &snapshot.items());
            }
            for item in snapshot.items() {
                writeln!(
                    out,
                    "{:?}  up to {} bytes  rebuild: {:?}  {:?}",
                    item.state, item.reclaim_estimate_bytes, item.rebuild_cost, item.path
                )?;
                for reason in &item.reasons {
                    writeln!(out, "  {reason}")?;
                }
            }
        }
        Command::Explain { .. } => unreachable!("explain does not require a scan"),
    }
    Ok(())
}

fn recommendation_context() -> io::Result<(RuleSet, RecommendationOptions)> {
    let home =
        std::env::home_dir().ok_or_else(|| io::Error::other("home directory unavailable"))?;
    let options = RecommendationOptions::new(home);
    let rules = RuleSet::load(&options.home);
    for issue in rules.issues() {
        eprintln!(
            "heft-cli: invalid rule in {:?}: {}",
            issue.path, issue.message
        );
    }
    Ok((rules, options))
}

fn top_directories(tree: &ScanTree, limit: usize) -> Vec<Row> {
    if limit == 0 {
        return Vec::new();
    }
    let mut directories: Vec<_> = tree
        .node_ids()
        .filter(|&id| {
            tree.node_kind(id) == Some(NodeKind::Directory) && !tree.roots().contains(&id)
        })
        .map(|id| (tree.node_alloc_bytes(id).unwrap(), id))
        .filter(|(size, _)| *size > 0)
        .collect();
    let compare = |a: &(u64, NodeId), b: &(u64, NodeId)| {
        b.0.cmp(&a.0)
            .then_with(|| tree.node_disk_path(a.1).cmp(&tree.node_disk_path(b.1)))
    };
    if limit < directories.len() {
        directories.select_nth_unstable_by(limit, compare);
        directories.truncate(limit);
    }
    directories.sort_unstable_by(compare);
    directories
        .into_iter()
        .map(|(_, id)| Row::get(tree, id))
        .collect()
}

fn write_json(out: &mut impl Write, value: &impl Serialize) -> io::Result<()> {
    serde_json::to_writer(&mut *out, value).map_err(|error| {
        if let Some(kind) = error.io_error_kind() {
            io::Error::new(kind, error)
        } else {
            io::Error::other(error)
        }
    })?;
    writeln!(out)
}
