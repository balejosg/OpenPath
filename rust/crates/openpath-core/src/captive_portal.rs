//! Captive portal recovery state helpers shared by both platforms.

use crate::domains::normalize_runtime_dependency_host;
use crate::time_util::parse_iso8601_utc;
use serde_json::{json, Map, Value};

pub const MAX_RECOVERY_HOSTS: usize = 16;
pub const RECENT_SUCCESS_SECONDS: i64 = 30;
pub const ACTION_RECOVER: &str = "recover-captive-portal-navigation";
pub const RECOVERY_TASK_NAME: &str = "OpenPath-CaptivePortalRecovery";

fn string_list(value: Option<&Value>) -> Vec<String> {
    let Some(value) = value else {
        return Vec::new();
    };
    match value {
        Value::Array(items) => items
            .iter()
            .filter_map(Value::as_str)
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .map(ToString::to_string)
            .collect(),
        Value::String(text) => {
            let trimmed = text.trim();
            if trimmed.is_empty() {
                Vec::new()
            } else {
                vec![trimmed.to_string()]
            }
        }
        _ => Vec::new(),
    }
}

fn property<'a>(value: &'a Value, names: &[&str]) -> Option<&'a Value> {
    let object = value.as_object()?;
    for name in names {
        if let Some(found) = object.get(*name) {
            if !found.is_null() {
                return Some(found);
            }
        }
    }
    None
}

fn effective_hosts(hosts: &[String]) -> Vec<String> {
    let mut result = Vec::new();
    for host in hosts {
        let normalized = host.trim().trim_end_matches('.').to_ascii_lowercase();
        if !normalized.is_empty() && !result.contains(&normalized) {
            result.push(normalized);
        }
    }
    result
}

/// Builds the deduplicated recovery host list from the trigger host and hints.
pub fn recovery_hosts(trigger_host: &str, portal_recovery_hosts: &Value) -> Vec<String> {
    let mut candidates = vec![trigger_host.to_string()];
    match portal_recovery_hosts {
        Value::Array(items) => {
            for item in items {
                if let Some(text) = item.as_str() {
                    candidates.push(text.to_string());
                }
            }
        }
        Value::String(text) => candidates.push(text.clone()),
        _ => {}
    }
    let mut hosts: Vec<String> = Vec::new();
    for candidate in candidates {
        let Some(host) = normalize_runtime_dependency_host(&candidate) else {
            continue;
        };
        if host
            .bytes()
            .all(|byte| byte.is_ascii_digit() || byte == b'.')
            && host.contains('.')
        {
            continue;
        }
        if host.ends_with(".local") || !host.contains('.') || hosts.contains(&host) {
            continue;
        }
        if hosts.len() >= MAX_RECOVERY_HOSTS {
            break;
        }
        hosts.push(host);
    }
    hosts
}

#[derive(Debug, Clone)]
pub struct ActiveMarker {
    pub payload: Value,
    pub modified_seconds: i64,
}

/// Returns the active captive portal marker when it is valid and unexpired.
pub fn parse_active_marker(
    raw: &str,
    modified_seconds: i64,
    now_seconds: i64,
) -> Option<ActiveMarker> {
    let value: Value = serde_json::from_str(raw).ok()?;
    let object = value.as_object()?;
    if let Some(active) = object.get("active").and_then(Value::as_bool) {
        if !active {
            return None;
        }
    }
    let expires_at = object
        .get("expiresAt")
        .and_then(Value::as_str)
        .and_then(parse_iso8601_utc)?;
    if now_seconds >= expires_at {
        return None;
    }
    Some(ActiveMarker {
        payload: value,
        modified_seconds,
    })
}

/// Whether the plain-text Linux marker (`captive-portal-active.state`) says a
/// portal is in progress. Mirrors `is_portal_mode_expired`: the first
/// `expires=<epoch>` line decides, and a marker without a valid one never expires.
pub fn linux_portal_marker_active(raw: &str, now_seconds: i64) -> bool {
    if raw.trim().is_empty() {
        return false;
    }
    raw.lines()
        .find_map(|line| line.strip_prefix("expires="))
        .filter(|value| value.bytes().all(|byte| byte.is_ascii_digit()))
        .and_then(|value| value.parse::<i64>().ok())
        .is_none_or(|expires| now_seconds < expires)
}

#[derive(Debug, Clone)]
pub struct MarkerSummary {
    pub active_marker_mode: String,
    pub allowed_hosts: Vec<String>,
    pub effective_exact_hosts: Vec<String>,
    pub configured_captive_portal_domains: Vec<String>,
    pub configured_captive_portal_domains_applied: bool,
    pub bootstrap_hosts: Vec<String>,
    pub redirect_hosts: Vec<String>,
    pub resource_hosts: Vec<String>,
    pub observed_runtime_hosts: Vec<String>,
    pub pending_runtime_hosts: Vec<String>,
    pub discovery_truncated: bool,
    pub fallback_mode: String,
    pub limited_mode_ready: bool,
    pub recovery_hosts_applied: bool,
    pub recent_success_eligible: bool,
}

