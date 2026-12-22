#![allow(clippy::unwrap_used, clippy::expect_used)]

mod support;

use openpath_dns_forwarder::{DnsFailureMode, DnsPolicySnapshot, PolicyMode};
use openpathd::policy_loader::{load_policy, serves_dns, PolicyLoader};
use support::*;

fn mode(paths: &openpathd::files::Paths) -> PolicyMode {
    let loaded = load_policy(paths, &Network(Vec::new()), 53, NOW);
    DnsPolicySnapshot::from_config(&loaded.config).mode()
}

#[test]
fn maps_the_endpoint_files_to_a_policy() {
    let paths = root("map");
    baseline(&paths);
    let network = Network(vec![
        "10.0.0.1".parse().unwrap(),
        "127.0.0.1".parse().unwrap(),
        "10.0.0.2".parse().unwrap(),
        "10.0.0.3".parse().unwrap(),
    ]);
    let config = load_policy(&paths, &network, 53, NOW).config;
    assert_eq!(config.whitelisted_domains, ["allowed.org"]);
    assert_eq!(config.blocked_subdomains, ["bad.allowed.org"]);
    assert_eq!(config.captive_portal_domains, ["portal.school.org"]);
    assert_eq!(
        config.control_domains,
        ["control.school.org", "api.school.org"]
    );
    assert_eq!(config.primary_upstreams, ["127.0.0.1:53".parse().unwrap()]);
    assert_eq!(
        config.portal_upstreams,
        [
            "10.0.0.1:53".parse().unwrap(),
            "10.0.0.2:53".parse().unwrap()
        ]
    );
}

#[test]
fn live_overlay_dependencies_are_included_and_expired_or_blocked_ones_are_not() {
    let paths = root("overlay");
    baseline(&paths);
    let entry = |dependency: &str, expires: &str| {
        format!(
            r#"{{"anchorHost":"allowed.org","dependencyHost":"{dependency}","requestTypes":["script"],"expiresAt":"{expires}"}}"#
        )
    };
    put(
        &paths,
        "runtime-dependency-overlay.json",
        &format!(
            r#"{{"version":1,"generation":4,"appliedGeneration":3,"entries":[{},{},{}]}}"#,
            entry("cdn.net", "2027-02-01T00:00:00.0000000Z"),
            entry("old.net", "2027-01-01T00:00:00.0000000Z"),
            entry("bad.allowed.org", "2027-02-01T00:00:00Z"),
        ),
    );
    let loaded = load_policy(&paths, &Network(Vec::new()), 53, NOW);
    assert_eq!(loaded.config.runtime_dependencies, ["cdn.net"]);
    assert_eq!((loaded.overlay_generation, loaded.overlay_applied), (4, 3));
}

#[test]
fn a_limited_portal_marker_expires_at_the_earlier_of_expiry_and_lifetime() {
    let paths = root("marker");
    baseline(&paths);
    let marker = |since: &str, expires: &str| {
        format!(
            r#"{{"active":true,"mode":"limited","since":"{since}","expiresAt":"{expires}","allowedHosts":["login.net"],"upstreamDns":"10.9.9.9"}}"#
        )
    };
    put(
        &paths,
        "captive-portal-active.json",
        &marker("2027-01-15T09:50:00.0000000+02:00", "2027-01-15T08:05:00Z"),
    );
    let loaded = load_policy(&paths, &Network(Vec::new()), 53, NOW);
    assert_eq!(loaded.config.allowed_hosts, ["login.net"]);
    assert_eq!(
        loaded.config.portal_marker_upstream,
        Some("10.9.9.9:53".parse().unwrap())
    );
    assert_eq!(mode(&paths), PolicyMode::CaptivePortalLimited);

    // Re-armed past the 30 minute absolute cap.
    put(
        &paths,
        "captive-portal-active.json",
        &marker("2027-01-15T07:00:00Z", "2027-01-15T08:05:00Z"),
    );
    assert_eq!(mode(&paths), PolicyMode::Protected);
    // Past its own expiry.
    put(
        &paths,
        "captive-portal-active.json",
        &marker("2027-01-15T07:59:00Z", "2027-01-15T07:59:30Z"),
    );
    assert_eq!(mode(&paths), PolicyMode::Protected);
}

