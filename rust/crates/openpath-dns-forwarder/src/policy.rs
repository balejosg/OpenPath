//! In-memory DNS policy snapshot and exact Phase 2A decision matrix.
//!
//! Modes (`Protected`, `CaptivePortalLimited`, `StaleFailsafe`, `FailOpen`)
//! are resolved when the snapshot is built. Hot-path lookups use `FxHashSet`
//! tables and never touch the filesystem or block.

use crate::sslip;
use crate::wire::{TYPE_A, TYPE_ANY};
use openpath_core::contract_constants::WINDOWS_CAPTIVE_PORTAL_PROBE_DOMAINS;
use openpath_core::domains::{normalize_runtime_dependency_host, protected_hosts_for};
use rustc_hash::FxHashSet;
use serde::{Deserialize, Deserializer};
use std::net::{Ipv4Addr, SocketAddr};
use std::str::FromStr;

pub const DEFAULT_MAX_DOMAINS: usize = 500;
pub const CONTROL_PROBE_NAME: &str = "openpath-control.local";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PolicyMode {
    Protected,
    CaptivePortalLimited,
    StaleFailsafe,
    FailOpen,
}

impl PolicyMode {
    pub fn as_str(self) -> &'static str {
        match self {
            PolicyMode::Protected => "Protected",
            PolicyMode::CaptivePortalLimited => "CaptivePortalLimited",
            PolicyMode::StaleFailsafe => "StaleFailsafe",
            PolicyMode::FailOpen => "FailOpen",
        }
    }
}

