#![allow(clippy::unwrap_used, clippy::expect_used)]

mod support;

use openpath_core::overlay::OverlayDocument;
use openpathd::queue_drainer::{drain_queue, seal_applied, DrainSettings};
use support::*;

fn overlay(paths: &openpathd::files::Paths) -> OverlayDocument {
    let text = std::fs::read_to_string(paths.data("runtime-dependency-overlay.json")).unwrap();
    OverlayDocument::parse(&text)
}

fn pending(paths: &openpathd::files::Paths) -> usize {
    std::fs::read_dir(paths.data("runtime-dependency-queue"))
        .unwrap()
        .count()
}

#[test]
fn drains_multiline_bom_requests_audits_them_and_keeps_the_overlay_readable() {
    let paths = root("drain");
    baseline(&paths);
    queue(&paths, "a", "allowed.org", "cdn.net");
    queue(&paths, "b", "stranger.org", "evil.net");
    put(&paths, "runtime-dependency-queue/c.json", "not json");
    let protector = Protector::default();

    let outcome = drain_queue(&paths, &DrainSettings::default(), &protector, NOW).unwrap();

    assert_eq!(
        (outcome.processed, outcome.rejected, outcome.changed),
        (1, 2, true)
    );
    assert_eq!(pending(&paths), 0);
    let document = overlay(&paths);
    assert_eq!((document.generation, document.applied_generation), (1, 0));
    assert_eq!(document.entries.len(), 1);
    assert!(!protector.0.lock().unwrap().is_empty());
    let audit = std::fs::read_to_string(paths.data("runtime-dependency-audit.log")).unwrap();
    assert!(audit.contains(
        "event=accepted anchor=allowed.org dependency=cdn.net type=script reason=new-dependency"
    ));
    assert!(outcome
        .log_lines
        .iter()
        .any(|line| line.contains("anchor-not-whitelisted")));

    assert_eq!(seal_applied(&paths, &protector, NOW).unwrap(), 1);
    assert_eq!(overlay(&paths).applied_generation, 1);
    assert_eq!(
        seal_applied(&paths, &protector, NOW).unwrap(),
        1,
        "idempotent"
    );
}

#[test]
fn a_disabled_or_missing_whitelist_leaves_the_queue_pending() {
    let paths = root("disabled");
    baseline(&paths);
    queue(&paths, "a", "allowed.org", "cdn.net");
    put(&paths, "whitelist.txt", "# DESACTIVADO\n");
    let outcome = drain_queue(
        &paths,
        &DrainSettings::default(),
        &Protector::default(),
        NOW,
    )
    .unwrap();
    assert!(!outcome.changed);
    assert_eq!(pending(&paths), 1);
    std::fs::remove_file(paths.data("whitelist.txt")).unwrap();
    drain_queue(
        &paths,
        &DrainSettings::default(),
        &Protector::default(),
        NOW,
    )
    .unwrap();
    assert_eq!(pending(&paths), 1);
}

#[test]
fn a_flooded_queue_is_bounded_per_pass_and_oversized_files_are_dropped() {
    let paths = root("flood");
    baseline(&paths);
    for index in 0..250 {
        queue(
            &paths,
            &format!("f{index:03}"),
            "allowed.org",
            &format!("h{index}.cdn.net"),
        );
    }
    put(
        &paths,
        "runtime-dependency-queue/big.json",
        &" ".repeat(100_000),
    );
    let settings = DrainSettings::default();
    let outcome = drain_queue(&paths, &settings, &Protector::default(), NOW).unwrap();
    assert!(outcome.remaining);
    assert!(pending(&paths) >= 51);
    assert_eq!(
        overlay(&paths).entries.len(),
        settings.limits.max_per_anchor
    );
    drain_queue(&paths, &settings, &Protector::default(), NOW).unwrap();
    assert_eq!(pending(&paths), 0);
}

/// `Get-OpenPathRuntimeDependencyOverlaySettings` defaults.
#[test]
fn limits_match_the_powershell_overlay() {
    let settings = DrainSettings::default();
    assert_eq!(settings.ttl_days, 7);
    assert_eq!(settings.capacity, 300);
    assert_eq!(settings.limits.max_per_anchor, 32);
    assert_eq!(settings.limits.rate_limit, 60);
    assert_eq!(settings.limits.rate_window_seconds, 300);
}
