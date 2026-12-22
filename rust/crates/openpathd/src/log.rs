//! Appends to `openpath.log` in the `Write-OpenPathLog` format. The file is
//! opened per line so PowerShell can rotate it.

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::Path;
use std::time::Duration;

fn timestamp() -> String {
    #[cfg(windows)]
    {
        crate::ffi::clock::local_timestamp()
    }
    #[cfg(not(windows))]
    {
        openpath_core::time_util::format_log_timestamp(
            openpath_core::time_util::current_unix_millis(),
        )
        .chars()
        .take(19)
        .collect()
    }
}

pub fn write(path: &Path, level: &str, message: &str) {
    let line = format!(
        "{} [{level}] [openpathd] [PID:{}] {message}\r\n",
        timestamp(),
        std::process::id()
    );
    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    for attempt in 1..=3 {
        let opened = OpenOptions::new().append(true).create(true).open(path);
        if opened
            .and_then(|mut file| file.write_all(line.as_bytes()))
            .is_ok()
        {
            return;
        }
        std::thread::sleep(Duration::from_millis(20 * attempt));
    }
}

pub fn info(path: &Path, message: &str) {
    write(path, "INFO", message);
}

pub fn warn(path: &Path, message: &str) {
    write(path, "WARN", message);
}
