//! Local policy snapshot and the deterministic policy decision order.

use crate::domains;
use crate::whitelist::{has_local_content_rule, has_loopback_rule, WhitelistSections};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::net::IpAddr;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DecisionKind {
    Allowed,
    Blocked,
    Unknown,
}

impl DecisionKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            DecisionKind::Allowed => "allowed",
            DecisionKind::Blocked => "blocked",
            DecisionKind::Unknown => "unknown",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PolicyDecision {
    pub decision: DecisionKind,
    pub reason: String,
    pub active: Option<bool>,
    pub in_whitelist: bool,
    pub version: String,
}

#[derive(Debug, Clone)]
pub struct PolicySnapshot {
    pub known: bool,
    pub active: bool,
    pub version: String,
    pub error: Option<String>,
    pub sections: WhitelistSections,
    pub runtime_dependencies: Vec<String>,
    pub protected_hosts: Vec<String>,
    pub captive_hosts: Vec<String>,
}

impl PolicySnapshot {
    pub fn unavailable(error: impl Into<String>) -> Self {
        Self {
            known: false,
            active: false,
            version: String::new(),
            error: Some(error.into()),
            sections: WhitelistSections::default(),
            runtime_dependencies: Vec::new(),
            protected_hosts: Vec::new(),
            captive_hosts: Vec::new(),
        }
    }
}

/// Computes the Linux policy version material (matches openpath-native-host.py).
pub fn linux_policy_version(
    whitelist_raw: &[u8],
    disabled_flag: bool,
    protected_and_captive: &[String],
) -> String {
    let mut hasher = Sha256::new();
    hasher.update(whitelist_raw);
    hasher.update(if disabled_flag {
        b"\0disabled".as_slice()
    } else {
        b"\0active".as_slice()
    });
    let mut sorted = protected_and_captive.to_vec();
    sorted.sort();
    hasher.update(sorted.join("\n").as_bytes());
    hasher
        .finalize()
        .iter()
        .map(|byte| format!("{:02x}", byte))
        .collect()
}

/// Computes the Windows policy version (whitelist mirror + NUL + native state).
pub fn windows_policy_version(whitelist_raw: &[u8], state_raw: &[u8]) -> String {
    windows_policy_version_with_markers(whitelist_raw, state_raw, &[])
}

/// Computes the Windows policy version with optional dynamic state markers.
/// Empty `markers` yields the exact same digest as `windows_policy_version`.
pub fn windows_policy_version_with_markers(
    whitelist_raw: &[u8],
    state_raw: &[u8],
    markers: &[&str],
) -> String {
    let mut hasher = Sha256::new();
    hasher.update(whitelist_raw);
    hasher.update([0u8]);
    hasher.update(state_raw);
    for marker in markers {
        hasher.update([0u8]);
        hasher.update(marker.as_bytes());
    }
    hasher
        .finalize()
        .iter()
        .map(|byte| format!("{:02x}", byte))
        .collect()
}

fn normalized_entries(entries: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut result = Vec::new();
    for entry in entries {
        let normalized = entry.trim().trim_end_matches('.').to_ascii_lowercase();
        if !normalized.is_empty() && seen.insert(normalized.clone()) {
            result.push(normalized);
        }
    }
    result
}

fn host_matches_normalized(host: &str, entries: &[String]) -> bool {
    entries
        .iter()
        .any(|entry| host == entry || host.ends_with(&format!(".{entry}")))
}

/// Pre-normalized policy view so a batch `check` builds each allowlist once
/// instead of re-normalizing and de-duplicating it for every domain.
pub struct PreparedPolicy<'a> {
    snapshot: &'a PolicySnapshot,
    whitelist_set: Vec<String>,
    blocked_subdomains: Vec<String>,
    protected_hosts: Vec<String>,
    captive_hosts: Vec<String>,
    runtime_dependencies: HashSet<&'a str>,
}

impl<'a> PreparedPolicy<'a> {
    pub fn new(snapshot: &'a PolicySnapshot) -> Self {
        Self::new_for_platform(snapshot, true)
    }

