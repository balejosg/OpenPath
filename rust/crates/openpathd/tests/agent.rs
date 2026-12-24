#![allow(clippy::unwrap_used, clippy::expect_used)]

mod support;

use openpath_core::overlay::OverlayDocument;
use openpathd::files::Paths;
use openpathd::health::check;
use openpathd::ipc_protocol::PipeMessage;
use openpathd::runtime::{Agent, AgentOptions, RunningAgent};
use serde_json::Value;
use std::sync::atomic::Ordering;
use std::time::Duration;
use support::*;

const NXDOMAIN: u8 = 3;
const NOERROR: u8 = 0;

fn options(upstream_port: u16) -> AgentOptions {
    AgentOptions {
        dns_address: "127.0.0.1:0".parse().unwrap(),
        upstream_port,
        heartbeat: Duration::from_millis(50),
        lock_timeout: Duration::from_millis(100),
    }
}

async fn start(name: &str) -> (TestRoot, RunningAgent, Fixture) {
    let paths = root(name);
    baseline(&paths);
    let (platform, fixture) = platform();
    let agent = Agent::start(paths.clone(), platform, options(upstream()))
        .await
        .unwrap();
    (paths, agent, fixture)
}

async fn rcode(agent: &RunningAgent, name: &str) -> u8 {
    let (address, name) = (agent.dns_address, name.to_string());
    tokio::task::spawn_blocking(move || ask(address, &name))
        .await
        .unwrap()
}

