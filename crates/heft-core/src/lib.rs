#[cfg(not(target_os = "macos"))]
compile_error!("Heft requires macOS.");

pub mod layout;
pub mod scan;

pub mod recommend;

pub mod rules;
