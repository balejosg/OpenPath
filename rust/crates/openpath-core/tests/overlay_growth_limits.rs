#![allow(clippy::unwrap_used, clippy::expect_used)]

use openpath_core::overlay::{update_overlay_limited, GrowthLimits, OverlayParams};

fn params() -> OverlayParams {
    OverlayParams {
        ttl_days: 7,
        capacity: 300,
        whitelist: vec!["allowed.org".into(), "other.org".into(), "known.net".into()],
        explicit_whitelist: vec![],
        protected_hosts: vec![],
        blocked_subdomains: vec![],
    }
}

const LIMITS: GrowthLimits = GrowthLimits {
    max_per_anchor: 2,
    rate_limit: 3,
    rate_window_seconds: 300,
};

fn request(anchor: &str, dependency: &str) -> String {
    format!(
        "{{\"anchorHost\":\"{anchor}\",\"dependencyHost\":\"{dependency}\",\"requestType\":\"script\"}}\n"
    )
}

const NOW: i64 = 1_800_000_000;
const NOW_ISO: &str = "2027-01-15T08:00:00Z";

#[test]
fn per_anchor_capacity_rejects_only_new_pairs() {
    let lines = request("allowed.org", "a.cdn.com") + &request("allowed.org", "b.cdn.com");
    let first = update_overlay_limited(None, &lines, &params(), &LIMITS, NOW, NOW_ISO);
    assert_eq!(first.update.processed, 2);

    let again = request("allowed.org", "c.cdn.com") + &request("allowed.org", "a.cdn.com");
    let second = update_overlay_limited(
        Some(&first.update.serialized),
        &again,
        &params(),
        &LIMITS,
        NOW + 10,
        "2027-01-15T08:00:10Z",
    );
    assert_eq!(
        second.update.processed, 1,
        "an existing pair still refreshes"
    );
    assert_eq!(second.limit_rejected.len(), 1);
    assert_eq!(second.limit_rejected[0].reason, "anchor-capacity");
    assert_eq!(second.limit_rejected[0].dependency_host, "c.cdn.com");
}

#[test]
fn the_machine_wide_rate_limit_counts_recent_first_seen_entries() {
    let lines: String = [
        ("allowed.org", "a.cdn.com"),
        ("allowed.org", "b.cdn.com"),
        ("other.org", "c.cdn.com"),
        ("other.org", "d.cdn.com"),
    ]
    .iter()
    .map(|(anchor, dependency)| request(anchor, dependency))
    .collect();
    let first = update_overlay_limited(None, &lines, &params(), &LIMITS, NOW, NOW_ISO);
    assert_eq!(first.update.processed, 3);
    assert_eq!(first.limit_rejected[0].reason, "rate-limit");
    assert_eq!(first.accepted.len(), 3);

    let later = update_overlay_limited(
        Some(&first.update.serialized),
        &request("other.org", "d.cdn.com"),
        &params(),
        &LIMITS,
        NOW + 301,
        "2027-01-15T08:05:01Z",
    );
    assert_eq!(later.accepted.len(), 1, "the window slides");
}

#[test]
fn an_already_whitelisted_dependency_is_not_recorded() {
    let update = update_overlay_limited(
        None,
        &request("allowed.org", "img.known.net"),
        &params(),
        &LIMITS,
        NOW,
        NOW_ISO,
    );
    assert!(update.update.document.entries.is_empty());
    assert!(update.accepted.is_empty());
}
