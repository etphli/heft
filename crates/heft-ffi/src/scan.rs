use std::path::PathBuf;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::time::Duration;

use heft_core::scan::{ScanOptions, ScanTree, scan_cancel, scan_start};

use crate::snapshot::RustSnapshot;
use crate::{BridgeError, ScanProgress};

#[derive(Default, uniffi::Object)]
pub struct RustScanControl {
    cancelled: AtomicBool,
}

#[uniffi::export]
impl RustScanControl {
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    pub fn cancel(&self) {
        self.cancelled.store(true, Ordering::Relaxed);
    }
}

impl RustScanControl {
    fn check(&self) -> Result<(), BridgeError> {
        if self.cancelled.load(Ordering::Relaxed) {
            return Err(BridgeError::Cancelled);
        }
        Ok(())
    }
}

#[uniffi::export(callback_interface)]
pub trait RustProgress: Send + Sync {
    fn report(&self, progress: ScanProgress);
}

#[uniffi::export]
pub fn rust_scan(
    roots: Vec<String>,
    disabled_rules: Vec<String>,
    ignored_paths: Vec<String>,
    control: Arc<RustScanControl>,
    progress: Box<dyn RustProgress>,
) -> Result<Arc<RustSnapshot>, BridgeError> {
    let tree = scan_tree(
        roots.into_iter().map(PathBuf::from).collect(),
        &control,
        progress.as_ref(),
    )?;
    let unreadable_count = tree
        .node_ids()
        .filter(|&id| tree.node_status(id).is_some_and(|status| status.is_error()))
        .count() as u64;
    control.check()?;
    Ok(Arc::new(RustSnapshot {
        tree,
        unreadable_count,
        disabled_rules,
        ignored_paths,
    }))
}

fn scan_tree(
    roots: Vec<PathBuf>,
    control: &RustScanControl,
    progress: &dyn RustProgress,
) -> Result<ScanTree, BridgeError> {
    control.check()?;
    let handle = scan_start(roots, ScanOptions::default()).map_err(BridgeError::failure)?;
    let mut last_report = None;
    loop {
        let finished = handle.is_finished();
        let sample = handle.progress();
        let report = ScanProgress {
            files_seen: sample.files_seen,
            allocated_bytes: sample.allocated_bytes,
            current_path: sample
                .current_dir
                .map_or_else(String::new, |path| path.to_string_lossy().into_owned()),
        };
        if last_report.as_ref() != Some(&report) {
            last_report = Some(report.clone());
            progress.report(report);
        }
        if control.check().is_err() {
            scan_cancel(&handle);
            break;
        }
        if finished {
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let result = handle.wait();
    control.check()?;
    result.map_err(BridgeError::failure)
}
