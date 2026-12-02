mod recommendations;
mod records;
mod scan;
mod snapshot;

pub use records::*;

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
#[uniffi(flat_error)]
pub enum BridgeError {
    #[error("Scan cancelled.")]
    Cancelled,
    #[error("{0}")]
    Failure(String),
}

impl BridgeError {
    fn failure(error: impl std::fmt::Display) -> Self {
        Self::Failure(error.to_string())
    }
}