#[test]
fn stale_failsafe_failure_mode_and_disabled_classroom_select_their_modes() {
    let paths = root("modes");
    baseline(&paths);
    put(
        &paths,
        "stale-failsafe-state.json",
        r#"{"controlDomains":["rescue.school.org"]}"#,
    );
    assert_eq!(mode(&paths), PolicyMode::StaleFailsafe);
    assert!(load_policy(&paths, &Network(Vec::new()), 53, NOW)
        .config
        .control_domains
        .contains(&"rescue.school.org".to_string()));
    put(&paths, "dns-failure-mode.json", r#"{"mode":"open"}"#);
    assert_eq!(mode(&paths), PolicyMode::FailOpen);
    std::fs::remove_file(paths.data("dns-failure-mode.json")).unwrap();
    put(&paths, "whitelist.txt", "# DESACTIVADO\n");
    assert_eq!(mode(&paths), PolicyMode::FailOpen);
}

/// Truncated, empty and zero-filled, as a power cut leaves them.
const UNREADABLE: [&str; 3] = ["{\"mode\"", "", "\0\0\0\0"];

#[test]
fn each_unreadable_input_takes_its_fallback_and_is_reported() {
    for garbage in UNREADABLE {
        for file in [
            "config.json",
            "whitelist.txt",
            "runtime-dependency-overlay.json",
            "captive-portal-active.json",
            "stale-failsafe-state.json",
            "dns-failure-mode.json",
        ] {
            // A truncated whitelist of plain text cannot be told apart.
            if file == "whitelist.txt" && garbage.starts_with('{') {
                continue;
            }
            let paths = root("fallback");
            baseline(&paths);
            std::fs::write(paths.data(file), garbage).unwrap();
            let loaded = load_policy(&paths, &Network(Vec::new()), 53, NOW);
            assert_eq!(loaded.rejected, [file], "{file} {garbage:?}");
            assert_eq!(loaded.inputs[file], None, "{file}");
            let config = &loaded.config;
            let allowed = |name: &str| config.whitelisted_domains.iter().any(|d| d == name);
            let mode = DnsPolicySnapshot::from_config(config).mode();
            match file {
                "whitelist.txt" => {
                    assert_eq!(mode, PolicyMode::Protected);
                    assert!(config.whitelisted_domains.is_empty());
                    assert!(!config.classroom_disabled);
                    assert!(config
                        .control_domains
                        .contains(&"api.school.org".to_string()));
                    assert!(!loaded.whitelist_present);
                }
                "config.json" => {
                    assert_eq!(config.primary_upstreams[0].ip().to_string(), "8.8.8.8");
                    assert!(config.control_domains.is_empty());
                    assert!(config.captive_portal_domains.is_empty());
                    assert!(allowed("allowed.org"));
                }
                "stale-failsafe-state.json" => {
                    assert_eq!(mode, PolicyMode::StaleFailsafe);
                    assert!(config
                        .control_domains
                        .contains(&"api.school.org".to_string()));
                }
                _ => {
                    assert_eq!(mode, PolicyMode::Protected, "{file}");
                    assert!(config.runtime_dependencies.is_empty());
                    assert!(allowed("allowed.org"));
                }
            }
        }
    }
}

#[test]
fn an_input_that_turns_unreadable_keeps_its_last_good_content() {
    let paths = root("last-good");
    baseline(&paths);
    let mut loader = PolicyLoader::default();
    let first = loader.load(&paths, &Network(Vec::new()), 53, NOW);
    std::fs::write(paths.data("whitelist.txt"), "").unwrap();
    put(&paths, "dns-failure-mode.json", r#"{"mode":"open"}"#);
    let second = loader.load(&paths, &Network(Vec::new()), 53, NOW);
    assert_eq!(second.rejected, ["whitelist.txt"]);
    assert_eq!(
        second.inputs["whitelist.txt"],
        first.inputs["whitelist.txt"]
    );
    assert_eq!(second.config.whitelisted_domains, ["allowed.org"]);
    // The other files keep applying.
    assert_eq!(second.config.dns_failure_mode, DnsFailureMode::Open);
}

#[test]
fn applied_inputs_hash_the_bytes_on_disk() {
    let paths = root("hashes");
    baseline(&paths);
    let loaded = load_policy(&paths, &Network(Vec::new()), 53, NOW);
    let bytes = std::fs::read(paths.data("whitelist.txt")).unwrap();
    assert_eq!(loaded.inputs["whitelist.txt"], Some(sha256(&bytes)));
    assert_eq!(loaded.inputs["dns-failure-mode.json"], None);
    assert_eq!(loaded.inputs.len(), 6);
    assert!(loaded.rejected.is_empty());
}

#[test]
fn only_the_engine_record_grants_port_53() {
    let paths = root("engine");
    assert!(!serves_dns(&paths), "no record means Acrylic");
    for (record, expected) in [
        (r#"{"activeEngine":"acrylic","phase":"stable"}"#, false),
        (r#"{"activeEngine":"acrylic","phase":"switching"}"#, true),
        (r#"{"activeEngine":"openpathd","phase":"stable"}"#, true),
        ("garbage", false),
    ] {
        put(&paths, "dns-engine.json", record);
        assert_eq!(serves_dns(&paths), expected, "{record}");
    }
}
