//! Exchange of the active service binary. Windows allows renaming a running
//! image, so the previous one stays next to it as `*.prev.exe`. The state
//! machine around this (health gate, engine record, rollback) belongs to the
//! PowerShell agent.

use std::fs::{self, OpenOptions};
use std::io;
use std::path::{Path, PathBuf};

pub fn previous_path(active: &Path) -> PathBuf {
    active.with_extension("prev.exe")
}

/// Copies `staged` over `active`, keeping the old binary as the previous one.
pub fn swap_in(staged: &Path, active: &Path) -> io::Result<()> {
    if let Some(parent) = active.parent() {
        fs::create_dir_all(parent)?;
    }
    let incoming = active.with_extension("new.exe");
    fs::copy(staged, &incoming)?;
    OpenOptions::new().write(true).open(&incoming)?.sync_all()?;

    let previous = previous_path(active);
    let had_active = active.exists();
    if had_active {
        fs::rename(active, &previous)?;
    }
    if let Err(error) = fs::rename(&incoming, active) {
        if had_active {
            fs::rename(&previous, active)?;
        }
        return Err(error);
    }
    Ok(())
}

/// Puts the previous binary back in place of the active one.
pub fn restore_previous(active: &Path) -> io::Result<()> {
    let previous = previous_path(active);
    if !previous.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            "no previous service binary",
        ));
    }
    let discarded = active.with_extension("failed.exe");
    if active.exists() {
        fs::rename(active, &discarded)?;
    }
    fs::rename(&previous, active)?;
    let _ = fs::remove_file(discarded);
    Ok(())
}
