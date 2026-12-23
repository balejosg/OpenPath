//! Builds the forwarder policy from the endpoint's state files.
//!
//! The PowerShell agent does not write every file atomically. An input that
//! exists but cannot be read keeps the content last accepted; without one (at
//! start) it takes a fallback that never opens the classroom. Refusing to
//! serve would leave the machine without DNS.

use crate::files::Paths;
use openpath_core::domains::{protected_hosts_for, url_host};
use openpath_core::overlay::{overlay_domains, OverlayDocument, OverlayParams};
use openpath_core::time_util::{format_utc, parse_iso8601_utc};
use openpath_core::whitelist::{parse_whitelist_sections, WhitelistSections};
use openpath_dns_forwarder::{DnsFailureMode, DnsPolicyConfig, PortalMarkerMode};
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};

/// Absolute lifetime of a captive portal marker, however often it is re-armed.
const PORTAL_MARKER_MAX_SECONDS: i64 = 1800;
const DEFAULT_PRIMARY_DNS: &str = "8.8.8.8";
const DEFAULT_SECONDARY_DNS: &str = "8.8.4.4";

const CONFIG: &str = "config.json";
const WHITELIST: &str = "whitelist.txt";
const OVERLAY: &str = "runtime-dependency-overlay.json";
const MARKER: &str = "captive-portal-active.json";
const STALE: &str = "stale-failsafe-state.json";
const FAILURE: &str = "dns-failure-mode.json";
pub const INPUTS: [&str; 6] = [CONFIG, WHITELIST, OVERLAY, MARKER, STALE, FAILURE];

pub trait NetworkInfo: Send + Sync {
    /// DHCP-offered resolvers of the interfaces that hold a default route,
    /// those of the preferred route first.
    fn dhcp_resolvers(&self) -> Vec<Ipv4Addr>;
}

#[derive(Debug, Clone)]
pub struct LoadedPolicy {
    pub config: DnsPolicyConfig,
    pub sections: WhitelistSections,
    pub whitelist_present: bool,
    pub overlay_generation: i64,
    pub overlay_applied: i64,
    /// Inputs that exist but could not be read this time.
    pub rejected: Vec<&'static str>,
    /// SHA-256 of the bytes this policy was built from, `None` when the file
    /// is absent or was never readable.
    pub inputs: BTreeMap<&'static str, Option<String>>,
}

fn without_bom(bytes: &[u8]) -> &[u8] {
    bytes.strip_prefix(b"\xef\xbb\xbf").unwrap_or(bytes)
}

fn object(bytes: &[u8]) -> Option<Value> {
    serde_json::from_slice::<Value>(without_bom(bytes))
        .ok()
        .filter(Value::is_object)
}

fn readable(name: &str, bytes: &[u8]) -> bool {
    if name == WHITELIST {
        // A power cut leaves the file empty or zero-filled.
        return std::str::from_utf8(without_bom(bytes))
            .is_ok_and(|text| !text.trim().is_empty() && !text.contains('\0'));
    }
    object(bytes).is_some()
}

fn string_field<'a>(value: Option<&'a Value>, key: &str) -> Option<&'a str> {
    value?.get(key)?.as_str().filter(|text| !text.is_empty())
}

fn string_list(value: Option<&Value>, key: &str) -> Vec<String> {
    let Some(items) = value.and_then(|value| value.get(key)) else {
        return Vec::new();
    };
    match items {
        // ConvertTo-Json collapses a one-element array in some call shapes.
        Value::String(item) => vec![item.clone()],
        Value::Array(items) => items
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_string)
            .collect(),
        _ => Vec::new(),
    }
}

/// Parameters shared with the queue drainer so both apply the same overlay
/// admission rules.
pub fn overlay_params(sections: &WhitelistSections, control_domains: &[String]) -> OverlayParams {
    OverlayParams {
        ttl_days: 7,
        capacity: 300,
        whitelist: sections.whitelist.clone(),
        explicit_whitelist: sections.effective_explicit_whitelist(false).to_vec(),
        protected_hosts: protected_hosts_for(true, control_domains),
        blocked_subdomains: sections.blocked_subdomains.clone(),
    }
}

