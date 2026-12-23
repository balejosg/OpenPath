//! `--health-check`: the rehearsal before the engine switch. Loads the real
//! policy and probes a throwaway listener; writes nothing and leaves port 53
//! and the service alone.

use crate::files::Paths;
use crate::policy_loader::{load_policy, NetworkInfo};
use arc_swap::ArcSwap;
use openpath_dns_forwarder::policy::CONTROL_PROBE_NAME;
use openpath_dns_forwarder::{Decision, DnsPolicySnapshot, DnsServer, PolicyMode};
use serde::Serialize;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use std::time::Duration;
use tokio::net::UdpSocket;

/// `.invalid` is reserved: nothing above this name can be in a whitelist.
const UNLISTED_NAME: &str = "openpath-health-unlisted.invalid";
const NXDOMAIN: u8 = 3;

#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct HealthReport {
    pub ok: bool,
    pub probe: bool,
    pub allowed: bool,
    pub unlisted: bool,
    /// Tried last; the caller retries it through the current engine to tell a
    /// network outage from an engine failure.
    pub allowed_domain: Option<String>,
    pub mode: String,
    pub rejected_inputs: Vec<&'static str>,
    pub error: Option<String>,
}

/// Response code and answer count of one `A` query.
async fn query(server: SocketAddr, name: &str) -> Option<(u8, u16)> {
    let socket = UdpSocket::bind("127.0.0.1:0").await.ok()?;
    let mut packet = vec![0x4f, 0x50, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
    for label in name.split('.') {
        packet.push(u8::try_from(label.len()).ok()?);
        packet.extend_from_slice(label.as_bytes());
    }
    packet.extend_from_slice(&[0, 0, 1, 0, 1]);
    socket.send_to(&packet, server).await.ok()?;
    let mut reply = [0u8; 4096];
    let length = tokio::time::timeout(Duration::from_secs(3), socket.recv(&mut reply))
        .await
        .ok()?
        .ok()?;
    (length >= 12).then(|| (reply[3] & 0x0f, u16::from_be_bytes([reply[6], reply[7]])))
}

pub async fn check(
    paths: &Paths,
    network: &dyn NetworkInfo,
    upstream_port: u16,
    now: i64,
) -> HealthReport {
    let mut report = HealthReport::default();
    let loaded = load_policy(paths, network, upstream_port, now);
    // Reported, not fatal: the service starts with these too.
    report.rejected_inputs = loaded.rejected.clone();
    let snapshot = DnsPolicySnapshot::from_config(&loaded.config);
    let mode = snapshot.mode();
    report.mode = mode.as_str().to_string();
    let candidates: Vec<String> = loaded
        .config
        .whitelisted_domains
        .iter()
        .take(4)
        .chain(loaded.config.control_domains.iter())
        .map(String::as_str)
        .chain(["www.msftconnecttest.com"])
        // Acrylic answers an address by itself, so it says nothing about the network.
        .filter(|name| name.parse::<IpAddr>().is_err())
        .filter(|name| matches!(snapshot.decide(name, 1), Decision::Forward(_)))
        .map(str::to_string)
        .take(5)
        .collect();
    let refuses_unlisted = snapshot.decide(UNLISTED_NAME, 1) == Decision::NxDomain;

    let slot = Arc::new(ArcSwap::from_pointee(snapshot));
    let server = match DnsServer::bind(SocketAddr::from(([127, 0, 0, 1], 0)), slot).await {
        Ok(server) => server,
        Err(error) => {
            report.error = Some(error.to_string());
            return report;
        }
    };
    let Ok(address) = server.local_addr() else {
        report.error = Some("no local address".to_string());
        return report;
    };
    let server = server.spawn();

    report.probe = query(address, CONTROL_PROBE_NAME).await.is_some();
    for candidate in candidates {
        report.allowed_domain = Some(candidate.clone());
        if matches!(query(address, &candidate).await, Some((0, answers)) if answers > 0) {
            report.allowed = true;
            break;
        }
    }
    // A disabled classroom forwards everything, so nothing is refused.
    report.unlisted = mode == PolicyMode::FailOpen
        || (refuses_unlisted && matches!(query(address, UNLISTED_NAME).await, Some((NXDOMAIN, _))));
    server.abort();
    report.ok = report.probe && report.allowed && report.unlisted;
    report
}
