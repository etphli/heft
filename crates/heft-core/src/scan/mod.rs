//! Read-only macOS directory enumeration and immutable tree queries.

pub(crate) mod darwin;
mod refresh;
mod tree;

pub use refresh::{rescan, rescan_start};
pub use tree::{NodeId, NodeKind, NodeSort, NodeStatus, NodeSummary, ScanTree};

use std::{
    cell::RefCell,
    collections::{HashMap, HashSet},
    ffi::OsStr,
    io,
    os::fd::AsFd,
    path::{Component, Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    thread::JoinHandle,
};

use darwin::{Identity, Metadata};
use tree::{Entry, TreeBuilder, display_path};

const DATA_VOLUME: &str = "/System/Volumes/Data";
const MAX_THREADS: usize = 64;

thread_local! {
    static WORKER_BUFFER: io::Result<RefCell<Box<[u8]>>> = darwin::disable_materialization()
        .map(|()| RefCell::new(vec![0; 64 * 1024].into_boxed_slice()));
}

#[derive(Clone, Copy, Debug, Default)]
pub struct ScanOptions {
    /// Defaults to the number of physical performance cores.
    pub threads: Option<usize>,
}

#[derive(Clone, Debug, Default)]
pub struct ScanProgress {
    pub entries_seen: u64,
    pub files_seen: u64,
    pub allocated_bytes: u64,
    /// The last directory a worker started enumerating.
    pub current_dir: Option<PathBuf>,
}

#[derive(Default)]
struct Control {
    cancelled: AtomicBool,
    progress: Mutex<ScanProgress>,
}

pub struct ScanHandle {
    control: Arc<Control>,
    worker: Option<JoinHandle<io::Result<ScanTree>>>,
}

impl ScanHandle {
    pub fn progress(&self) -> ScanProgress {
        self.control.progress.lock().unwrap().clone()
    }

    pub fn is_finished(&self) -> bool {
        self.worker.as_ref().is_none_or(JoinHandle::is_finished)
    }

    pub fn wait(mut self) -> io::Result<ScanTree> {
        self.worker
            .take()
            .unwrap()
            .join()
            .map_err(|_| io::Error::other("scan worker panicked"))?
    }
}

impl Drop for ScanHandle {
    fn drop(&mut self) {
        scan_cancel(self);
    }
}

pub fn scan_start(roots: Vec<PathBuf>, options: ScanOptions) -> io::Result<ScanHandle> {
    spawn_scan(move |control| run_scan(&roots, options, control, &HashMap::new()))
}

fn spawn_scan(
    work: impl FnOnce(&Control) -> io::Result<ScanTree> + Send + 'static,
) -> io::Result<ScanHandle> {
    let control = Arc::new(Control::default());
    let worker_control = control.clone();
    let worker = std::thread::Builder::new()
        .name("heft-scan".into())
        .spawn(move || work(&worker_control))?;
    Ok(ScanHandle {
        control,
        worker: Some(worker),
    })
}

pub fn scan_cancel(handle: &ScanHandle) {
    handle.control.cancelled.store(true, Ordering::Relaxed);
}

pub fn scan(roots: &[PathBuf], options: ScanOptions) -> io::Result<ScanTree> {
    run_scan(roots, options, &Control::default(), &HashMap::new())
}

pub fn default_roots() -> Vec<PathBuf> {
    std::env::home_dir().into_iter().chain(
        ["/Applications", "/Library", "/usr/local", "/opt"]
            .into_iter()
            .map(PathBuf::from)
            .filter(|path| !matches!(path.symlink_metadata(), Err(error) if error.kind() == io::ErrorKind::NotFound)),
    ).collect()
}

#[derive(Default)]
struct State {
    builder: TreeBuilder,
    directories: HashSet<Identity>,
    error: Option<io::Error>,
}

struct Root {
    path: PathBuf,
    expected_device: Option<libc::dev_t>,
}

struct Job {
    parent: NodeId,
    path: PathBuf,
    identity: Identity,
}

impl State {
    fn add(
        &mut self,
        parent: Option<&Job>,
        name: &OsStr,
        metadata: Result<Metadata, (NodeKind, io::Error)>,
        root: Option<Root>,
        progress: &mut ScanProgress,
    ) -> io::Result<Option<Job>> {
        let mut identity = None;
        let entry = match metadata {
            Ok(metadata) => {
                let mount = parent.is_some_and(|parent| {
                    metadata.mount_point
                        || metadata.is_firmlink()
                        || parent.identity.device != metadata.identity.device
                }) || root
                    .as_ref()
                    .and_then(|root| root.expected_device)
                    .is_some_and(|device| device != metadata.identity.device);
                let mut status = NodeStatus::Complete;
                let dataless = metadata.is_dataless();
                if mount {
                    status = NodeStatus::MountSkipped;
                } else if metadata.kind == NodeKind::Directory && !dataless {
                    if self.directories.insert(metadata.identity) {
                        identity = Some(metadata.identity);
                    } else {
                        status = NodeStatus::DuplicateDirectory;
                    }
                }
                let count_alloc = status == NodeStatus::Complete
                    && metadata.kind != NodeKind::Symlink
                    && !dataless;
                let mut entry = Entry {
                    identity: (status == NodeStatus::Complete).then_some(metadata.identity),
                    kind: metadata.kind,
                    status,
                    mtime: metadata.mtime,
                    alloc_bytes: if count_alloc { metadata.alloc_bytes } else { 0 },
                    apparent_bytes: if status == NodeStatus::Complete
                        && metadata.kind == NodeKind::File
                    {
                        metadata.apparent_bytes
                    } else {
                        0
                    },
                    linked: false,
                    dataless,
                };
                if status == NodeStatus::Complete
                    && metadata.kind == NodeKind::File
                    && metadata.links > 1
                {
                    entry.linked = !self.builder.observe_link(metadata.identity, entry);
                    if entry.linked {
                        entry.alloc_bytes = 0;
                    }
                }
                entry
            }
            Err((kind, error)) => Entry {
                identity: None,
                kind,
                status: NodeStatus::from_error(&error),
                mtime: 0,
                alloc_bytes: 0,
                apparent_bytes: 0,
                linked: false,
                dataless: false,
            },
        };
        let path = identity.map(|_| match parent {
            Some(parent) => parent.path.join(name),
            None => root.as_ref().unwrap().path.clone(),
        });
        let id = self.builder.push(
            parent.map(|parent| parent.parent),
            name,
            entry,
            root.map(|root| root.path),
        )?;
        progress.entries_seen += 1;
        progress.files_seen += u64::from(entry.kind == NodeKind::File);
        progress.allocated_bytes = progress.allocated_bytes.saturating_add(entry.alloc_bytes);
        Ok(identity.zip(path).map(|(identity, path)| Job {
            parent: id,
            path,
            identity,
        }))
    }
}

fn run_scan(
    roots: &[PathBuf],
    options: ScanOptions,
    control: &Control,
    expected_devices: &HashMap<PathBuf, libc::dev_t>,
) -> io::Result<ScanTree> {
    check_cancelled(control)?;
    let _materialization = darwin::MaterializationGuard::new()?;
    let threads = options
        .threads
        .unwrap_or_else(|| darwin::performance_threads().min(MAX_THREADS));
    if !(1..=MAX_THREADS).contains(&threads) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "threads must be between 1 and 64",
        ));
    }

    let defaults;
    let roots = if roots.is_empty() {
        defaults = default_roots();
        &defaults
    } else {
        roots
    };
    let roots = roots
        .iter()
        .map(|path| normalize_root(path))
        .collect::<io::Result<Vec<_>>>()?;
    let mut roots: Vec<_> = roots
        .into_iter()
        .map(|path| {
            let display = display_path(&path);
            let metadata = darwin::root_metadata(&path);
            (path, display, metadata)
        })
        .collect();
    // Visit wider roots first so equivalent Data-volume paths are indexed once.
    roots.sort_by_key(|(_, display, _)| display.components().count());
    let mut selected: Vec<(PathBuf, Option<Metadata>)> = Vec::new();
    let mut jobs = Vec::new();
    let mut state = State::default();
    for (path, display, metadata) in roots {
        let available = metadata.as_ref().ok().copied();
        if selected.iter().any(|(other, prior)| {
            &display == other
                || prior.zip(available).is_some_and(|(prior, available)| {
                    prior.kind == NodeKind::Directory
                        && !prior.is_dataless()
                        && prior.identity.device == available.identity.device
                        && display.starts_with(other)
                })
        }) {
            continue;
        }
        let root_name = display.file_name().unwrap_or(display.as_os_str());
        let metadata = metadata.map_err(|error| (NodeKind::Directory, error));
        let mut progress = control.progress.lock().unwrap();
        let expected_device = expected_devices.get(&path).copied();
        jobs.extend(state.add(
            None,
            root_name,
            metadata,
            Some(Root {
                path,
                expected_device,
            }),
            &mut progress,
        )?);
        selected.push((display, available));
    }

    let pool = rayon::ThreadPoolBuilder::new()
        .num_threads(threads)
        .thread_name(|index| format!("heft-scan-{index}"))
        .build()
        .map_err(io::Error::other)?;
    let state = Mutex::new(state);
    pool.scope(|scope| {
        for job in jobs {
            spawn_directory(scope, job, &state, control);
        }
    });
    let state = state.into_inner().unwrap();
    if let Some(error) = state.error {
        return Err(error);
    }
    check_cancelled(control)?;
    let tree = state.builder.finish();
    check_cancelled(control)?;
    Ok(tree)
}

