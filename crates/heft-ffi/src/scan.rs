use std::path::PathBuf;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::time::Duration;

use heft_core::recommend::RecommendationOptions;
use heft_core::scan::{ScanHandle, ScanOptions, ScanTree, scan_cancel, scan_start};

use crate::recommendations::Recommendations;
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
    pub(crate) fn is_cancelled(&self) -> bool {
        self.cancelled.load(Ordering::Relaxed)
    }

    pub(crate) fn check(&self) -> Result<(), BridgeError> {
        if self.is_cancelled() {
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
    control.check()?;
    let roots = roots.into_iter().map(PathBuf::from).collect();
    let handle = scan_start(roots, ScanOptions::default()).map_err(BridgeError::failure)?;
    let tree = wait_for_scan(handle, &control, Some(progress.as_ref()))?;
    let home = std::env::home_dir()
        .ok_or_else(|| BridgeError::failure("Could not find the home directory."))?;
    let mut options = RecommendationOptions::new(home);
    options.ignored_paths = ignored_paths.into_iter().map(PathBuf::from).collect();
    let snapshot = RustSnapshot::new(tree, Recommendations::new(options, disabled_rules));
    control.check()?;
    Ok(Arc::new(snapshot))
}

pub(crate) fn wait_for_scan(
    handle: ScanHandle,
    control: &RustScanControl,
    progress: Option<&dyn RustProgress>,
) -> Result<ScanTree, BridgeError> {
    let mut last_report = None;
    loop {
        let finished = handle.is_finished();
        if let Some(progress) = progress {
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
