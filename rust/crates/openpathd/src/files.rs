//! Layout of `C:\OpenPath` and the file primitives shared with the PowerShell
//! agent: BOM-tolerant reads and atomic replacement.

use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

/// Grants unprivileged users read access to a file the native host consumes.
/// The data directory is administrators-only, so every replacement would
/// otherwise lose that access.
pub trait FileProtector: Send + Sync {
    fn make_student_readable(&self, path: &Path) -> io::Result<()>;
}

#[derive(Debug, Clone)]
pub struct Paths {
    pub root: PathBuf,
}

impl Paths {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self { root: root.into() }
    }

    pub fn data(&self, name: &str) -> PathBuf {
        self.root.join("data").join(name)
    }

    pub fn config(&self) -> PathBuf {
        self.data("config.json")
    }
    pub fn whitelist(&self) -> PathBuf {
        self.data("whitelist.txt")
    }
    pub fn overlay(&self) -> PathBuf {
        self.data("runtime-dependency-overlay.json")
    }
    pub fn portal_marker(&self) -> PathBuf {
        self.data("captive-portal-active.json")
    }
    pub fn stale_failsafe(&self) -> PathBuf {
        self.data("stale-failsafe-state.json")
    }
    pub fn failure_mode(&self) -> PathBuf {
        self.data("dns-failure-mode.json")
    }
    pub fn engine(&self) -> PathBuf {
        self.data("dns-engine.json")
    }
    pub fn dependency_queue(&self) -> PathBuf {
        self.data("runtime-dependency-queue")
    }
    pub fn recovery_queue(&self) -> PathBuf {
        self.data("captive-portal-recovery-queue")
    }
    pub fn worker_state(&self) -> PathBuf {
        self.data("runtime-dependency-worker-state.json")
    }
    pub fn agent_state(&self) -> PathBuf {
        self.data("openpathd-state.json")
    }
    pub fn audit_log(&self) -> PathBuf {
        self.data("runtime-dependency-audit.log")
    }
    pub fn log(&self) -> PathBuf {
        self.data("logs").join("openpath.log")
    }
    pub fn locks_dir(&self) -> PathBuf {
        self.data("locks")
    }
    pub fn lock_file(&self, name: &str) -> PathBuf {
        self.locks_dir().join(name)
    }
}

/// Reads a data file, `None` when absent. Windows PowerShell 5.1 writes UTF-8
/// with a BOM, which is stripped.
pub fn read_text(path: &Path) -> io::Result<Option<String>> {
    match fs::read(path) {
        Ok(bytes) => {
            let bytes = bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(&bytes);
            Ok(Some(String::from_utf8_lossy(bytes).into_owned()))
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error),
    }
}

/// Replaces `path` through a temporary file, applying the read grant before
/// the new content becomes visible.
pub fn write_atomic(
    path: &Path,
    contents: &[u8],
    protector: Option<&dyn FileProtector>,
) -> io::Result<()> {
    static SEQUENCE: AtomicU64 = AtomicU64::new(0);
    let name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("file");
    let temporary = path.with_file_name(format!(
        ".{name}.{}-{}.tmp",
        std::process::id(),
        SEQUENCE.fetch_add(1, Ordering::Relaxed)
    ));
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let result = (|| {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temporary)?;
        file.write_all(contents)?;
        file.sync_all()?;
        drop(file);
        if let Some(protector) = protector {
            protector.make_student_readable(&temporary)?;
        }
        replace(&temporary, path)
    })();
    if result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result
}

/// A reader that opened the target without delete sharing blocks the rename
/// for an instant on Windows.
fn replace(from: &Path, to: &Path) -> io::Result<()> {
    let mut attempt = 0;
    loop {
        match fs::rename(from, to) {
            Err(error) if attempt < 5 && error.kind() == io::ErrorKind::PermissionDenied => {
                attempt += 1;
                std::thread::sleep(Duration::from_millis(10 * attempt));
            }
            other => return other,
        }
    }
}