fn check_cancelled(control: &Control) -> io::Result<()> {
    if control.cancelled.load(Ordering::Relaxed) {
        return Err(io::Error::new(io::ErrorKind::Interrupted, "scan cancelled"));
    }
    Ok(())
}

fn normalize_root(path: &Path) -> io::Result<PathBuf> {
    let absolute = std::path::absolute(path)?;
    let mut path: PathBuf = absolute.components().collect();
    if path == Path::new("/") {
        return Ok(PathBuf::from(DATA_VOLUME));
    }
    // macOS exposes these standard paths as symlinks to /private.
    // Other symlink ancestors are rejected by O_NOFOLLOW_ANY.
    let normal_parts = path.components().skip(1);
    for alias in ["tmp", "var", "etc"] {
        if path.starts_with(Path::new("/").join(alias)) && normal_parts.clone().count() > 1 {
            path = Path::new("/private").join(path.strip_prefix("/").unwrap());
            break;
        }
    }
    // Retain parent components for the kernel, which checks search permissions
    // and symlink restrictions while resolving them.
    debug_assert!(matches!(path.components().next(), Some(Component::RootDir)));
    Ok(path)
}

fn spawn_directory<'scope>(
    scope: &rayon::Scope<'scope>,
    job: Job,
    state: &'scope Mutex<State>,
    control: &'scope Control,
) {
    scope.spawn(move |scope| {
        if control.cancelled.load(Ordering::Relaxed) {
            return;
        }
        if let Err(error) = walk_directory(scope, &job, state, control) {
            state
                .lock()
                .unwrap()
                .builder
                .record_error(job.parent, NodeStatus::from_error(&error));
        }
    });
}