    /// Builds the policy view for the active platform layout. Linux matches
    /// whitelist and blocked-subdomain entries with the lenient Python
    /// normalization; Windows keeps the strict C# normalization.
    pub fn new_for_platform(snapshot: &'a PolicySnapshot, windows_layout: bool) -> Self {
        let lenient = !windows_layout;
        Self {
            snapshot,
            whitelist_set: domains::policy_whitelist_matches(&snapshot.sections, lenient),
            blocked_subdomains: domains::policy_blocked_subdomain_matches(
                &snapshot.sections,
                lenient,
            ),
            protected_hosts: normalized_entries(&snapshot.protected_hosts),
            captive_hosts: normalized_entries(&snapshot.captive_hosts),
            runtime_dependencies: snapshot
                .runtime_dependencies
                .iter()
                .map(String::as_str)
                .collect(),
        }
    }

    pub fn decide(&self, domain: &str) -> PolicyDecision {
        let snapshot = self.snapshot;
        let normalized = domain.trim().trim_end_matches('.').to_ascii_lowercase();
        if !snapshot.known || snapshot.version.is_empty() {
            return PolicyDecision {
                decision: DecisionKind::Unknown,
                reason: snapshot
                    .error
                    .clone()
                    .unwrap_or_else(|| "policy-unavailable".to_string()),
                active: None,
                in_whitelist: false,
                version: String::new(),
            };
        }
        let version = snapshot.version.clone();
        if !snapshot.active || snapshot.sections.is_disabled {
            return PolicyDecision {
                decision: DecisionKind::Allowed,
                reason: "policy-inactive".to_string(),
                active: Some(false),
                in_whitelist: true,
                version,
            };
        }
        if host_matches_normalized(&normalized, &self.protected_hosts) {
            return PolicyDecision {
                decision: DecisionKind::Allowed,
                reason: "protected-infrastructure".to_string(),
                active: Some(true),
                in_whitelist: true,
                version,
            };
        }
        if domains::is_loopback_host(&normalized) {
            if has_loopback_rule(&snapshot.sections.whitelist) {
                return PolicyDecision {
                    decision: DecisionKind::Allowed,
                    reason: "loopback".to_string(),
                    active: Some(true),
                    in_whitelist: true,
                    version,
                };
            }
            return PolicyDecision {
                decision: DecisionKind::Blocked,
                reason: "loopback-not-allowed".to_string(),
                active: Some(true),
                in_whitelist: false,
                version,
            };
        }
        if host_matches_normalized(&normalized, &self.blocked_subdomains) {
            return PolicyDecision {
                decision: DecisionKind::Blocked,
                reason: "blocked-subdomain".to_string(),
                active: Some(true),
                in_whitelist: false,
                version,
            };
        }
        if domains::whitelist_set_covers(&normalized, &self.whitelist_set) {
            return PolicyDecision {
                decision: DecisionKind::Allowed,
                reason: "whitelist-domain".to_string(),
                active: Some(true),
                in_whitelist: true,
                version,
            };
        }
        if self.runtime_dependencies.contains(normalized.as_str()) {
            return PolicyDecision {
                decision: DecisionKind::Allowed,
                reason: "runtime-dependency-exact".to_string(),
                active: Some(true),
                in_whitelist: true,
                version,
            };
        }
        if host_matches_normalized(&normalized, &self.captive_hosts) {
            return PolicyDecision {
                decision: DecisionKind::Allowed,
                reason: "captive-portal-domain".to_string(),
                active: Some(true),
                in_whitelist: true,
                version,
            };
        }
        PolicyDecision {
            decision: DecisionKind::Blocked,
            reason: "default-deny".to_string(),
            active: Some(true),
            in_whitelist: false,
            version,
        }
    }
}

pub fn decide(snapshot: &PolicySnapshot, domain: &str) -> PolicyDecision {
    PreparedPolicy::new(snapshot).decide(domain)
}

