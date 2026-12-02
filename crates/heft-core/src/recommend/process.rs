use std::io::{self, Read};
use std::os::fd::AsRawFd;
use std::os::unix::process::CommandExt;
use std::process::{Command, ExitStatus, Stdio};
use std::sync::{Mutex, TryLockError};
use std::thread;
use std::time::{Duration, Instant};

use crate::scan::darwin::disable_child_materialization;

use super::CancelCheck;

static COMMAND_SLOT: Mutex<()> = Mutex::new(());
const OUTPUT_LIMIT: usize = 4 * 1024 * 1024;

pub(super) struct Output {
    pub status: ExitStatus,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

/// Keep inspection commands read-only, bounded and independent of shell state.
pub(super) fn run(
    command: &mut Command,
    timeout: Duration,
    cancel: CancelCheck<'_>,
) -> io::Result<Output> {
    let _slot = loop {
        cancel.check()?;
        match COMMAND_SLOT.try_lock() {
            Ok(slot) => break slot,
            Err(TryLockError::WouldBlock) => thread::sleep(Duration::from_millis(5)),
            Err(TryLockError::Poisoned(_)) => {
                return Err(io::Error::other("inspection command lock poisoned"));
            }
        }
    };
    // The child sets its own process policy before exec; the app's process
    // policy stays untouched. The hook only makes a syscall and reads errno.
    unsafe { command.pre_exec(disable_child_materialization) };
    let mut child = command
        .env_clear()
        .env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
        .env("LC_ALL", "C")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_ALLOW_PROTOCOL", "")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    let mut stdout = child.stdout.take().expect("piped stdout");
    let mut stderr = child.stderr.take().expect("piped stderr");
    let result = (|| {
        nonblocking(&stdout)?;
        nonblocking(&stderr)?;
        let deadline = Instant::now() + timeout;
        let mut out = Vec::new();
        let mut err = Vec::new();
        loop {
            let stdout_done = drain(&mut stdout, &mut out, cancel)?;
            let stderr_done = drain(&mut stderr, &mut err, cancel)?;
            if let Some(status) = child.try_wait()? {
                if stdout_done && stderr_done {
                    return Ok(Output {
                        status,
                        stdout: out,
                        stderr: err,
                    });
                }
            }
            if Instant::now() >= deadline {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "inspection timed out",
                ));
            }
            thread::sleep(Duration::from_millis(5));
        }
    })();
    if result.is_err() {
        let _ = child.kill();
        let _ = child.wait();
    }
    result
}

fn nonblocking(fd: &impl AsRawFd) -> io::Result<()> {
    // The pipe is private to this command and remains open for the call.
    let result = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_SETFL, libc::O_NONBLOCK) };
    if result == -1 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

fn drain(pipe: &mut impl Read, output: &mut Vec<u8>, cancel: CancelCheck<'_>) -> io::Result<bool> {
    let mut buffer = [0; 8192];
    loop {
        cancel.check()?;
        match pipe.read(&mut buffer) {
            Ok(0) => return Ok(true),
            Ok(count) if output.len() + count <= OUTPUT_LIMIT => {
                output.extend_from_slice(&buffer[..count])
            }
            Ok(_) => return Err(io::Error::other("inspection output exceeded 4 MiB")),
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => return Ok(false),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cancellation_interrupts_a_running_inspection() {
        let fixture = tempfile::tempdir().unwrap();
        let started = fixture.path().join("started");
        let cancel = CancelCheck(&|| started.exists());
        let result = run(
            Command::new("/bin/sh")
                .args(["-c", r#": > "$1"; exec /bin/sleep 10"#, "inspection"])
                .arg(&started),
            Duration::from_secs(5),
            cancel,
        );
        assert!(started.exists());
        assert!(matches!(result, Err(error) if error.kind() == io::ErrorKind::Interrupted));
    }
}
