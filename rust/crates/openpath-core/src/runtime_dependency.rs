//! Runtime dependency policy validation and protocol response construction.

use crate::domains::{
    host_matches_any, normalize_runtime_dependency_host, normalized_whitelist_set,
    whitelist_set_covers,
};
use crate::overlay::{entry_state, OverlayDocument, SENSITIVE_FIELDS};
use serde_json::{json, Map, Value};

pub const RUNTIME_DEPENDENCY_SOURCE: &str = "firefox-webrequest-local";
pub const RUNTIME_DEPENDENCY_BATCH_LIMIT: usize = 20;

pub const ACTION_ALLOW_LOCAL: &str = "allow-local-runtime-dependency";
pub const ACTION_ALLOW_LOCAL_BATCH: &str = "allow-local-runtime-dependency-batch";
pub const ACTION_CHECK_LOCAL: &str = "check-local-runtime-dependency";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RuntimeDependencyMode {
    Blocking,
    Enqueue,
    Invalid,
}

/// Matches `Get-NativeHostRuntimeDependencyMode`: absent/falsy/""/"blocking"
/// is blocking; "enqueue" is enqueue; anything else is invalid.
pub fn parse_mode(message: &Value) -> RuntimeDependencyMode {
    let Some(object) = message.as_object() else {
        return RuntimeDependencyMode::Blocking;
    };
    let Some(mode) = object.get("mode") else {
        return RuntimeDependencyMode::Blocking;
    };
    if mode.is_null() {
        return RuntimeDependencyMode::Blocking;
    }
    if let Some(value) = mode.as_bool() {
        return if value {
            RuntimeDependencyMode::Invalid
        } else {
            RuntimeDependencyMode::Blocking
        };
    }
    let Some(text) = mode.as_str() else {
        return RuntimeDependencyMode::Invalid;
    };
    match text.trim().to_ascii_lowercase().as_str() {
        "" | "blocking" => RuntimeDependencyMode::Blocking,
        "enqueue" => RuntimeDependencyMode::Enqueue,
        _ => RuntimeDependencyMode::Invalid,
    }
}

/// True when the message object contains any field that could carry URL,
/// header, body or credential data.
pub fn has_sensitive_field(message: &Value) -> bool {
    let Some(object) = message.as_object() else {
        return false;
    };
    SENSITIVE_FIELDS
        .iter()
        .any(|field| object.contains_key(*field))
}

/// Request types end up in log lines, so only a short `[a-z0-9_]` token is
/// accepted; anything else counts as missing.
pub(crate) fn normalize_request_type(raw: &str) -> String {
    let normalized = raw.trim().to_ascii_lowercase();
    let valid = normalized.len() <= 32
        && normalized
            .bytes()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'_');
    if valid {
        normalized
    } else {
        String::new()
    }
}

pub fn request_type_of(message: &Value) -> String {
    message
        .get("requestType")
        .and_then(Value::as_str)
        .map(normalize_request_type)
        .unwrap_or_default()
}

pub fn normalize_message_host(message: &Value, key: &str) -> Option<String> {
    message
        .get(key)
        .and_then(Value::as_str)
        .and_then(normalize_runtime_dependency_host)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CandidateResolution {
    Valid {
        anchor_host: String,
        dependency_host: String,
        request_type: String,
    },
    /// Valid but no queue write is required; the result is the final response.
    Skipped { result: Value },
    /// Invalid or rejected; the result is the final response.
    Rejected { result: Value },
}

fn error_result(action: &str, error: &str) -> Value {
    json!({
        "success": false,
        "action": action,
        "error": error,
    })
}

fn host_fields_result(
    action: &str,
    anchor_host: &str,
    dependency_host: &str,
    request_type: &str,
    extra: Value,
) -> Value {
    let mut map = Map::new();
    map.insert("action".to_string(), Value::String(action.to_string()));
    map.insert(
        "anchorHost".to_string(),
        Value::String(anchor_host.to_string()),
    );
    map.insert(
        "dependencyHost".to_string(),
        Value::String(dependency_host.to_string()),
    );
    map.insert(
        "requestType".to_string(),
        Value::String(request_type.to_string()),
    );
    if let Some(extra_object) = extra.as_object() {
        for (key, value) in extra_object {
            map.insert(key.clone(), value.clone());
        }
    }
    Value::Object(map)
}

pub struct CandidateInputs<'a> {
    pub whitelist_domains: &'a [String],
    pub explicit_whitelist_domains: &'a [String],
    pub blocked_subdomains: &'a [String],
    pub protected_hosts: &'a [String],
    pub overlay: &'a OverlayDocument,
    pub skip_overlay_check: bool,
}