pub fn marker_summary(
    marker: &Value,
    trigger_host: &str,
    configured_captive_portal_domains: &[String],
) -> MarkerSummary {
    let allowed_hosts = string_list(property(marker, &["allowedHosts", "AllowedHosts"]));
    let mode = property(marker, &["mode", "Mode"])
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string();
    let bootstrap_hosts = string_list(property(marker, &["bootstrapHosts", "BootstrapHosts"]));
    let redirect_hosts = string_list(property(marker, &["redirectHosts", "RedirectHosts"]));
    let resource_hosts = string_list(property(marker, &["resourceHosts", "ResourceHosts"]));
    let observed_runtime_hosts = string_list(property(
        marker,
        &["observedRuntimeHosts", "ObservedRuntimeHosts"],
    ));
    let pending_runtime_hosts = string_list(property(
        marker,
        &["pendingRuntimeHosts", "PendingRuntimeHosts"],
    ));
    let discovery_truncated = property(marker, &["discoveryTruncated", "DiscoveryTruncated"])
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let mut fallback_mode = property(marker, &["fallbackMode", "FallbackMode"])
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string();
    if fallback_mode.is_empty() {
        fallback_mode = if mode == "passthrough" {
            "passthrough".to_string()
        } else {
            "none".to_string()
        };
    }
    let configured: Vec<String> = configured_captive_portal_domains
        .iter()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
        .collect();
    let recovery_hosts_applied = mode == "limited" && !allowed_hosts.is_empty();
    let configured_applied = configured
        .iter()
        .all(|domain| allowed_hosts.contains(domain));
    let mut all_effective_hosts: Vec<String> = Vec::new();
    all_effective_hosts.extend(allowed_hosts.clone());
    all_effective_hosts.extend(bootstrap_hosts.clone());
    all_effective_hosts.extend(redirect_hosts.clone());
    all_effective_hosts.extend(resource_hosts.clone());
    all_effective_hosts.extend(observed_runtime_hosts.clone());
    all_effective_hosts.extend(configured.clone());
    let effective_exact_hosts = effective_hosts(&all_effective_hosts);

    let mut declared_inputs: Vec<String> = vec![trigger_host.to_string()];
    declared_inputs.extend(configured.clone());
    let mut declared = effective_hosts(&declared_inputs);
    if declared.is_empty() {
        declared = allowed_hosts.clone();
    }
    let declared_applied =
        !declared.is_empty() && declared.iter().all(|host| allowed_hosts.contains(host));
    let marker_limited_ready = property(marker, &["limitedModeReady", "LimitedModeReady"])
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let limited_mode_ready = mode == "limited"
        && recovery_hosts_applied
        && marker_limited_ready
        && declared_applied
        && configured_applied;
    let mut recent_success_eligible = limited_mode_ready;
    if recent_success_eligible && !trigger_host.is_empty() {
        recent_success_eligible = allowed_hosts.contains(&trigger_host.to_string());
    }
    MarkerSummary {
        active_marker_mode: mode,
        allowed_hosts,
        effective_exact_hosts,
        configured_captive_portal_domains: configured,
        configured_captive_portal_domains_applied: configured_applied,
        bootstrap_hosts,
        redirect_hosts,
        resource_hosts,
        observed_runtime_hosts,
        pending_runtime_hosts,
        discovery_truncated,
        fallback_mode,
        limited_mode_ready,
        recovery_hosts_applied,
        recent_success_eligible,
    }
}

/// Builds the RecentSuccess response for a qualifying active marker.
pub fn recent_success_response(
    marker: &ActiveMarker,
    trigger_host: &str,
    operation: &str,
    portal_recovery_hosts: &[String],
    configured_captive_portal_domains: &[String],
) -> Value {
    let summary = marker_summary(
        &marker.payload,
        trigger_host,
        configured_captive_portal_domains,
    );
    let recovery_hosts_used = if portal_recovery_hosts.is_empty() {
        recovery_hosts(trigger_host, &Value::Null)
    } else {
        portal_recovery_hosts.to_vec()
    };
    json!({
        "success": true,
        "action": ACTION_RECOVER,
        "operation": operation,
        "state": "RecentSuccess",
        "portalModeActive": true,
        "triggerHost": trigger_host,
        "requestId": "",
        "taskName": RECOVERY_TASK_NAME,
        "triggerMs": 0,
        "waitMs": 0,
        "recentSuccess": true,
        "recentSuccessSource": "active-marker",
        "recentSuccessEligible": summary.recent_success_eligible,
        "activeMarkerMode": summary.active_marker_mode,
        "allowedHosts": summary.allowed_hosts,
        "effectiveExactHosts": summary.effective_exact_hosts,
        "configuredCaptivePortalDomains": summary.configured_captive_portal_domains,
        "configuredCaptivePortalDomainsApplied": summary.configured_captive_portal_domains_applied,
        "portalRecoveryHosts": recovery_hosts_used,
        "bootstrapHosts": summary.bootstrap_hosts,
        "redirectHosts": summary.redirect_hosts,
        "resourceHosts": summary.resource_hosts,
        "observedRuntimeHosts": summary.observed_runtime_hosts,
        "pendingRuntimeHosts": summary.pending_runtime_hosts,
        "discoveryTruncated": summary.discovery_truncated,
        "fallbackMode": summary.fallback_mode,
        "limitedModeReady": summary.limited_mode_ready,
        "recoveryHostsApplied": summary.recovery_hosts_applied,
    })
}