/// Facts, gathered by the host, that suspend the embedded-only navigation guard.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct GuardSuspension {
    pub kill_switch: bool,
    pub portal_in_progress: bool,
    pub failure_mode_open: bool,
}

/// For each domain, whether it is reachable ONLY because it was learned as a
/// runtime dependency. `learned` replaces the snapshot's dependency list, and
/// the verdict follows the `check` decision order, so any rule that decides
/// first wins. Literal IPs and declared portal domains are never embedded-only,
/// although that order would reach a learned entry before the portal rule.
pub fn embedded_only(
    snapshot: &PolicySnapshot,
    windows_layout: bool,
    learned: Vec<String>,
    declared_portal_domains: &[String],
    suspension: GuardSuspension,
    domains: &[String],
) -> Vec<bool> {
    let suspended =
        suspension.kill_switch || suspension.portal_in_progress || suspension.failure_mode_open;
    let mut snapshot = snapshot.clone();
    snapshot.runtime_dependencies = learned;
    let prepared = PreparedPolicy::new_for_platform(&snapshot, windows_layout);
    domains
        .iter()
        .map(|domain| {
            !suspended
                && domain.parse::<IpAddr>().is_err()
                && !domains::host_matches_any(domain, declared_portal_domains)
                && prepared.decide(domain).reason == "runtime-dependency-exact"
        })
        .collect()
}