/// Validates a runtime-dependency candidate message against the current
/// whitelist/state/overlay, matching `Test-OpenPathRuntimeDependencyCandidate`.
pub fn resolve_candidate(message: &Value, inputs: &CandidateInputs<'_>) -> CandidateResolution {
    let action = ACTION_ALLOW_LOCAL;
    if has_sensitive_field(message) {
        return CandidateResolution::Rejected {
            result: error_result(action, "Sensitive fields are not accepted"),
        };
    }

    let anchor_host = normalize_message_host(message, "anchorHost");
    let dependency_host = normalize_message_host(message, "dependencyHost");
    let request_type = request_type_of(message);
    let (Some(anchor_host), Some(dependency_host)) = (anchor_host, dependency_host) else {
        return CandidateResolution::Rejected {
            result: error_result(action, "Invalid runtime dependency payload"),
        };
    };
    if request_type.is_empty() {
        return CandidateResolution::Rejected {
            result: error_result(action, "Invalid runtime dependency payload"),
        };
    }
    if request_type == "main_frame" {
        return CandidateResolution::Rejected {
            result: error_result(action, "main_frame dependencies are not supported"),
        };
    }
    if anchor_host == dependency_host {
        return CandidateResolution::Skipped {
            result: json!({
                "success": true,
                "action": action,
                "skipped": true,
                "reason": "same-host",
            }),
        };
    }

    let whitelist_set = normalized_whitelist_set(inputs.whitelist_domains);
    if !whitelist_set_covers(&anchor_host, &whitelist_set) {
        return CandidateResolution::Rejected {
            result: host_fields_result(
                action,
                &anchor_host,
                &dependency_host,
                &request_type,
                json!({
                    "success": false,
                    "error": "Anchor host is not locally whitelisted",
                }),
            ),
        };
    }

    let anchor_protected = host_matches_any(&anchor_host, inputs.protected_hosts);
    let explicit_set = normalized_whitelist_set(inputs.explicit_whitelist_domains);
    let anchor_allowed = !anchor_protected || whitelist_set_covers(&anchor_host, &explicit_set);
    if !anchor_allowed || host_matches_any(&dependency_host, inputs.protected_hosts) {
        return CandidateResolution::Rejected {
            result: host_fields_result(
                action,
                &anchor_host,
                &dependency_host,
                &request_type,
                json!({
                    "success": false,
                    "error": "Protected hosts are not accepted as runtime dependencies",
                }),
            ),
        };
    }
    if host_matches_any(&dependency_host, inputs.blocked_subdomains) {
        return CandidateResolution::Rejected {
            result: host_fields_result(
                action,
                &anchor_host,
                &dependency_host,
                &request_type,
                json!({
                    "success": false,
                    "error": "Blocked hosts are not accepted as runtime dependencies",
                }),
            ),
        };
    }
    if whitelist_set_covers(&dependency_host, &whitelist_set) {
        let mut result = host_fields_result(
            action,
            &anchor_host,
            &dependency_host,
            &request_type,
            json!({
                "success": true,
                "skipped": true,
                "reason": "dependency-already-whitelisted",
                "ready": true,
                "runtimeDependencyState": "ready",
            }),
        );
        if let Some(object) = result.as_object_mut() {
            object.insert("success".to_string(), Value::Bool(true));
        }
        return CandidateResolution::Skipped { result };
    }
    if !inputs.skip_overlay_check {
        let present = inputs.overlay.entries.iter().any(|entry| {
            entry
                .get("dependencyHost")
                .and_then(Value::as_str)
                .and_then(normalize_runtime_dependency_host)
                .as_deref()
                == Some(dependency_host.as_str())
        });
        if present {
            let state = entry_state(inputs.overlay, &anchor_host, &dependency_host);
            let mut extra = Map::new();
            extra.insert("success".to_string(), Value::Bool(true));
            extra.insert("skipped".to_string(), Value::Bool(true));
            extra.insert(
                "reason".to_string(),
                Value::String("runtime-dependency-overlay-present".to_string()),
            );
            extra.insert("ready".to_string(), Value::Bool(state.ready));
            extra.insert(
                "runtimeDependencyState".to_string(),
                Value::String(state.runtime_dependency_state().to_string()),
            );
            return CandidateResolution::Skipped {
                result: host_fields_result(
                    action,
                    &anchor_host,
                    &dependency_host,
                    &request_type,
                    Value::Object(extra),
                ),
            };
        }
    }

    CandidateResolution::Valid {
        anchor_host,
        dependency_host,
        request_type,
    }
}

/// Builds the queue request JSON payload.
pub fn queue_request_payload(
    anchor_host: &str,
    dependency_host: &str,
    request_type: &str,
    queued_at: &str,
) -> Value {
    json!({
        "version": 1,
        "queuedAt": queued_at,
        "anchorHost": anchor_host,
        "dependencyHost": dependency_host,
        "requestType": request_type,
        "source": RUNTIME_DEPENDENCY_SOURCE,
    })
}

