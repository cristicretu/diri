//! RAII temporary directory that reaps any live `diri-remote __holder`
//! processes rooted inside it before `tempfile::TempDir` removes the directory.
//! Prevents integration tests from leaving orphaned `setsid()` Holders behind
//! on normal return or assertion panic.

#![allow(dead_code)]

use std::fs::{self, OpenOptions};
use std::io;
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

use serde::Deserialize;

pub struct TestDir {
    inner: tempfile::TempDir,
}

impl TestDir {
    pub fn new() -> io::Result<Self> {
        Ok(Self {
            inner: tempfile::tempdir()?,
        })
    }

    pub fn new_in(dir: impl AsRef<Path>) -> io::Result<Self> {
        Ok(Self {
            inner: tempfile::tempdir_in(dir)?,
        })
    }

    pub fn from_tempdir(inner: tempfile::TempDir) -> Self {
        Self { inner }
    }

    pub fn path(&self) -> &Path {
        self.inner.path()
    }
}

impl AsRef<Path> for TestDir {
    fn as_ref(&self) -> &Path {
        self.inner.path()
    }
}

impl Drop for TestDir {
    fn drop(&mut self) {
        reap_holders_under(self.inner.path());
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SessionPidOnly {
    holder_pid: u32,
}

pub fn reap_holders_under(root: &Path) {
    let mut session_dirs = Vec::new();
    collect_session_dirs(root, 0, &mut session_dirs);

    let mut targets = Vec::new();
    for dir in session_dirs {
        let lock_path = dir.join("holder.lock");
        if lock_path.exists() && !is_flock_held(&lock_path) {
            continue;
        }
        let state_path = dir.join("session.json");
        let Ok(bytes) = fs::read(&state_path) else {
            continue;
        };
        let Ok(parsed) = serde_json::from_slice::<SessionPidOnly>(&bytes) else {
            continue;
        };
        let pid = parsed.holder_pid;
        if pid <= 1 || pid == std::process::id() {
            continue;
        }
        let pid_t = pid as libc::pid_t;
        // SAFETY: signal 0 only probes whether the PID exists.
        if unsafe { libc::kill(pid_t, 0) } != 0 {
            continue;
        }
        if !is_holder_process(pid_t) {
            continue;
        }
        // SAFETY: `pid_t` is a live `diri-remote __holder` whose state lives in `root`.
        unsafe {
            libc::kill(pid_t, libc::SIGCONT);
            libc::kill(pid_t, libc::SIGTERM);
        }
        targets.push((pid_t, lock_path));
    }

    if targets.is_empty() {
        return;
    }

    let term_deadline = Instant::now() + Duration::from_millis(300);
    while Instant::now() < term_deadline {
        targets.retain(|(pid, lock_path)| holder_still_running(*pid, lock_path));
        if targets.is_empty() {
            return;
        }
        std::thread::sleep(Duration::from_millis(10));
    }

    for (pid, _) in &targets {
        if is_holder_process(*pid) {
            // SAFETY: `pid` is still our live `diri-remote __holder`.
            unsafe {
                libc::kill(*pid, libc::SIGKILL);
            }
        }
    }

    let kill_deadline = Instant::now() + Duration::from_millis(200);
    while Instant::now() < kill_deadline {
        targets.retain(|(pid, lock_path)| holder_still_running(*pid, lock_path));
        if targets.is_empty() {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

fn collect_session_dirs(dir: &Path, depth: usize, out: &mut Vec<PathBuf>) {
    if depth > 8 {
        return;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let mut has_session_json = false;
    let mut subdirs = Vec::new();
    for entry in entries.flatten() {
        let Ok(file_type) = entry.file_type() else {
            continue;
        };
        if file_type.is_symlink() {
            continue;
        }
        let path = entry.path();
        if file_type.is_file() && entry.file_name() == "session.json" {
            has_session_json = true;
        } else if file_type.is_dir() {
            subdirs.push(path);
        }
    }
    if has_session_json {
        out.push(dir.to_path_buf());
    }
    for sub in subdirs {
        collect_session_dirs(&sub, depth + 1, out);
    }
}

fn is_flock_held(path: &Path) -> bool {
    let Ok(file) = OpenOptions::new().read(true).write(true).open(path) else {
        return true;
    };
    // SAFETY: `file` owns the valid descriptor throughout `flock`.
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if rc == 0 {
        // SAFETY: release the lock immediately before closing.
        unsafe {
            libc::flock(file.as_raw_fd(), libc::LOCK_UN);
        }
        false
    } else {
        true
    }
}

fn holder_still_running(pid: libc::pid_t, lock_path: &Path) -> bool {
    if lock_path.exists() && !is_flock_held(lock_path) {
        return false;
    }
    // SAFETY: signal 0 checks process existence only.
    unsafe { libc::kill(pid, 0) == 0 }
}

fn is_holder_process(pid: libc::pid_t) -> bool {
    #[cfg(target_os = "linux")]
    {
        if let Ok(cmdline) = fs::read(format!("/proc/{pid}/cmdline")) {
            return cmdline.split(|&b| b == 0).any(|arg| arg == b"__holder");
        }
    }
    let Ok(output) = Command::new("ps")
        .args(["-ww", "-o", "args=", "-p", &pid.to_string()])
        .output()
    else {
        return false;
    };
    if !output.status.success() {
        return false;
    }
    let args = String::from_utf8_lossy(&output.stdout);
    args.split_whitespace().any(|tok| tok == "__holder")
}