/// Remembers the last readable content of every input.
#[derive(Debug, Default)]
pub struct PolicyLoader {
    accepted: BTreeMap<&'static str, Vec<u8>>,
}

/// One load without history, as at service start.
pub fn load_policy(
    paths: &Paths,
    network: &dyn NetworkInfo,
    upstream_port: u16,
    now: i64,
) -> LoadedPolicy {
    PolicyLoader::default().load(paths, network, upstream_port, now)
}

impl PolicyLoader {
    fn refresh(&mut self, paths: &Paths) -> Vec<&'static str> {
        let mut rejected = Vec::new();
        for name in INPUTS {
            match std::fs::read(paths.data(name)) {
                Ok(bytes) if readable(name, &bytes) => {
                    self.accepted.insert(name, bytes);
                }
                Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                    self.accepted.remove(name);
                }
                _ => rejected.push(name),
            }
        }
        rejected
    }

    pub fn load(
        &mut self,
        paths: &Paths,
        network: &dyn NetworkInfo,
        upstream_port: u16,
        now: i64,
    ) -> LoadedPolicy {
        let rejected = self.refresh(paths);
        let text = |name: &str| {
            self.accepted
                .get(name)
                .map(|bytes| String::from_utf8_lossy(without_bom(bytes)).into_owned())
        };
        let json = |name: &str| self.accepted.get(name).and_then(|bytes| object(bytes));
        let config_json = json(CONFIG);
        let config_json = config_json.as_ref();
        let whitelist_text = text(WHITELIST);
        let sections = whitelist_text
            .as_deref()
            .map(parse_whitelist_sections)
            .unwrap_or_default();

        let configured_upstream = |key: &str, default: &str| -> Ipv4Addr {
            string_field(config_json, key)
                .and_then(|value| value.trim().parse().ok())
                .or_else(|| default.parse().ok())
                .unwrap_or(Ipv4Addr::LOCALHOST)
        };
        let primary = configured_upstream("primaryDNS", DEFAULT_PRIMARY_DNS);
        let secondary = configured_upstream("secondaryDNS", DEFAULT_SECONDARY_DNS);
        let socket = |address: Ipv4Addr| SocketAddr::new(IpAddr::V4(address), upstream_port);
        let offered = network.dhcp_resolvers();
        // A public resolver answers NXDOMAIN to the private name of a portal, and
        // the first NXDOMAIN wins the race. A configured one therefore stays out
        // of these groups when the network offers any other; a configured resolver
        // with a local address is the network's own.
        let configured_public = |address: Ipv4Addr| {
            (address == primary || address == secondary) && !is_local_network(address)
        };
        let offers_other = offered.iter().any(|&address| !configured_public(address));
        let mut portal_upstreams = Vec::new();
        for address in offered {
            if !address.is_loopback()
                && !address.is_unspecified()
                && !(offers_other && configured_public(address))
                && !portal_upstreams.contains(&socket(address))
                && portal_upstreams.len() < 2
            {
                portal_upstreams.push(socket(address));
            }
        }
        let mut primary_upstreams = vec![socket(primary)];
        if secondary != primary {
            primary_upstreams.push(socket(secondary));
        }

        let mut control_domains: Vec<String> = Vec::new();
        for key in ["whitelistUrl", "apiUrl"] {
            if let Some(host) = string_field(config_json, key).and_then(url_host) {
                if !control_domains.contains(&host) {
                    control_domains.push(host);
                }
            }
        }
        // The fail-safe is entered by the file existing, readable or not.
        let stale_failsafe_active = paths.stale_failsafe().exists();
        if stale_failsafe_active {
            let state = json(STALE);
            for domain in string_list(state.as_ref(), "controlDomains") {
                if !control_domains.contains(&domain) {
                    control_domains.push(domain);
                }
            }
        }

        let overlay_raw = text(OVERLAY);
        let overlay = OverlayDocument::from_optional_raw(overlay_raw.as_deref());
        let runtime_dependencies = overlay_domains(
            overlay_raw.as_deref(),
            false,
            &overlay_params(&sections, &control_domains),
            now,
            &format_utc(now),
        )
        .domains;

        let marker = json(MARKER).filter(|marker| marker_is_live(marker, now));
        let marker = marker.as_ref();
        let portal_marker_mode = match string_field(marker, "mode") {
            Some(mode) if mode.eq_ignore_ascii_case("limited") => PortalMarkerMode::Limited,
            Some(mode) if mode.eq_ignore_ascii_case("passthrough") => PortalMarkerMode::Passthrough,
            _ => PortalMarkerMode::None,
        };

        let failure_mode = json(FAILURE);
        let dns_failure_mode = match string_field(failure_mode.as_ref(), "mode") {
            Some(mode) if mode.eq_ignore_ascii_case("open") => DnsFailureMode::Open,
            Some(mode) if mode.eq_ignore_ascii_case("protected") => DnsFailureMode::Protected,
            _ => DnsFailureMode::None,
        };

        let max_domains = config_json
            .and_then(|value| value.get("maxDomains"))
            .and_then(Value::as_u64)
            .and_then(|value| usize::try_from(value).ok())
            .unwrap_or(0);

        let inputs = INPUTS
            .into_iter()
            .map(|name| {
                let hash = self.accepted.get(name).map(|bytes| {
                    Sha256::digest(bytes)
                        .iter()
                        .map(|byte| format!("{byte:02x}"))
                        .collect()
                });
                (name, hash)
            })
            .collect();
        LoadedPolicy {
            config: DnsPolicyConfig {
                max_domains,
                whitelisted_domains: sections.whitelist.clone(),
                blocked_subdomains: sections.blocked_subdomains.clone(),
                runtime_dependencies,
                captive_portal_domains: string_list(config_json, "captivePortalDomains"),
                allowed_hosts: string_list(marker, "allowedHosts"),
                control_domains,
                classroom_disabled: sections.is_disabled,
                portal_marker_mode,
                stale_failsafe_active,
                dns_failure_mode,
                primary_upstreams,
                portal_upstreams,
                portal_marker_upstream: string_field(marker, "upstreamDns")
                    .and_then(|value| value.trim().parse().ok())
                    .map(socket),
            },
            whitelist_present: whitelist_text.is_some(),
            overlay_generation: overlay.generation,
            overlay_applied: overlay.applied_generation,
            sections,
            rejected,
            inputs,
        }
    }
}

/// Private (RFC 1918), link-local or carrier-grade NAT.
fn is_local_network(address: Ipv4Addr) -> bool {
    let [first, second, ..] = address.octets();
    address.is_private() || address.is_link_local() || (first == 100 && second & 0xc0 == 64)
}

fn marker_is_live(marker: &Value, now: i64) -> bool {
    if marker.get("active").and_then(Value::as_bool) == Some(false) {
        return false;
    }
    let timestamp = |key: &str| string_field(Some(marker), key).and_then(parse_iso8601_utc);
    let Some(expires_at) = timestamp("expiresAt") else {
        return false;
    };
    let deadline = timestamp("since").map_or(expires_at, |since| {
        expires_at.min(since + PORTAL_MARKER_MAX_SECONDS)
    });
    now < deadline
}

/// True when `dns-engine.json` gives this service port 53. Without a record,
/// or with an unreadable one, the engine is Acrylic.
pub fn serves_dns(paths: &Paths) -> bool {
    let Some(record) = std::fs::read(paths.engine())
        .ok()
        .and_then(|bytes| object(&bytes))
    else {
        return false;
    };
    string_field(Some(&record), "activeEngine") == Some("openpathd")
        || string_field(Some(&record), "phase") == Some("switching")
}