impl FromStr for PolicyMode {
    type Err = ();

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        match value.trim().to_ascii_lowercase().as_str() {
            "protected" => Ok(PolicyMode::Protected),
            "captiveportallimited" => Ok(PolicyMode::CaptivePortalLimited),
            "stalefailsafe" => Ok(PolicyMode::StaleFailsafe),
            "failopen" => Ok(PolicyMode::FailOpen),
            _ => Err(()),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum PortalMarkerMode {
    #[default]
    None,
    Limited,
    Passthrough,
}

impl PortalMarkerMode {
    fn from_wire(value: &str) -> Self {
        match value.trim().to_ascii_lowercase().as_str() {
            "limited" => PortalMarkerMode::Limited,
            "passthrough" => PortalMarkerMode::Passthrough,
            _ => PortalMarkerMode::None,
        }
    }
}

impl<'de> Deserialize<'de> for PortalMarkerMode {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = Option::<String>::deserialize(deserializer)?;
        Ok(value
            .as_deref()
            .map(PortalMarkerMode::from_wire)
            .unwrap_or_default())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum DnsFailureMode {
    #[default]
    None,
    Protected,
    Open,
}

impl DnsFailureMode {
    fn from_wire(value: &str) -> Self {
        match value.trim().to_ascii_lowercase().as_str() {
            "open" => DnsFailureMode::Open,
            "protected" => DnsFailureMode::Protected,
            _ => DnsFailureMode::None,
        }
    }
}

impl<'de> Deserialize<'de> for DnsFailureMode {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        let value = Option::<String>::deserialize(deserializer)?;
        Ok(value
            .as_deref()
            .map(DnsFailureMode::from_wire)
            .unwrap_or_default())
    }
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct DnsPolicyConfig {
    pub max_domains: usize,
    pub whitelisted_domains: Vec<String>,
    pub blocked_subdomains: Vec<String>,
    pub runtime_dependencies: Vec<String>,
    pub captive_portal_domains: Vec<String>,
    pub allowed_hosts: Vec<String>,
    pub control_domains: Vec<String>,
    pub classroom_disabled: bool,
    pub portal_marker_mode: PortalMarkerMode,
    pub stale_failsafe_active: bool,
    pub dns_failure_mode: DnsFailureMode,
    pub primary_upstreams: Vec<SocketAddr>,
    pub portal_upstreams: Vec<SocketAddr>,
    pub portal_marker_upstream: Option<SocketAddr>,
}

impl Default for DnsPolicyConfig {
    fn default() -> Self {
        Self {
            max_domains: DEFAULT_MAX_DOMAINS,
            whitelisted_domains: Vec::new(),
            blocked_subdomains: Vec::new(),
            runtime_dependencies: Vec::new(),
            captive_portal_domains: Vec::new(),
            allowed_hosts: Vec::new(),
            control_domains: Vec::new(),
            classroom_disabled: false,
            portal_marker_mode: PortalMarkerMode::None,
            stale_failsafe_active: false,
            dns_failure_mode: DnsFailureMode::None,
            primary_upstreams: Vec::new(),
            portal_upstreams: Vec::new(),
            portal_marker_upstream: None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UpstreamGroup {
    Primary,
    Portal,
    Marker,
    Open,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Decision {
    NxDomain,
    NoData,
    SynthesizeA(Ipv4Addr),
    Forward(UpstreamGroup),
}

#[derive(Debug, Clone)]
pub struct DnsPolicySnapshot {
    mode: PolicyMode,
    primary_upstreams: Vec<SocketAddr>,
    portal_upstreams: Vec<SocketAddr>,
    marker_upstreams: Vec<SocketAddr>,
    open_upstreams: Vec<SocketAddr>,
    blocked: FxHashSet<String>,
    /// `x` of every `*.x` rule: its subdomains are blocked, `x` is not.
    blocked_below: FxHashSet<String>,
    essential: FxHashSet<String>,
    whitelisted: FxHashSet<String>,
    runtime_exact: FxHashSet<String>,
    portal_domains: FxHashSet<String>,
    allowed_hosts: FxHashSet<String>,
    control_domains: FxHashSet<String>,
    probe_domains: FxHashSet<String>,
}

fn dedup_upstreams(values: &[SocketAddr]) -> Vec<SocketAddr> {
    let mut out = Vec::new();
    for address in values {
        if !out.contains(address) {
            out.push(*address);
        }
    }
    out
}

fn normalize_loose_domain(value: &str) -> Option<String> {
    let normalized = value.trim().trim_end_matches('.').to_ascii_lowercase();
    if normalized.is_empty() {
        None
    } else {
        Some(normalized)
    }
}

/// Mirrors `Test-OpenPathDomainFormat`: shared allowlist domain format.
fn normalize_whitelisted_domain(value: &str) -> Option<String> {
    let trimmed = value.trim();
    if trimmed.len() < 4 || trimmed.len() > 253 {
        return None;
    }
    let lowered = trimmed.to_ascii_lowercase();
    if lowered.ends_with(".local") {
        return None;
    }
    let labels: Vec<&str> = lowered.split('.').collect();
    if labels.len() < 2 {
        return None;
    }
    let last = labels[labels.len() - 1];
    if !(2..=63).contains(&last.len()) || !last.bytes().all(|byte| byte.is_ascii_lowercase()) {
        return None;
    }
    for label in &labels[..labels.len() - 1] {
        if label.is_empty() || label.len() > 63 {
            return None;
        }
        let bytes = label.as_bytes();
        if !bytes
            .iter()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || *byte == b'-')
        {
            return None;
        }
        if bytes[0] == b'-' || bytes[bytes.len() - 1] == b'-' {
            return None;
        }
    }
    Some(lowered)
}

fn normalized_set<F>(values: &[String], mut normalize: F) -> FxHashSet<String>
where
    F: FnMut(&str) -> Option<String>,
{
    let mut set = FxHashSet::default();
    for value in values {
        if let Some(normalized) = normalize(value) {
            set.insert(normalized);
        }
    }
    set
}

fn normalize_qname(qname: &str) -> String {
    qname.trim().trim_end_matches('.').to_ascii_lowercase()
}

fn domain_in_set(qname: &str, set: &FxHashSet<String>) -> bool {
    if qname.is_empty() {
        return false;
    }
    let mut candidate = qname;
    loop {
        if set.contains(candidate) {
            return true;
        }
        let Some(dot) = candidate.find('.') else {
            return false;
        };
        candidate = &candidate[dot + 1..];
        if candidate.is_empty() {
            return false;
        }
    }
}

fn normalize_runtime_host(value: &str) -> Option<String> {
    normalize_runtime_dependency_host(value)
}

impl DnsPolicySnapshot {
    pub fn from_config(config: &DnsPolicyConfig) -> Self {
        let control_domains = normalized_set(&config.control_domains, normalize_runtime_host);
        let control_domain_values: Vec<String> = config.control_domains.clone();
        let essential: FxHashSet<String> = protected_hosts_for(true, &control_domain_values)
            .into_iter()
            .collect();
        let blocked_below = normalized_set(&config.blocked_subdomains, |rule| {
            normalize_runtime_host(rule.trim().strip_prefix("*.")?)
        });
        let blocked = normalized_set(&config.blocked_subdomains, normalize_runtime_host)
            .into_iter()
            .filter(|domain| !essential.contains(domain))
            .collect();

        let max_domains = if config.max_domains == 0 {
            DEFAULT_MAX_DOMAINS
        } else {
            config.max_domains
        };
        let whitelisted: FxHashSet<String> = config
            .whitelisted_domains
            .iter()
            .filter_map(|domain| normalize_whitelisted_domain(domain))
            .take(max_domains)
            .collect();

        let runtime_exact = normalized_set(&config.runtime_dependencies, normalize_runtime_host);
        let portal_domains = normalized_set(&config.captive_portal_domains, normalize_loose_domain);
        let allowed_hosts = normalized_set(&config.allowed_hosts, normalize_loose_domain);
        let mut probe_domains = FxHashSet::default();
        for domain in WINDOWS_CAPTIVE_PORTAL_PROBE_DOMAINS {
            if let Some(normalized) = normalize_loose_domain(domain) {
                probe_domains.insert(normalized);
            }
        }

        let mode = if config.classroom_disabled
            || config.dns_failure_mode == DnsFailureMode::Open
            || config.portal_marker_mode == PortalMarkerMode::Passthrough
        {
            PolicyMode::FailOpen
        } else if config.portal_marker_mode == PortalMarkerMode::Limited {
            PolicyMode::CaptivePortalLimited
        } else if config.stale_failsafe_active {
            PolicyMode::StaleFailsafe
        } else {
            PolicyMode::Protected
        };

        let primary_upstreams = dedup_upstreams(&config.primary_upstreams);
        let portal_upstreams = dedup_upstreams(&config.portal_upstreams);
        let marker_upstreams = match config.portal_marker_upstream {
            Some(address) => vec![address],
            None if !portal_upstreams.is_empty() => portal_upstreams.clone(),
            None => primary_upstreams.clone(),
        };
        let open_upstreams = if portal_upstreams.is_empty() {
            primary_upstreams.clone()
        } else {
            portal_upstreams.clone()
        };

        Self {
            mode,
            primary_upstreams,
            portal_upstreams,
            marker_upstreams,
            open_upstreams,
            blocked,
            blocked_below,
            essential,
            whitelisted,
            runtime_exact,
            portal_domains,
            allowed_hosts,
            control_domains,
            probe_domains,
        }
    }

    pub fn mode(&self) -> PolicyMode {
        self.mode
    }

    pub fn upstreams_for(&self, group: UpstreamGroup) -> &[SocketAddr] {
        match group {
            UpstreamGroup::Primary => &self.primary_upstreams,
            UpstreamGroup::Portal => &self.portal_upstreams,
            UpstreamGroup::Marker => &self.marker_upstreams,
            UpstreamGroup::Open => &self.open_upstreams,
        }
    }

    pub fn decide(&self, qname: &str, qtype: u16) -> Decision {
        let normalized = normalize_qname(qname);
        if normalized.is_empty() {
            return Decision::NxDomain;
        }
        if normalized == CONTROL_PROBE_NAME {
            return Decision::NxDomain;
        }
        if self.mode == PolicyMode::FailOpen {
            return Decision::Forward(UpstreamGroup::Open);
        }
        match self.mode {
            PolicyMode::Protected => self.decide_protected(&normalized, qtype),
            PolicyMode::CaptivePortalLimited => self.decide_limited(&normalized, qtype),
            PolicyMode::StaleFailsafe => self.decide_stale(&normalized, qtype),
            PolicyMode::FailOpen => Decision::Forward(UpstreamGroup::Open),
        }
    }

    /// The closest rule decides, so that a block never cuts an essential or a
    /// control host below it: without them the machine cannot get the next list.
    fn is_blocked(&self, qname: &str) -> bool {
        let mut candidate = qname;
        loop {
            if self.blocked.contains(candidate) {
                return true;
            }
            if self.essential.contains(candidate) {
                return false;
            }
            let Some((_, parent)) = candidate.split_once('.') else {
                return false;
            };
            if self.blocked_below.contains(parent) {
                return true;
            }
            candidate = parent;
        }
    }

    fn sslip_decision(qtype: u16, ip: Ipv4Addr) -> Decision {
        if qtype == TYPE_A || qtype == TYPE_ANY {
            Decision::SynthesizeA(ip)
        } else {
            Decision::NoData
        }
    }

    /// A subdomain of a listed name that encodes an address has that same address, so it
    /// is answered here. Forwarded, sslip.io could read another address in the extra labels.
    fn listed_sslip_subdomain_decision(
        qname: &str,
        qtype: u16,
        ip: Ipv4Addr,
        listed: &FxHashSet<String>,
    ) -> Decision {
        let mut candidate = qname;
        while let Some((_, parent)) = candidate.split_once('.') {
            if listed.contains(parent) && sslip::extract_ipv4(parent) == Some(ip) {
                return Self::sslip_decision(qtype, ip);
            }
            candidate = parent;
        }
        Decision::NxDomain
    }

    /// Permanent split DNS: the declared portal resolves before anyone logs in,
    /// through the resolvers of the network when it offers others.
    fn portal_decision(&self, qname: &str) -> Option<Decision> {
        if !domain_in_set(qname, &self.portal_domains) {
            return None;
        }
        Some(Decision::Forward(if self.portal_upstreams.is_empty() {
            UpstreamGroup::Primary
        } else {
            UpstreamGroup::Portal
        }))
    }

    fn decide_protected(&self, qname: &str, qtype: u16) -> Decision {
        if self.is_blocked(qname) {
            return Decision::NxDomain;
        }
        if let Some(decision) = self.portal_decision(qname) {
            return decision;
        }
        if self.whitelisted.contains(qname) {
            if let Some(ip) = sslip::extract_ipv4(qname) {
                return Self::sslip_decision(qtype, ip);
            }
            return Decision::Forward(UpstreamGroup::Primary);
        }
        if self.runtime_exact.contains(qname) {
            return Decision::Forward(UpstreamGroup::Primary);
        }
        if domain_in_set(qname, &self.essential) {
            if sslip::extract_ipv4(qname).is_some() {
                return Decision::NxDomain;
            }
            return Decision::Forward(UpstreamGroup::Primary);
        }
        if domain_in_set(qname, &self.whitelisted) {
            if let Some(ip) = sslip::extract_ipv4(qname) {
                return Self::listed_sslip_subdomain_decision(qname, qtype, ip, &self.whitelisted);
            }
            return Decision::Forward(UpstreamGroup::Primary);
        }
        Decision::NxDomain
    }

    fn decide_limited(&self, qname: &str, qtype: u16) -> Decision {
        if self.portal_domains.contains(qname) {
            if let Some(ip) = sslip::extract_ipv4(qname) {
                return Self::sslip_decision(qtype, ip);
            }
            return Decision::Forward(UpstreamGroup::Marker);
        }
        if self.allowed_hosts.contains(qname) || self.probe_domains.contains(qname) {
            return Decision::Forward(UpstreamGroup::Marker);
        }
        if domain_in_set(qname, &self.portal_domains) {
            if let Some(ip) = sslip::extract_ipv4(qname) {
                return Self::listed_sslip_subdomain_decision(
                    qname,
                    qtype,
                    ip,
                    &self.portal_domains,
                );
            }
            return Decision::Forward(UpstreamGroup::Marker);
        }
        Decision::NxDomain
    }

    fn decide_stale(&self, qname: &str, qtype: u16) -> Decision {
        if self.is_blocked(qname) {
            return Decision::NxDomain;
        }
        // Behind a portal the whitelist cannot be downloaded until someone logs in.
        if let Some(decision) = self.portal_decision(qname) {
            return decision;
        }
        if self.control_domains.contains(qname) {
            if let Some(ip) = sslip::extract_ipv4(qname) {
                return Self::sslip_decision(qtype, ip);
            }
            return Decision::Forward(UpstreamGroup::Primary);
        }
        if domain_in_set(qname, &self.control_domains) || domain_in_set(qname, &self.essential) {
            if sslip::extract_ipv4(qname).is_some() {
                return Decision::NxDomain;
            }
            return Decision::Forward(UpstreamGroup::Primary);
        }
        Decision::NxDomain
    }
}

impl FromStr for DnsPolicySnapshot {
    type Err = String;

    fn from_str(json: &str) -> Result<Self, Self::Err> {
        let config: DnsPolicyConfig =
            serde_json::from_str(json).map_err(|error| error.to_string())?;
        Ok(Self::from_config(&config))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config() -> DnsPolicyConfig {
        DnsPolicyConfig::default()
    }

    #[test]
    fn mode_precedence() {
        let mut cfg = config();
        cfg.stale_failsafe_active = true;
        assert_eq!(
            DnsPolicySnapshot::from_config(&cfg).mode(),
            PolicyMode::StaleFailsafe
        );
        cfg.portal_marker_mode = PortalMarkerMode::Limited;
        assert_eq!(
            DnsPolicySnapshot::from_config(&cfg).mode(),
            PolicyMode::CaptivePortalLimited
        );
        cfg.classroom_disabled = true;
        assert_eq!(
            DnsPolicySnapshot::from_config(&cfg).mode(),
            PolicyMode::FailOpen
        );
    }

    #[test]
    fn a_wildcard_block_covers_the_subdomains_and_not_the_domain() {
        let mut cfg = config();
        cfg.whitelisted_domains = vec!["example.test".to_string()];
        cfg.runtime_dependencies = vec!["cdn.ads.example.test".to_string()];
        cfg.blocked_subdomains = vec!["*.ads.example.test".to_string()];
        let snapshot = DnsPolicySnapshot::from_config(&cfg);
        for name in [
            "x.ads.example.test",
            "y.x.ads.example.test",
            "cdn.ads.example.test",
        ] {
            assert_eq!(snapshot.decide(name, TYPE_A), Decision::NxDomain, "{name}");
        }
        for name in ["ads.example.test", "www.example.test", "xads.example.test"] {
            assert_eq!(
                snapshot.decide(name, TYPE_A),
                Decision::Forward(UpstreamGroup::Primary),
                "{name}"
            );
        }

        cfg.stale_failsafe_active = true;
        cfg.control_domains = vec!["example.test".to_string()];
        assert_eq!(
            DnsPolicySnapshot::from_config(&cfg).decide("x.ads.example.test", TYPE_A),
            Decision::NxDomain
        );
    }

    #[test]
    fn no_block_cuts_a_control_host_below_it() {
        // Without its control host the machine could never download the fix.
        for rule in ["school.test", "*.school.test"] {
            let mut cfg = config();
            cfg.control_domains = vec!["api.school.test".to_string()];
            cfg.whitelisted_domains = vec!["school.test".to_string()];
            cfg.blocked_subdomains = vec![rule.to_string(), "bad.api.school.test".to_string()];
            for stale in [false, true] {
                cfg.stale_failsafe_active = stale;
                let snapshot = DnsPolicySnapshot::from_config(&cfg);
                for (name, expected) in [
                    ("api.school.test", Decision::Forward(UpstreamGroup::Primary)),
                    ("bad.api.school.test", Decision::NxDomain),
                    ("other.school.test", Decision::NxDomain),
                ] {
                    assert_eq!(
                        snapshot.decide(name, TYPE_A),
                        expected,
                        "{rule} {name} stale={stale}"
                    );
                }
            }
        }
    }

    #[test]
    fn a_stale_whitelist_still_opens_the_declared_portal() {
        // Without the portal nobody can log in, and the whitelist stays stale.
        let mut cfg = config();
        cfg.stale_failsafe_active = true;
        cfg.control_domains = vec!["api.control.test".to_string()];
        cfg.whitelisted_domains = vec!["old.allowed.test".to_string()];
        cfg.captive_portal_domains = vec!["portal.school.test".to_string()];
        cfg.portal_upstreams = vec!["192.0.2.53:53".parse().unwrap()];
        let snapshot = DnsPolicySnapshot::from_config(&cfg);
        for name in ["portal.school.test", "login.portal.school.test"] {
            assert_eq!(
                snapshot.decide(name, TYPE_A),
                Decision::Forward(UpstreamGroup::Portal),
                "{name}"
            );
        }
        assert_eq!(
            snapshot.decide("old.allowed.test", TYPE_A),
            Decision::NxDomain
        );

        cfg.portal_upstreams.clear();
        assert_eq!(
            DnsPolicySnapshot::from_config(&cfg).decide("portal.school.test", TYPE_A),
            Decision::Forward(UpstreamGroup::Primary)
        );

        cfg.blocked_subdomains = vec!["login.portal.school.test".to_string()];
        assert_eq!(
            DnsPolicySnapshot::from_config(&cfg).decide("login.portal.school.test", TYPE_A),
            Decision::NxDomain
        );
    }

    #[test]
    fn a_listed_sslip_name_covers_its_subdomains_with_its_own_address() {
        let listed = "site.203.0.113.10.sslip.io";
        let own = Decision::SynthesizeA(Ipv4Addr::new(203, 0, 113, 10));
        let mut cfg = config();
        cfg.whitelisted_domains = vec![listed.to_string(), "sslip.io".to_string()];
        cfg.captive_portal_domains = vec!["portal.198-51-100-20.sslip.io".to_string()];
        cfg.blocked_subdomains = vec![format!("ads.{listed}")];
        let policy = DnsPolicySnapshot::from_config(&cfg);

        assert_eq!(policy.decide(&format!("a.b.{listed}"), TYPE_A), own);
        assert_eq!(policy.decide(&format!("192-0-2-7.{listed}"), TYPE_A), own);
        assert_eq!(
            policy.decide(&format!("cdn.{listed}"), 28),
            Decision::NoData
        );
        for denied in [
            format!("ads.{listed}"),
            "other.203.0.113.10.sslip.io".to_string(),
            "203.0.113.10.sslip.io".to_string(),
            // Listing sslip.io itself does not open every address.
            "192.0.2.7.sslip.io".to_string(),
        ] {
            assert_eq!(
                policy.decide(&denied, TYPE_A),
                Decision::NxDomain,
                "{denied}"
            );
        }

        cfg.portal_marker_mode = PortalMarkerMode::Limited;
        let limited = DnsPolicySnapshot::from_config(&cfg);
        assert_eq!(
            limited.decide("cdn.portal.198-51-100-20.sslip.io", TYPE_A),
            Decision::SynthesizeA(Ipv4Addr::new(198, 51, 100, 20))
        );
        assert_eq!(
            limited.decide(&format!("cdn.{listed}"), TYPE_A),
            Decision::NxDomain
        );
    }

    #[test]
    fn normalizes_whitelisted_domains_and_truncates() {
        let mut cfg = config();
        cfg.max_domains = 2;
        cfg.whitelisted_domains = vec![
            "one.example.test".to_string(),
            "bad_local".to_string(),
            "two.example.test".to_string(),
            "three.example.test".to_string(),
        ];
        let snapshot = DnsPolicySnapshot::from_config(&cfg);
        assert_eq!(
            snapshot.decide("one.example.test", TYPE_A),
            Decision::Forward(UpstreamGroup::Primary)
        );
        assert_eq!(
            snapshot.decide("two.example.test", TYPE_A),
            Decision::Forward(UpstreamGroup::Primary)
        );
        assert_eq!(
            snapshot.decide("three.example.test", TYPE_A),
            Decision::NxDomain
        );
    }
}