/// Finds an existing queued request matching the triple (raw file contents).
pub fn queue_contains_triple(
    raws: &[String],
    anchor: &str,
    dependency: &str,
    request_type: &str,
) -> bool {
    raws.iter().any(|raw| {
        let Ok(value) = serde_json::from_str::<Value>(raw) else {
            return false;
        };
        let queued_anchor = value
            .get("anchorHost")
            .and_then(Value::as_str)
            .and_then(normalize_runtime_dependency_host);
        let queued_dependency = value
            .get("dependencyHost")
            .and_then(Value::as_str)
            .and_then(normalize_runtime_dependency_host);
        let queued_type = value
            .get("requestType")
            .and_then(Value::as_str)
            .map(|text| text.trim().to_ascii_lowercase());
        queued_anchor.as_deref() == Some(anchor)
            && queued_dependency.as_deref() == Some(dependency)
            && queued_type.as_deref() == Some(request_type)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_modes_like_the_powershell_host() {
        assert_eq!(parse_mode(&json!({})), RuntimeDependencyMode::Blocking);
        assert_eq!(
            parse_mode(&json!({"mode": ""})),
            RuntimeDependencyMode::Blocking
        );
        assert_eq!(
            parse_mode(&json!({"mode": "enqueue"})),
            RuntimeDependencyMode::Enqueue
        );
        assert_eq!(
            parse_mode(&json!({"mode": "weird"})),
            RuntimeDependencyMode::Invalid
        );
    }

    #[test]
    fn protected_anchor_requires_an_explicit_rule_and_dependency_is_never_protected() {
        let overlay = OverlayDocument::default();
        let whitelist = vec!["downloads.vendor.example".to_string()];
        let explicit = vec!["downloads.vendor.example".to_string()];
        let protected = vec![
            "downloads.vendor.example".to_string(),
            "control.example".to_string(),
        ];
        let message = json!({
            "anchorHost": "downloads.vendor.example",
            "dependencyHost": "cdn.vendor-assets.example",
            "requestType": "script"
        });
        let allowed = CandidateInputs {
            whitelist_domains: &whitelist,
            explicit_whitelist_domains: &explicit,
            blocked_subdomains: &[],
            protected_hosts: &protected,
            overlay: &overlay,
            skip_overlay_check: true,
        };
        assert!(matches!(
            resolve_candidate(&message, &allowed),
            CandidateResolution::Valid { .. }
        ));

        let implicit_only = CandidateInputs {
            whitelist_domains: &whitelist,
            explicit_whitelist_domains: &[],
            blocked_subdomains: &[],
            protected_hosts: &protected,
            overlay: &overlay,
            skip_overlay_check: true,
        };
        match resolve_candidate(&message, &implicit_only) {
            CandidateResolution::Rejected { result } => {
                assert_eq!(
                    result["error"],
                    "Protected hosts are not accepted as runtime dependencies"
                );
            }
            _ => panic!("expected rejected protected anchor"),
        }

        let protected_dependency = json!({
            "anchorHost": "downloads.vendor.example",
            "dependencyHost": "control.example",
            "requestType": "script"
        });
        match resolve_candidate(&protected_dependency, &allowed) {
            CandidateResolution::Rejected { result } => {
                assert_eq!(
                    result["error"],
                    "Protected hosts are not accepted as runtime dependencies"
                );
            }
            _ => panic!("expected rejected protected dependency"),
        }
    }

    #[test]
    fn rejects_sensitive_fields_and_main_frame() {
        let overlay = OverlayDocument::default();
        let inputs = CandidateInputs {
            whitelist_domains: &["anchor.example".to_string()],
            explicit_whitelist_domains: &[],
            blocked_subdomains: &[],
            protected_hosts: &[],
            overlay: &overlay,
            skip_overlay_check: false,
        };
        let message = json!({
            "action": ACTION_ALLOW_LOCAL,
            "anchorHost": "anchor.example",
            "dependencyHost": "dep.example",
            "requestType": "script",
            "url": "https://example.invalid"
        });
        match resolve_candidate(&message, &inputs) {
            CandidateResolution::Rejected { result } => {
                assert_eq!(result["error"], "Sensitive fields are not accepted");
            }
            _ => panic!("expected rejected"),
        }
    }

    #[test]
    fn request_type_must_be_a_short_token() {
        let whitelist = vec!["anchor.example".to_string()];
        let overlay = OverlayDocument::default();
        let inputs = CandidateInputs {
            whitelist_domains: &whitelist,
            explicit_whitelist_domains: &whitelist,
            blocked_subdomains: &[],
            protected_hosts: &[],
            overlay: &overlay,
            skip_overlay_check: true,
        };
        let resolve = |request_type: &str| {
            resolve_candidate(
                &json!({
                    "anchorHost": "anchor.example",
                    "dependencyHost": "cdn.other.example",
                    "requestType": request_type,
                }),
                &inputs,
            )
        };
        let too_long = "a".repeat(33);
        for bad in [
            "script\n[2099] forged",
            "a b",
            "main-frame",
            "caf\u{e9}",
            too_long.as_str(),
        ] {
            match resolve(bad) {
                CandidateResolution::Rejected { result } => {
                    assert_eq!(
                        result["error"], "Invalid runtime dependency payload",
                        "{bad}"
                    )
                }
                other => panic!("{bad}: {other:?}"),
            }
        }
        let longest = "a".repeat(32);
        for good in [" XmlHttpRequest\r\n", "sub_frame", "h2", longest.as_str()] {
            assert!(
                matches!(resolve(good), CandidateResolution::Valid { .. }),
                "{good}"
            );
        }
    }
}
