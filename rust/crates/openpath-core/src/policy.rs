//! Local policy snapshot and the deterministic policy decision order.

use crate::domains;
use crate::whitelist::{has_local_content_rule, has_loopback_rule, WhitelistSections};
use sha2::{Digest, Sha256};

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
    let mut hasher = Sha256::new();
    hasher.update(whitelist_raw);
    hasher.update([0u8]);
    hasher.update(state_raw);
    hasher
        .finalize()
        .iter()
        .map(|byte| format!("{:02x}", byte))
        .collect()
}

pub fn decide(snapshot: &PolicySnapshot, domain: &str) -> PolicyDecision {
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
    if domains::host_matches_any(&normalized, &snapshot.protected_hosts) {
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
    if domains::blocked_subdomain_matches(&normalized, &snapshot.sections.blocked_subdomains) {
        return PolicyDecision {
            decision: DecisionKind::Blocked,
            reason: "blocked-subdomain".to_string(),
            active: Some(true),
            in_whitelist: false,
            version,
        };
    }
    let whitelist_set = domains::policy_whitelist_matches(&snapshot.sections);
    if domains::whitelist_set_covers(&normalized, &whitelist_set) {
        return PolicyDecision {
            decision: DecisionKind::Allowed,
            reason: "whitelist-domain".to_string(),
            active: Some(true),
            in_whitelist: true,
            version,
        };
    }
    if snapshot
        .runtime_dependencies
        .iter()
        .any(|dependency| dependency == &normalized)
    {
        return PolicyDecision {
            decision: DecisionKind::Allowed,
            reason: "runtime-dependency-exact".to_string(),
            active: Some(true),
            in_whitelist: true,
            version,
        };
    }
    if domains::host_matches_any(&normalized, &snapshot.captive_hosts) {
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
}
