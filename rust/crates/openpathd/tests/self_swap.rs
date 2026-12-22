#![allow(clippy::unwrap_used, clippy::expect_used)]

use openpathd::self_swap::{previous_path, restore_previous, swap_in};
use std::fs;
use std::path::PathBuf;

fn dir(name: &str) -> PathBuf {
    let path = std::env::temp_dir().join(format!("openpathd-swap-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&path);
    fs::create_dir_all(&path).unwrap();
    path
}

#[test]
fn swap_keeps_the_previous_binary_and_restore_brings_it_back() {
    let root = dir("cycle");
    let (staged, active) = (root.join("staged.exe"), root.join("openpathd.exe"));
    fs::write(&active, b"old").unwrap();
    fs::write(&staged, b"new").unwrap();

    swap_in(&staged, &active).unwrap();
    assert_eq!(fs::read(&active).unwrap(), b"new");
    assert_eq!(previous_path(&active), root.join("openpathd.prev.exe"));
    assert_eq!(fs::read(previous_path(&active)).unwrap(), b"old");
    assert_eq!(
        fs::read(&staged).unwrap(),
        b"new",
        "the staged artifact is copied, not moved"
    );

    restore_previous(&active).unwrap();
    assert_eq!(fs::read(&active).unwrap(), b"old");
}

#[test]
fn first_install_has_no_previous_binary() {
    let root = dir("first");
    let (staged, active) = (
        root.join("staged.exe"),
        root.join("bin").join("openpathd.exe"),
    );
    fs::write(&staged, b"new").unwrap();
    swap_in(&staged, &active).unwrap();
    assert_eq!(fs::read(&active).unwrap(), b"new");
    assert!(restore_previous(&active).is_err());
    assert_eq!(fs::read(&active).unwrap(), b"new");
}

#[test]
fn a_missing_staged_binary_leaves_the_active_one_alone() {
    let root = dir("missing");
    let active = root.join("openpathd.exe");
    fs::write(&active, b"old").unwrap();
    assert!(swap_in(&root.join("nope.exe"), &active).is_err());
    assert_eq!(fs::read(&active).unwrap(), b"old");
}

/// A power cut between the two renames leaves no active binary.
#[test]
fn restore_works_when_the_active_binary_is_missing() {
    let dir = dir("restore-missing");
    let active = dir.join("openpathd.exe");
    std::fs::write(previous_path(&active), b"old").unwrap();
    restore_previous(&active).unwrap();
    assert_eq!(std::fs::read(&active).unwrap(), b"old");
}