/// Local-content verdict derived from the same snapshot as `check`.
/// Returns `(policy_decision, policy_reason)`.
pub fn local_content_verdict(snapshot: &PolicySnapshot) -> (&'static str, &'static str) {
    if !snapshot.active || snapshot.sections.is_disabled {
        ("allowed", "policy-inactive")
    } else if has_local_content_rule(&snapshot.sections.whitelist) {
        ("allowed", "local-content")
    } else {
        ("blocked", "local-content-not-allowed")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::whitelist::parse_whitelist_sections;

    fn snapshot(text: &str) -> PolicySnapshot {
        PolicySnapshot {
            known: true,
            active: true,
            version: "v1".to_string(),
            error: None,
            sections: parse_whitelist_sections(text),
            runtime_dependencies: vec!["exact.example".to_string()],
            protected_hosts: vec!["github.com".to_string()],
            captive_hosts: vec!["portal.example".to_string()],
        }
    }

    #[test]
    fn decision_order_matches_contract() {
        let policy = snapshot(
            "## WHITELIST\nexample.com\nlocalhost\n## BLOCKED-SUBDOMAINS\nbad.example.com\n",
        );
        assert_eq!(
            decide(&policy, "github.com").reason,
            "protected-infrastructure"
        );
        assert_eq!(decide(&policy, "localhost").reason, "loopback");
        assert_eq!(decide(&policy, "app.localhost").reason, "loopback");
        assert_eq!(
            decide(&policy, "bad.example.com").reason,
            "blocked-subdomain"
        );
        assert_eq!(
            decide(&policy, "sub.example.com").reason,
            "whitelist-domain"
        );
        assert_eq!(
            decide(&policy, "exact.example").reason,
            "runtime-dependency-exact"
        );
        assert_eq!(
            decide(&policy, "portal.example").reason,
            "captive-portal-domain"
        );
        assert_eq!(decide(&policy, "other.example").reason, "default-deny");
    }

    #[test]
    fn loopback_requires_the_exact_rule() {
        let policy = snapshot("## WHITELIST\nexample.com\n");
        let decision = decide(&policy, "localhost");
        assert_eq!(decision.decision.as_str(), "blocked");
        assert_eq!(decision.reason, "loopback-not-allowed");
    }

    #[test]
    fn disabled_policy_allows_everything() {
        let policy = snapshot("# DESACTIVADO\n## WHITELIST\n");
        let decision = decide(&policy, "anything.example");
        assert_eq!(decision.decision.as_str(), "allowed");
        assert_eq!(decision.reason, "policy-inactive");
        assert_eq!(decision.active, Some(false));
    }

    #[test]
    fn local_content_policy_reflects_rule_and_disabled_state() {
        let policy = snapshot("## WHITELIST\nfile://\n");
        assert_eq!(local_content_verdict(&policy), ("allowed", "local-content"));
        let policy = snapshot("## WHITELIST\nexample.com\n");
        assert_eq!(
            local_content_verdict(&policy),
            ("blocked", "local-content-not-allowed")
        );
        let policy = snapshot("#DESACTIVADO\n## WHITELIST\n");
        assert_eq!(
            local_content_verdict(&policy),
            ("allowed", "policy-inactive")
        );
    }

    const GUARD_POLICY: &str =
        "## WHITELIST\nexample.com\nlocalhost\n## BLOCKED-SUBDOMAINS\nbad.dep-host.test\n";

    fn guard(
        policy: &PolicySnapshot,
        learned: &[&str],
        portal: &[&str],
        suspension: GuardSuspension,
        domain: &str,
    ) -> bool {
        let owned = |items: &[&str]| items.iter().map(ToString::to_string).collect::<Vec<_>>();
        let verdicts = [true, false].map(|windows_layout| {
            embedded_only(
                policy,
                windows_layout,
                owned(learned),
                &owned(portal),
                suspension,
                &owned(&[domain]),
            )
        });
        assert_eq!(verdicts[0], verdicts[1], "layouts disagree for {domain}");
        verdicts[0] == [true]
    }

    #[test]
    fn embedded_only_is_true_for_an_exact_learned_domain_only() {
        let policy = snapshot(GUARD_POLICY);
        let none = GuardSuspension::default();
        let learned = ["dep-host.test"];
        assert!(guard(&policy, &learned, &[], none, "dep-host.test"));
        assert!(!guard(&policy, &learned, &[], none, "sub.dep-host.test"));
        assert!(!guard(&policy, &learned, &[], none, "example.com"));
        assert!(!guard(&policy, &learned, &[], none, "other.test"));
        // The snapshot's own list is replaced, not merged.
        assert!(!guard(&policy, &learned, &[], none, "exact.example"));
    }

    #[test]
    fn embedded_only_is_false_whenever_another_rule_decides_first() {
        let policy = snapshot(GUARD_POLICY);
        let none = GuardSuspension::default();
        for domain in [
            "github.com",
            "localhost",
            "app.localhost",
            "127.0.0.1",
            "127.9.8.7",
            "::1",
            "10.20.30.40",
            "192.0.2.7",
            "bad.dep-host.test",
            "cdn.example.com",
        ] {
            assert!(!guard(&policy, &[domain], &[], none, domain), "{domain}");
        }
        let portal = ["portal.test"];
        for domain in ["portal.test", "login.portal.test"] {
            assert!(
                !guard(&policy, &[domain], &portal, none, domain),
                "{domain}"
            );
        }
        assert!(guard(
            &policy,
            &["notportal.test"],
            &portal,
            none,
            "notportal.test"
        ));
    }

    #[test]
    fn embedded_only_is_false_while_the_guard_is_suspended_or_the_policy_is_not_enforcing() {
        let policy = snapshot(GUARD_POLICY);
        let learned = ["dep-host.test"];
        let none = GuardSuspension::default();
        for suspension in [
            GuardSuspension {
                kill_switch: true,
                ..none
            },
            GuardSuspension {
                portal_in_progress: true,
                ..none
            },
            GuardSuspension {
                failure_mode_open: true,
                ..none
            },
        ] {
            assert!(!guard(&policy, &learned, &[], suspension, "dep-host.test"));
        }
        let mut inactive = policy.clone();
        inactive.active = false;
        assert!(!guard(&inactive, &learned, &[], none, "dep-host.test"));
        let disabled = snapshot("# DESACTIVADO\n## WHITELIST\n");
        assert!(!guard(&disabled, &learned, &[], none, "dep-host.test"));
        let mut unreadable = policy.clone();
        unreadable.known = false;
        unreadable.version = String::new();
        assert!(!guard(&unreadable, &learned, &[], none, "dep-host.test"));
    }
}
