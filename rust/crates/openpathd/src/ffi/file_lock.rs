use crate::locks::OsMutex;
use crate::security::PRIVILEGED_LOCK_DIR_SDDL;
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};
use windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT;

const ERROR_SHARING_VIOLATION: i32 = 32;
const ERROR_LOCK_VIOLATION: i32 = 33;
const RETRY_INTERVAL: Duration = Duration::from_millis(25);

/// An exclusive lock file under `data\locks\` shared with `EndpointLocks.ps1`.
///
/// The directory carries a protected DACL granting access only to SYSTEM and
/// Administrators, preventing standard users from squatting or holding the lock.
pub struct FileLock {
    path: PathBuf,
    held: Option<File>,
}

fn ensure_not_reparse_point(path: &Path) -> Result<(), String> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            if (meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
                return Err(format!("lock path is a reparse point: {}", path.display()));
            }
            Ok(())
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error.to_string()),
    }
}

impl FileLock {
    pub fn open(path: PathBuf) -> Result<Self, String> {
        let parent = path
            .parent()
            .ok_or_else(|| format!("lock path has no parent directory: {}", path.display()))?;
        fs::create_dir_all(parent).map_err(|error| error.to_string())?;
        ensure_not_reparse_point(parent)?;
        crate::ffi::file_acl::set_protected_dacl(parent, PRIVILEGED_LOCK_DIR_SDDL)
            .map_err(|error| error.to_string())?;
        ensure_not_reparse_point(&path)?;
        Ok(Self { path, held: None })
    }
}

impl OsMutex for FileLock {
    fn acquire(&mut self, timeout: Duration) -> Result<bool, String> {
        if let Some(parent) = self.path.parent() {
            ensure_not_reparse_point(parent)?;
        }
        let deadline = Instant::now() + timeout;
        loop {
            ensure_not_reparse_point(&self.path)?;
            match OpenOptions::new()
                .read(true)
                .write(true)
                .create(true)
                .truncate(false)
                .share_mode(0)
                .open(&self.path)
            {
                Ok(mut file) => {
                    let _ = file.set_len(0);
                    let marker = format!("held pid={}\n", std::process::id());
                    let _ = file.write_all(marker.as_bytes());
                    let _ = file.flush();
                    self.held = Some(file);
                    return Ok(true);
                }
                Err(error)
                    if matches!(
                        error.raw_os_error(),
                        Some(ERROR_SHARING_VIOLATION | ERROR_LOCK_VIOLATION)
                    ) =>
                {
                    let now = Instant::now();
                    if now >= deadline {
                        return Ok(false);
                    }
                    let remaining = deadline.saturating_duration_since(now);
                    std::thread::sleep(remaining.min(RETRY_INTERVAL));
                }
                Err(error) => return Err(error.to_string()),
            }
        }
    }

    fn release(&mut self) {
        if let Some(mut file) = self.held.take() {
            let _ = file.set_len(0);
            let _ = file.flush();
            drop(file);
        }
    }
}