async fn eventually(mut condition: impl FnMut() -> bool) {
    for _ in 0..200 {
        if condition() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    panic!("condition not reached");
}

fn json(paths: &Paths, name: &str) -> Value {
    std::fs::read_to_string(paths.data(name))
        .ok()
        .and_then(|text| serde_json::from_str(&text).ok())
        .unwrap_or(Value::Null)
}

fn applied(paths: &Paths) -> i64 {
    std::fs::read_to_string(paths.data("runtime-dependency-overlay.json"))
        .map(|text| OverlayDocument::parse(&text).applied_generation)
        .unwrap_or(0)
}

#[tokio::test]
async fn serves_the_policy_and_publishes_its_state() {
    let (paths, agent, _fixture) = start("serve").await;
    assert_eq!(rcode(&agent, "allowed.org").await, NOERROR);
    assert_eq!(rcode(&agent, "unlisted.net").await, NXDOMAIN);
    let state = json(&paths, "openpathd-state.json");
    assert_eq!(state["policyMode"], "Protected");
    assert_eq!(state["dnsListening"], true);
    assert_eq!(
        state["functions"],
        serde_json::json!(["dns", "runtime-dependency"])
    );
    assert_eq!(
        state["upstreams"],
        serde_json::json!([format!("127.0.0.1:{}", agent.upstream_port)])
    );
    let worker = json(&paths, "runtime-dependency-worker-state.json");
    assert_eq!(worker["status"], "running");
    assert!(worker["heartbeatEpochMs"].as_i64().unwrap() > 0);
    let first = worker["heartbeatEpochMs"].as_i64().unwrap();
    eventually(|| {
        json(&paths, "runtime-dependency-worker-state.json")["heartbeatEpochMs"].as_i64()
            > Some(first)
    })
    .await;
}

#[tokio::test]
async fn a_queued_dependency_becomes_resolvable_and_is_stamped_applied() {
    let (paths, agent, fixture) = start("queue").await;
    assert_eq!(rcode(&agent, "cdn.net").await, NXDOMAIN);
    let flushes = fixture.flusher.0.load(Ordering::SeqCst);
    queue(&paths, "a", "allowed.org", "cdn.net");
    agent
        .triggers
        .dispatch(PipeMessage::RuntimeDependencyQueued);
    eventually(|| applied(&paths) == 1).await;
    assert_eq!(rcode(&agent, "cdn.net").await, NOERROR);
    assert!(fixture.flusher.0.load(Ordering::SeqCst) > flushes);
    eventually(|| json(&paths, "openpathd-state.json")["appliedOverlayGeneration"] == 1).await;
}

#[tokio::test]
async fn a_busy_writers_lock_delays_the_queue_and_keeps_the_heartbeat() {
    let (paths, agent, fixture) = start("busy").await;
    fixture.writer_held.store(true, Ordering::SeqCst);
    queue(&paths, "a", "allowed.org", "cdn.net");
    agent.triggers.queue();
    tokio::time::sleep(Duration::from_millis(300)).await;
    assert!(!paths.data("runtime-dependency-overlay.json").exists());
    let first = json(&paths, "runtime-dependency-worker-state.json")["heartbeatEpochMs"].as_i64();
    eventually(|| {
        json(&paths, "runtime-dependency-worker-state.json")["heartbeatEpochMs"].as_i64() > first
    })
    .await;
    fixture.writer_held.store(false, Ordering::SeqCst);
    eventually(|| applied(&paths) == 1).await;
}

#[tokio::test]
async fn an_unreadable_input_keeps_the_previous_policy() {
    let (paths, agent, _fixture) = start("keep").await;
    put(&paths, "config.json", "{");
    agent.triggers.files_changed();
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(rcode(&agent, "allowed.org").await, NOERROR);
    baseline(&paths);
    put(&paths, "whitelist.txt", "other.org\n");
    agent.triggers.files_changed();
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(rcode(&agent, "allowed.org").await, NXDOMAIN);
}

#[tokio::test]
async fn a_reload_confirms_the_new_file_only_once_it_is_served() {
    let (paths, agent, fixture) = start("confirm").await;
    let generation = json(&paths, "openpathd-state.json")["policyGeneration"].as_i64();
    put(&paths, "whitelist.txt", "other.org\n");
    let expected = sha256(&std::fs::read(paths.data("whitelist.txt")).unwrap());
    agent.triggers.dispatch(PipeMessage::ReloadDns);
    eventually(|| {
        json(&paths, "openpathd-state.json")["appliedInputs"]["whitelist.txt"] == expected.as_str()
    })
    .await;
    assert_eq!(rcode(&agent, "other.org").await, NOERROR);
    assert_eq!(rcode(&agent, "allowed.org").await, NXDOMAIN);
    assert!(json(&paths, "openpathd-state.json")["policyGeneration"].as_i64() > generation);

    // Nothing changed: neither a watcher event nor a student flooding the
    // pipe empties the Windows DNS cache.
    let flushes = fixture.flusher.0.load(Ordering::SeqCst);
    for _ in 0..50 {
        agent.triggers.dispatch(PipeMessage::ReloadDns);
        agent.triggers.files_changed();
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
    assert_eq!(fixture.flusher.0.load(Ordering::SeqCst), flushes);
    agent.shutdown().await;
}

#[tokio::test]
async fn starts_and_answers_with_any_input_unreadable() {
    for file in [
        "config.json",
        "whitelist.txt",
        "runtime-dependency-overlay.json",
        "captive-portal-active.json",
        "stale-failsafe-state.json",
        "dns-failure-mode.json",
    ] {
        let paths = root("boot");
        baseline(&paths);
        std::fs::write(paths.data(file), "\0\0").unwrap();
        let (platform, _fixture) = platform();
        let agent = Agent::start(paths.clone(), platform, options(upstream()))
            .await
            .unwrap();
        assert_eq!(rcode(&agent, "unlisted.net").await, NXDOMAIN, "{file}");
        assert_eq!(
            json(&paths, "openpathd-state.json")["rejectedInputs"],
            serde_json::json!([file])
        );
        agent.shutdown().await;
    }
}

#[tokio::test]
async fn an_unreadable_input_is_logged_once() {
    let (paths, agent, _fixture) = start("log-once").await;
    put(&paths, "config.json", "{");
    agent.triggers.files_changed();
    tokio::time::sleep(Duration::from_millis(300)).await;
    let log = std::fs::read_to_string(paths.data("logs/openpath.log")).unwrap();
    assert_eq!(log.matches("config.json").count(), 1, "{log}");
    agent.shutdown().await;
}

#[tokio::test]
async fn while_acrylic_is_the_engine_nothing_is_touched() {
    let paths = root("idle");
    baseline(&paths);
    put(
        &paths,
        "dns-engine.json",
        r#"{"activeEngine":"acrylic","phase":"stable"}"#,
    );
    let overlay = r#"{"version":1,"generation":3,"appliedGeneration":1,"entries":[]}"#;
    put(&paths, "runtime-dependency-overlay.json", overlay);
    let before = std::fs::read(paths.data("runtime-dependency-overlay.json")).unwrap();
    queue(&paths, "a", "allowed.org", "cdn.net");
    let (platform, _fixture) = platform();

    let agent = Agent::start_if_active(paths.clone(), platform, options(upstream()))
        .await
        .unwrap();

    assert!(agent.is_none());
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(paths.data("runtime-dependency-queue/a.json").exists());
    assert!(!paths.data("runtime-dependency-worker-state.json").exists());
    assert_eq!(
        std::fs::read(paths.data("runtime-dependency-overlay.json")).unwrap(),
        before
    );
    assert_eq!(json(&paths, "openpathd-state.json")["dnsListening"], false);
}

#[tokio::test]
async fn portal_expiry_and_a_new_dhcp_resolver_apply_without_any_file_change() {
    let paths = root("unprompted");
    baseline(&paths);
    let network = std::sync::Arc::new(Roaming::default());
    let (mut platform, _fixture) = platform();
    platform.network = network.clone();
    let now = openpath_core::time_util::current_unix_seconds();
    put(
        &paths,
        "captive-portal-active.json",
        &format!(
            r#"{{"active":true,"mode":"limited","since":"{}","expiresAt":"{}"}}"#,
            openpath_core::time_util::format_utc(now),
            openpath_core::time_util::format_utc(now + 2)
        ),
    );
    let agent = Agent::start(paths.clone(), platform, options(upstream()))
        .await
        .unwrap();
    assert_eq!(
        json(&paths, "openpathd-state.json")["policyMode"],
        "CaptivePortalLimited"
    );

    network
        .0
        .lock()
        .unwrap()
        .push("192.0.2.53".parse().unwrap());
    tokio::time::sleep(Duration::from_millis(2500)).await;

    let state = json(&paths, "openpathd-state.json");
    assert_eq!(state["policyMode"], "Protected");
    assert!(
        state["upstreams"].to_string().contains("192.0.2.53"),
        "{state}"
    );
    agent.shutdown().await;
}

#[tokio::test]
async fn a_stale_whitelist_publishes_the_portal_resolvers_it_serves_with() {
    let paths = root("stale-portal");
    baseline(&paths);
    put(&paths, "stale-failsafe-state.json", "{}");
    let network = std::sync::Arc::new(Roaming::default());
    network
        .0
        .lock()
        .unwrap()
        .push("192.0.2.53".parse().unwrap());
    let (mut platform, _fixture) = platform();
    platform.network = network;
    let agent = Agent::start(paths.clone(), platform, options(upstream()))
        .await
        .unwrap();

    let state = json(&paths, "openpathd-state.json");
    assert_eq!(state["policyMode"], "StaleFailsafe");
    assert!(
        state["upstreams"].to_string().contains("192.0.2.53"),
        "{state}"
    );
    assert_eq!(rcode(&agent, "allowed.org").await, NXDOMAIN);
    agent.shutdown().await;
}

#[tokio::test]
async fn the_published_upstreams_follow_the_default_route() {
    let paths = root("route");
    baseline(&paths);
    put(&paths, "config.json", r#"{"primaryDNS":"10.20.0.53"}"#);
    let network = std::sync::Arc::new(interfaces(
        &[("{wifi}", "10.20.0.53"), ("{wire}", "192.168.1.1")],
        &["{wifi}"],
    ));
    let (mut platform, _fixture) = platform();
    platform.network = network.clone();
    let agent = Agent::start(paths.clone(), platform, options(upstream()))
        .await
        .unwrap();
    let port = agent.upstream_port;
    let published = |addresses: &[&str]| {
        let expected: Vec<String> = addresses
            .iter()
            .map(|address| format!("{address}:{port}"))
            .collect();
        json(&paths, "openpathd-state.json")["upstreams"] == serde_json::json!(expected)
    };

    // Protected: the primary serves names and the portal, and is listed once.
    assert!(
        published(&["10.20.0.53", "8.8.4.4"]),
        "{}",
        json(&paths, "openpathd-state.json")
    );
    put(&paths, "dns-failure-mode.json", r#"{"mode":"open"}"#);
    agent.triggers.files_changed();
    eventually(|| published(&["10.20.0.53"])).await;

    // The cable is plugged in and the Wi-Fi left, then no network at all.
    *network.routes.lock().unwrap() = vec!["{wire}"];
    eventually(|| published(&["192.168.1.1"])).await;
    network.routes.lock().unwrap().clear();
    eventually(|| published(&["10.20.0.53", "8.8.4.4"])).await;
    agent.shutdown().await;
}

#[tokio::test]
async fn a_recovery_request_launches_the_recovery_script() {
    let (_paths, agent, fixture) = start("recovery").await;
    agent
        .triggers
        .dispatch(PipeMessage::CaptivePortalRecoveryQueued);
    eventually(|| fixture.recovery.0.load(Ordering::SeqCst) == 1).await;
}

#[tokio::test]
async fn shutting_down_stops_the_dns_server() {
    let (_paths, agent, _fixture) = start("stop").await;
    let address = agent.dns_address;
    agent.shutdown().await;
    assert!(std::net::UdpSocket::bind(address).is_ok());
}

#[tokio::test]
async fn the_health_check_probes_without_writing_anything() {
    let paths = root("health");
    baseline(&paths);
    let report = check(&paths, &Network(Vec::new()), upstream(), NOW).await;
    assert!(report.ok, "{report:?}");
    assert_eq!(report.allowed_domain.as_deref(), Some("allowed.org"));
    assert!(!paths.data("openpathd-state.json").exists());
}

/// The name that must be refused cannot sit below a domain a school may allow.
#[tokio::test]
async fn the_health_check_passes_when_the_school_allows_example_com() {
    let paths = root("health-example");
    baseline(&paths);
    put(
        &paths,
        "whitelist.txt",
        "## WHITELIST\r\nexample.com\r\nexample.org\r\n",
    );
    let report = check(&paths, &Network(Vec::new()), upstream(), NOW).await;
    assert!(report.ok, "{report:?}");
}

#[tokio::test]
async fn the_health_check_fails_when_the_allowed_domain_does_not_resolve() {
    let paths = root("health-dead");
    baseline(&paths);
    let dead = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    let report = check(
        &paths,
        &Network(Vec::new()),
        dead.local_addr().unwrap().port(),
        NOW,
    )
    .await;
    assert!(!report.ok);
    assert!(report.probe && !report.allowed);
}

/// The caller asks Acrylic for the reported name to see whether the network works,
/// and Acrylic answers an IP address by itself, also without a network.
#[tokio::test]
async fn the_health_check_never_reports_a_server_that_is_an_ip_address() {
    let paths = root("health-ip");
    put(
        &paths,
        "config.json",
        r#"{"primaryDNS":"127.0.0.1","whitelistUrl":"https://192.0.2.10:8443/w/x/whitelist.txt","apiUrl":"https://192.0.2.10:8443"}"#,
    );
    put(
        &paths,
        "whitelist.txt",
        "## WHITELIST\r\na.org\r\nb.org\r\nc.org\r\nd.org\r\n",
    );
    let dead = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    let port = dead.local_addr().unwrap().port();
    let report = check(&paths, &Network(Vec::new()), port, NOW).await;
    assert_eq!(
        report.allowed_domain.as_deref(),
        Some("www.msftconnecttest.com")
    );
}

/// The native host reports `ready` from what the worker publishes, so an
/// application cannot wait for the next periodic heartbeat.
#[tokio::test]
async fn publishes_the_applied_generation_without_waiting_for_the_heartbeat() {
    let paths = root("heartbeat-after-apply");
    baseline(&paths);
    let (platform, _fixture) = platform();
    let mut slow = options(upstream());
    slow.heartbeat = Duration::from_secs(60);
    let agent = Agent::start(paths.clone(), platform, slow).await.unwrap();

    queue(&paths, "a", "allowed.org", "fresh.cdn.net");
    agent.triggers.queue();

    eventually(|| json(&paths, "runtime-dependency-worker-state.json")["appliedGeneration"] == 1)
        .await;
    agent.shutdown().await;
}

/// A script holds the writers mutex while it waits for the confirmation.
#[tokio::test]
async fn a_reload_is_confirmed_while_the_queue_waits_for_the_writers_lock() {
    let paths = root("confirm-locked");
    baseline(&paths);
    let (platform, fixture) = platform();
    let mut patient = options(upstream());
    patient.lock_timeout = Duration::from_secs(10);
    let agent = Agent::start(paths.clone(), platform, patient)
        .await
        .unwrap();
    fixture.writer_held.store(true, Ordering::SeqCst);
    queue(&paths, "a", "allowed.org", "cdn.net");
    agent.triggers.queue();
    tokio::time::sleep(Duration::from_millis(200)).await;

    put(&paths, "whitelist.txt", "allowed.org\nother.org\n");
    let expected = sha256(&std::fs::read(paths.data("whitelist.txt")).unwrap());
    agent.triggers.dispatch(PipeMessage::ReloadDns);
    eventually(|| {
        json(&paths, "openpathd-state.json")["appliedInputs"]["whitelist.txt"] == expected.as_str()
    })
    .await;
    assert_eq!(rcode(&agent, "other.org").await, NOERROR);
    assert!(paths.data("runtime-dependency-queue/a.json").exists());

    fixture.writer_held.store(false, Ordering::SeqCst);
    eventually(|| applied(&paths) == 1).await;
    agent.shutdown().await;
}