fn walk_directory<'scope>(
    scope: &rayon::Scope<'scope>,
    job: &Job,
    state: &'scope Mutex<State>,
    control: &'scope Control,
) -> io::Result<()> {
    WORKER_BUFFER.with(|slot| {
        let mut buffer = slot
            .as_ref()
            .map_err(|error| io::Error::new(error.kind(), error.to_string()))?
            .borrow_mut();
        let fd = darwin::open_dir(&job.path)?;
        let opened = darwin::fd_metadata(fd.as_fd())?;
        if opened.identity != job.identity || opened.is_dataless() {
            return Err(io::Error::other("directory changed during scan"));
        }
        control.progress.lock().unwrap().current_dir = Some(display_path(&job.path));
        while !control.cancelled.load(Ordering::Relaxed) {
            let batch = darwin::read_batch(fd.as_fd(), &mut buffer)?;
            if batch.is_empty() {
                return Ok(());
            }
            let mut index = state.lock().unwrap();
            let mut progress = control.progress.lock().unwrap();
            for record in batch {
                let record = record?;
                let metadata = record
                    .metadata
                    .and_then(|metadata| match metadata {
                        Some(metadata) => Ok(metadata),
                        None => darwin::metadata_at(fd.as_fd(), record.name),
                    })
                    .map_err(|error| (record.kind, error));
                match index.add(Some(job), record.name, metadata, None, &mut progress) {
                    Ok(Some(child)) => spawn_directory(scope, child, state, control),
                    Ok(None) => (),
                    Err(error) => {
                        index.error = Some(error);
                        control.cancelled.store(true, Ordering::Relaxed);
                        return Ok(());
                    }
                }
            }
        }
        Ok(())
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mount_crossings_and_dataless_directories_are_leaves() {
        let metadata = |inode, device, flags| Metadata {
            identity: Identity { inode, device },
            kind: NodeKind::Directory,
            mtime: 123,
            flags,
            alloc_bytes: 4096,
            apparent_bytes: 0,
            links: 1,
            mount_point: false,
        };
        let mut state = State::default();
        let mut progress = ScanProgress::default();
        let root = state
            .add(
                None,
                OsStr::new("test-root"),
                Ok(metadata(1, 7, 0)),
                Some(Root {
                    path: "/test-root".into(),
                    expected_device: None,
                }),
                &mut progress,
            )
            .unwrap()
            .unwrap();
        let current_volume_mount = Metadata {
            mount_point: true,
            ..metadata(2, 7, 0)
        };
        for (name, entry) in [
            ("cloud", metadata(2, 7, 0x4000_0000)),
            ("other-device", metadata(2, 8, 0)),
            ("mount", current_volume_mount),
            ("cycle", metadata(1, 7, 0)),
        ] {
            assert!(
                state
                    .add(
                        Some(&root),
                        OsStr::new(name),
                        Ok(entry),
                        None,
                        &mut progress
                    )
                    .unwrap()
                    .is_none()
            );
        }
        let tree = state.builder.finish();
        assert_eq!(tree.node_alloc_bytes(root.parent), Some(4096));
        let cloud = tree.search_names("cloud", 1).pop().unwrap();
        assert!(cloud.is_dataless);
        assert_eq!(cloud.status, NodeStatus::Complete);
        assert_eq!(cloud.alloc_bytes, 0);
        assert!(tree.node_is_dataless(cloud.id));
        for path in ["cloud", "mount", "other-device", "cycle"] {
            assert_eq!(
                tree.directory_at_or_above(&root.path.join(path)),
                Some(root.parent)
            );
        }
        assert_eq!(
            tree.search_names("other-device", 1)[0].status,
            NodeStatus::MountSkipped
        );
        assert_eq!(
            tree.search_names("mount", 1)[0].status,
            NodeStatus::MountSkipped
        );
        assert_eq!(
            tree.search_names("cycle", 1)[0].status,
            NodeStatus::DuplicateDirectory
        );
    }
}