pub fn invalid_host_response() -> Value {
    json!({
        "success": false,
        "action": ACTION_RECOVER,
        "state": "InvalidHost",
        "portalModeActive": false,
        "triggerHost": "",
        "requestId": "",
        "taskName": RECOVERY_TASK_NAME,
        "triggerMs": 0,
        "waitMs": 0,
        "error": "Invalid captive portal trigger host",
    })
}

pub fn is_valid_request_id(value: &str) -> bool {
    value.len() == 32 && value.bytes().all(|byte| byte.is_ascii_hexdigit())
}

/// Builds the recovery request payload written to the queue directory.
#[allow(clippy::too_many_arguments)]
pub fn recovery_request_payload(
    request_id: &str,
    operation: &str,
    trigger_host: &str,
    portal_recovery_hosts: &[String],
    portal_state: &str,
    source: &str,
    tab_id: Option<&Value>,
    created_at_utc: &str,
) -> Value {
    let mut map = Map::new();
    map.insert(
        "requestId".to_string(),
        Value::String(request_id.to_string()),
    );
    map.insert(
        "operation".to_string(),
        Value::String(operation.to_string()),
    );
    map.insert(
        "triggerHost".to_string(),
        Value::String(trigger_host.to_string()),
    );
    map.insert(
        "portalRecoveryHosts".to_string(),
        Value::Array(
            portal_recovery_hosts
                .iter()
                .map(|host| Value::String(host.clone()))
                .collect(),
        ),
    );
    map.insert(
        "portalState".to_string(),
        Value::String(portal_state.to_string()),
    );
    map.insert("source".to_string(), Value::String(source.to_string()));
    map.insert(
        "createdAtUtc".to_string(),
        Value::String(created_at_utc.to_string()),
    );
    if let Some(tab_id) = tab_id {
        if let Some(number) = tab_id.as_i64() {
            map.insert("tabId".to_string(), Value::Number(number.into()));
        } else if let Some(number) = tab_id.as_u64() {
            map.insert("tabId".to_string(), Value::Number(number.into()));
        } else if let Some(text) = tab_id.as_str() {
            map.insert("tabId".to_string(), Value::String(text.to_string()));
        }
    }
    Value::Object(map)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recovery_hosts_filters_invalid_and_caps() {
        let hosts = recovery_hosts(
            "portal.parity.invalid",
            &json!([
                "192.0.2.10",
                "singlelabel",
                "x.local",
                "portal.parity.invalid",
                "cdn.parity.invalid"
            ]),
        );
        assert_eq!(hosts, vec!["portal.parity.invalid", "cdn.parity.invalid"]);
    }

    #[test]
    fn marker_summary_and_recent_success_follow_contract() {
        let marker = parse_active_marker(
            &json!({
                "active": true,
                "mode": "limited",
                "limitedModeReady": true,
                "allowedHosts": ["portal.parity.invalid"],
                "expiresAt": "2099-01-01T00:00:00.0000000Z",
                "state": "Portal"
            })
            .to_string(),
            100,
            100,
        )
        .unwrap();
        let response = recent_success_response(&marker, "portal.parity.invalid", "open", &[], &[]);
        assert_eq!(response["success"], true);
        assert_eq!(response["state"], "RecentSuccess");
        assert_eq!(response["recentSuccessSource"], "active-marker");
        assert_eq!(response["allowedHosts"][0], "portal.parity.invalid");
    }

    #[test]
    fn invalid_request_ids_are_rejected() {
        assert!(is_valid_request_id("0123456789abcdef0123456789abcdef"));
        assert!(!is_valid_request_id("short"));
        assert!(!is_valid_request_id("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"));
    }

    #[test]
    fn linux_portal_marker_follows_the_shell_expiry_rule() {
        let now = 1_000;
        assert!(linux_portal_marker_active(
            "900\nexpires=1001\nmono_start=5\n",
            now
        ));
        assert!(!linux_portal_marker_active("900\nexpires=1000\n", now));
        assert!(!linux_portal_marker_active("900\nexpires=999\n", now));
        // Legacy markers without a valid deadline never expire.
        assert!(linux_portal_marker_active("900\n", now));
        assert!(linux_portal_marker_active("900\nexpires=\n", now));
        assert!(linux_portal_marker_active("900\nexpires=soon\n", now));
        // Only the first `expires=` line counts.
        assert!(!linux_portal_marker_active(
            "900\nexpires=999\nexpires=2000\n",
            now
        ));
        assert!(!linux_portal_marker_active("", now));
        assert!(!linux_portal_marker_active(" \n", now));
    }
}
