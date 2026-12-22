//! Runtime dependency overlay document handling.
//!
//! Pure implementation of the Linux overlay CLI contract (formerly
//! `linux/libexec/runtime-dependency-overlay.py`) plus the shared readiness
//! semantics used by the native host on both platforms.

use crate::domains::{host_matches_any, normalize_runtime_dependency_host};
use crate::runtime_dependency::normalize_request_type;
use crate::time_util::{format_utc, parse_iso8601_utc};
use serde_json::{json, Map, Value};
use std::collections::HashSet;

pub const SENSITIVE_FIELDS: &[&str] = &[
    "url",
    "resourceUrl",
    "target_url",
    "targetUrl",
    "originUrl",
    "documentUrl",
    "pageUrl",
    "headers",
    "header",
    "body",
    "path",
    "query",
    "dom",
    "title",
    "referrer",
    "resources",
    "token",
    "authorization",
    "cookie",
    "cookies",
];

#[derive(Debug, Clone)]
pub struct OverlayDocument {
    pub generation: i64,
    pub applied_generation: i64,
    pub entries: Vec<Value>,
    pub version: i64,
    pub updated_at: Option<String>,
    pub exists: bool,
    pub modified_seconds: Option<i64>,
}

impl Default for OverlayDocument {
    fn default() -> Self {
        Self {
            generation: 0,
            applied_generation: 0,
            entries: Vec::new(),
            version: 1,
            updated_at: None,
            exists: false,
            modified_seconds: None,
        }
    }
}

fn as_i64_generation(value: Option<&Value>) -> i64 {
    match value {
        Some(Value::Number(number)) => number.as_i64().unwrap_or(0).max(0),
        _ => 0,
    }
}

impl OverlayDocument {
    /// Parses an overlay document tolerantly (malformed documents expose zero
    /// generations and no entries, matching the Python/PowerShell readers).
    pub fn parse(raw: &str) -> Self {
        let Ok(value) = serde_json::from_str::<Value>(raw) else {
            return Self {
                exists: true,
                ..Self::default()
            };
        };
        let Some(object) = value.as_object() else {
            return Self {
                exists: true,
                ..Self::default()
            };
        };
        let entries = object
            .get("entries")
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .filter(|item| item.is_object())
                    .cloned()
                    .collect::<Vec<_>>()
            })
            .unwrap_or_default();
        Self {
            generation: as_i64_generation(object.get("generation")),
            applied_generation: as_i64_generation(object.get("appliedGeneration")),
            entries,
            version: object
                .get("version")
                .and_then(Value::as_i64)
                .unwrap_or(1)
                .max(1),
            updated_at: object
                .get("updatedAt")
                .and_then(Value::as_str)
                .map(ToString::to_string),
            exists: true,
            modified_seconds: None,
        }
    }

    pub fn from_optional_raw(raw: Option<&str>) -> Self {
        match raw {
            Some(text) => Self::parse(text),
            None => Self::default(),
        }
    }
}

/// Returns the positive per-entry generation, or 0 for legacy entries.
pub fn entry_generation(entry: &Value) -> i64 {
    let Some(object) = entry.as_object() else {
        return 0;
    };
    match object.get("generation").and_then(Value::as_i64) {
        Some(generation) if generation > 0 => generation,
        _ => 0,
    }
}

/// Per-entry readiness rule: stamped entries gate on their own generation;
/// legacy entries without a generation fall back to the document rule.
pub fn entry_is_ready(entry: &Value, document_generation: i64, applied_generation: i64) -> bool {
    if !entry.is_object() {
        return false;
    }
    let entry_generation = entry_generation(entry);
    if entry_generation > 0 {
        return applied_generation >= entry_generation;
    }
    document_generation > 0 && applied_generation >= document_generation
}

pub fn next_document_generation(entries: &[Value], previous_generation: i64) -> i64 {
    let mut generation = previous_generation.max(0);
    for entry in entries {
        generation = generation.max(entry_generation(entry));
    }
    generation
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EntryState {
    pub ready: bool,
    pub expires_at: Option<String>,
}

impl EntryState {
    pub fn runtime_dependency_state(&self) -> &'static str {
        if self.ready {
            "ready"
        } else {
            "pending"
        }
    }
}

pub fn find_entry<'a>(
    anchor_host: &str,
    dependency_host: &str,
    entries: &'a [Value],
) -> Option<&'a Value> {
    entries.iter().find(|entry| {
        let anchor = entry
            .get("anchorHost")
            .and_then(Value::as_str)
            .and_then(normalize_runtime_dependency_host);
        let dependency = entry
            .get("dependencyHost")
            .and_then(Value::as_str)
            .and_then(normalize_runtime_dependency_host);
        anchor.as_deref() == Some(anchor_host) && dependency.as_deref() == Some(dependency_host)
    })
}

pub fn entry_state(
    document: &OverlayDocument,
    anchor_host: &str,
    dependency_host: &str,
) -> EntryState {
    let Some(entry) = find_entry(anchor_host, dependency_host, &document.entries) else {
        return EntryState {
            ready: false,
            expires_at: None,
        };
    };
    let ready = entry_is_ready(entry, document.generation, document.applied_generation);
    let expires_at = entry
        .get("expiresAt")
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .map(ToString::to_string);
    EntryState { ready, expires_at }
}

/// Returns the dependency hosts present in an overlay document.
pub fn dependency_hosts(document: &OverlayDocument) -> Vec<String> {
    document
        .entries
        .iter()
        .filter_map(|entry| {
            entry
                .get("dependencyHost")
                .and_then(Value::as_str)
                .and_then(normalize_runtime_dependency_host)
        })
        .collect()
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CandidateRejection {
    SensitiveField,
    InvalidPayload,
    MainFrame,
    SameHost,
    AnchorNotWhitelisted {
        anchor_host: String,
        dependency_host: String,
        request_type: String,
    },
    ProtectedHost {
        anchor_host: String,
        dependency_host: String,
        request_type: String,
    },
    BlockedHost {
        anchor_host: String,
        dependency_host: String,
        request_type: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NormalizedCandidate {
    pub anchor_host: String,
    pub dependency_host: String,
    pub request_type: String,
}

pub fn entry_has_sensitive_field(object: &Map<String, Value>) -> bool {
    SENSITIVE_FIELDS
        .iter()
        .any(|field| object.contains_key(*field))
}

pub enum CandidateValidation {
    Valid(NormalizedCandidate),
    Rejected {
        rejection: CandidateRejection,
        normalized: Option<NormalizedCandidate>,
    },
}

pub fn validate_candidate(
    entry: &Map<String, Value>,
    whitelist: &[String],
    protected_hosts: &[String],
    blocked_subdomains: &[String],
    explicit_whitelist: &[String],
) -> CandidateValidation {
    if entry_has_sensitive_field(entry) {
        return CandidateValidation::Rejected {
            rejection: CandidateRejection::SensitiveField,
            normalized: None,
        };
    }
    let anchor_host = entry
        .get("anchorHost")
        .and_then(Value::as_str)
        .and_then(normalize_runtime_dependency_host);
    let dependency_host = entry
        .get("dependencyHost")
        .and_then(Value::as_str)
        .and_then(normalize_runtime_dependency_host);
    let request_type = entry
        .get("requestType")
        .map(|value| match value.as_str() {
            Some(text) => normalize_request_type(text),
            None => normalize_request_type(&value.to_string()),
        })
        .unwrap_or_default();
    let (Some(anchor_host), Some(dependency_host)) = (anchor_host, dependency_host) else {
        return CandidateValidation::Rejected {
            rejection: CandidateRejection::InvalidPayload,
            normalized: None,
        };
    };
    if request_type.is_empty() {
        return CandidateValidation::Rejected {
            rejection: CandidateRejection::InvalidPayload,
            normalized: None,
        };
    }
    if request_type == "main_frame" {
        return CandidateValidation::Rejected {
            rejection: CandidateRejection::MainFrame,
            normalized: None,
        };
    }
    let normalized = NormalizedCandidate {
        anchor_host: anchor_host.clone(),
        dependency_host: dependency_host.clone(),
        request_type: request_type.clone(),
    };
    if anchor_host == dependency_host {
        return CandidateValidation::Rejected {
            rejection: CandidateRejection::SameHost,
            normalized: Some(normalized),
        };
    }
    if !host_matches_any(&anchor_host, whitelist) {
        return CandidateValidation::Rejected {
            rejection: CandidateRejection::AnchorNotWhitelisted {
                anchor_host,
                dependency_host,
                request_type,
            },
            normalized: None,
        };
    }
    let anchor_rejected = host_matches_any(&anchor_host, protected_hosts)
        && !host_matches_any(&anchor_host, explicit_whitelist);
    if anchor_rejected || host_matches_any(&dependency_host, protected_hosts) {
        return CandidateValidation::Rejected {
            rejection: CandidateRejection::ProtectedHost {
                anchor_host,
                dependency_host,
                request_type,
            },
            normalized: None,
        };
    }
    if host_matches_any(&dependency_host, blocked_subdomains) {
        return CandidateValidation::Rejected {
            rejection: CandidateRejection::BlockedHost {
                anchor_host,
                dependency_host,
                request_type,
            },
            normalized: None,
        };
    }
    CandidateValidation::Valid(normalized)
}

fn rejection_reason_line(rejection: &CandidateRejection) -> Option<String> {
    let (reason, anchor, dependency) = match rejection {
        CandidateRejection::AnchorNotWhitelisted {
            anchor_host,
            dependency_host,
            ..
        } => ("anchor-not-whitelisted", anchor_host, dependency_host),
        CandidateRejection::ProtectedHost {
            anchor_host,
            dependency_host,
            ..
        } => ("protected-host", anchor_host, dependency_host),
        CandidateRejection::BlockedHost {
            anchor_host,
            dependency_host,
            ..
        } => ("blocked-host", anchor_host, dependency_host),
        _ => return None,
    };
    Some(format!(
        "reason={} anchor={} dependency={}",
        reason, anchor, dependency
    ))
}

fn prune_entries(
    entries: &[Value],
    now: i64,
    whitelist: &[String],
    protected_hosts: &[String],
    blocked_subdomains: &[String],
    explicit_whitelist: &[String],
) -> Vec<Value> {
    let mut pruned = Vec::new();
    for entry in entries {
        let Some(object) = entry.as_object() else {
            continue;
        };
        let expires_at = object
            .get("expiresAt")
            .and_then(Value::as_str)
            .and_then(parse_iso8601_utc);
        let Some(expires_at) = expires_at else {
            continue;
        };
        if expires_at <= now {
            continue;
        }
        let request_type = object
            .get("requestTypes")
            .and_then(Value::as_array)
            .and_then(|types| types.first())
            .and_then(Value::as_str)
            .unwrap_or("fetch")
            .to_string();
        let mut candidate = Map::new();
        if let Some(anchor) = object.get("anchorHost") {
            candidate.insert("anchorHost".to_string(), anchor.clone());
        }
        if let Some(dependency) = object.get("dependencyHost") {
            candidate.insert("dependencyHost".to_string(), dependency.clone());
        }
        candidate.insert("requestType".to_string(), Value::String(request_type));
        match validate_candidate(
            &candidate,
            whitelist,
            protected_hosts,
            blocked_subdomains,
            explicit_whitelist,
        ) {
            CandidateValidation::Valid(normalized) => {
                let mut next = object.clone();
                next.insert(
                    "anchorHost".to_string(),
                    Value::String(normalized.anchor_host),
                );
                next.insert(
                    "dependencyHost".to_string(),
                    Value::String(normalized.dependency_host),
                );
                pruned.push(Value::Object(next));
            }
            CandidateValidation::Rejected { .. } => {}
        }
    }
    pruned
}

fn entry_pair(entry: &Value) -> (String, String) {
    let anchor = entry
        .get("anchorHost")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string();
    let dependency = entry
        .get("dependencyHost")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string();
    (anchor, dependency)
}

fn canonical_entries(entries: &[Value]) -> String {
    serde_json::to_string(&Value::Array(entries.to_vec())).unwrap_or_default()
}

fn document_value(
    generation: i64,
    applied_generation: i64,
    updated_at: &str,
    entries: &[Value],
) -> Value {
    json!({
        "version": 1,
        "generation": generation.max(0),
        "appliedGeneration": applied_generation.max(0),
        "updatedAt": updated_at,
        "entries": entries,
    })
}

pub fn serialize_document(document: &Value) -> String {
    let mut text = serde_json::to_string_pretty(document).unwrap_or_else(|_| "{}".to_string());
    text.push('\n');
    text
}

#[derive(Debug, Clone)]
pub struct OverlayParams {
    pub ttl_days: i64,
    pub capacity: usize,
    pub whitelist: Vec<String>,
    pub explicit_whitelist: Vec<String>,
    pub protected_hosts: Vec<String>,
    pub blocked_subdomains: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct OverlayUpdate {
    pub document: OverlayDocument,
    pub serialized: String,
    pub processed: usize,
    pub rejected: usize,
    pub changed: bool,
    pub should_write: bool,
    pub rejections: Vec<String>,
}

pub fn parse_host_list(value: &str) -> Vec<String> {
    value
        .split_whitespace()
        .filter_map(normalize_runtime_dependency_host)
        .collect()
}

/// Bounds on how fast and how far the overlay may grow. The queue is
/// user-writable, so these cap what an abusive client can make resolvable
/// (`Update-OpenPathRuntimeDependencyOverlay` on Windows).
#[derive(Debug, Clone, Copy)]
pub struct GrowthLimits {
    pub max_per_anchor: usize,
    pub rate_limit: usize,
    pub rate_window_seconds: i64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DependencyEvent {
    pub anchor_host: String,
    pub dependency_host: String,
    pub request_type: String,
    pub reason: &'static str,
}

#[derive(Debug, Clone)]
pub struct LimitedOverlayUpdate {
    pub update: OverlayUpdate,
    /// Net-new pairs that became resolvable in this batch.
    pub accepted: Vec<DependencyEvent>,
    pub limit_rejected: Vec<DependencyEvent>,
}

pub fn update_overlay(
    existing_raw: Option<&str>,
    request_lines: &str,
    params: &OverlayParams,
    now: i64,
    now_iso: &str,
) -> OverlayUpdate {
    merge_requests(existing_raw, request_lines, params, None, now, now_iso).update
}

/// `update_overlay` with the Windows growth limits and audit events; a
/// dependency the whitelist already covers is skipped instead of recorded.
pub fn update_overlay_limited(
    existing_raw: Option<&str>,
    request_lines: &str,
    params: &OverlayParams,
    limits: &GrowthLimits,
    now: i64,
    now_iso: &str,
) -> LimitedOverlayUpdate {
    merge_requests(
        existing_raw,
        request_lines,
        params,
        Some(limits),
        now,
        now_iso,
    )
}

fn merge_requests(
    existing_raw: Option<&str>,
    request_lines: &str,
    params: &OverlayParams,
    limits: Option<&GrowthLimits>,
    now: i64,
    now_iso: &str,
) -> LimitedOverlayUpdate {
    let existing = OverlayDocument::from_optional_raw(existing_raw);
    let previous_generation = existing.generation.max(0);
    let previous_applied = existing.applied_generation.max(0);
    let ttl = std::cmp::max(params.ttl_days, 1);
    let expires_at = format_utc(now + ttl * 86_400);

    let pruned = prune_entries(
        &existing.entries,
        now,
        &params.whitelist,
        &params.protected_hosts,
        &params.blocked_subdomains,
        &params.explicit_whitelist,
    );
    let before = canonical_entries(&pruned);
    let mut ordered: Vec<Value> = pruned.clone();
    let mut processed = 0usize;
    let mut rejected = 0usize;
    let mut rejections: Vec<String> = Vec::new();
    let mut added_keys: Vec<(String, String)> = Vec::new();
    let mut accepted: Vec<DependencyEvent> = Vec::new();
    let mut limit_rejected: Vec<DependencyEvent> = Vec::new();
    let mut recent_new = limits.map_or(0, |limits| {
        let window_start = now - limits.rate_window_seconds;
        pruned
            .iter()
            .filter(|entry| {
                entry
                    .get("firstSeen")
                    .and_then(Value::as_str)
                    .and_then(parse_iso8601_utc)
                    .is_some_and(|first_seen| first_seen >= window_start)
            })
            .count()
    });

    for raw_line in request_lines.lines() {
        let line = raw_line.trim();
        if line.is_empty() {
            continue;
        }
        let Ok(request) = serde_json::from_str::<Value>(line) else {
            rejected += 1;
            continue;
        };
        let Some(object) = request.as_object() else {
            rejected += 1;
            continue;
        };
        match validate_candidate(
            object,
            &params.whitelist,
            &params.protected_hosts,
            &params.blocked_subdomains,
            &params.explicit_whitelist,
        ) {
            CandidateValidation::Valid(normalized) => {
                if limits.is_some()
                    && host_matches_any(&normalized.dependency_host, &params.whitelist)
                {
                    continue;
                }
                let key = (
                    normalized.anchor_host.clone(),
                    normalized.dependency_host.clone(),
                );
                let position = ordered.iter().position(|entry| entry_pair(entry) == key);
                if let (Some(limits), None) = (limits, position) {
                    let for_anchor = ordered
                        .iter()
                        .filter(|entry| entry_pair(entry).0 == key.0)
                        .count();
                    let reason = if for_anchor >= limits.max_per_anchor.max(1) {
                        Some("anchor-capacity")
                    } else if recent_new >= limits.rate_limit.max(1) {
                        Some("rate-limit")
                    } else {
                        None
                    };
                    let event = DependencyEvent {
                        anchor_host: key.0.clone(),
                        dependency_host: key.1.clone(),
                        request_type: normalized.request_type.clone(),
                        reason: reason.unwrap_or("new-dependency"),
                    };
                    if reason.is_some() {
                        rejected += 1;
                        limit_rejected.push(event);
                        continue;
                    }
                    recent_new += 1;
                    accepted.push(event);
                }
                processed += 1;
                let index = match position {
                    Some(index) => index,
                    None => {
                        let mut map = Map::new();
                        map.insert(
                            "anchorHost".to_string(),
                            Value::String(normalized.anchor_host.clone()),
                        );
                        map.insert(
                            "dependencyHost".to_string(),
                            Value::String(normalized.dependency_host.clone()),
                        );
                        map.insert("requestTypes".to_string(), Value::Array(Vec::new()));
                        map.insert("firstSeen".to_string(), Value::String(now_iso.to_string()));
                        map.insert(
                            "source".to_string(),
                            Value::String("firefox-webrequest-local".to_string()),
                        );
                        ordered.push(Value::Object(map));
                        added_keys.push(key.clone());
                        ordered.len() - 1
                    }
                };
                if let Some(entry) = ordered.get_mut(index).and_then(Value::as_object_mut) {
                    let mut request_types: Vec<String> = entry
                        .get("requestTypes")
                        .and_then(Value::as_array)
                        .map(|types| {
                            types
                                .iter()
                                .filter_map(Value::as_str)
                                .map(ToString::to_string)
                                .collect()
                        })
                        .unwrap_or_default();
                    if !request_types.contains(&normalized.request_type) {
                        request_types.push(normalized.request_type);
                    }
                    request_types.sort();
                    entry.insert(
                        "requestTypes".to_string(),
                        Value::Array(request_types.into_iter().map(Value::String).collect()),
                    );
                    entry.insert("lastSeen".to_string(), Value::String(now_iso.to_string()));
                    entry.insert("expiresAt".to_string(), Value::String(expires_at.clone()));
                }
            }
            CandidateValidation::Rejected { rejection, .. } => {
                rejected += 1;
                if let Some(line) = rejection_reason_line(&rejection) {
                    rejections.push(line);
                }
            }
        }
    }

    if !added_keys.is_empty() {
        let new_generation = previous_generation + 1;
        for key in &added_keys {
            if let Some(entry) = ordered
                .iter_mut()
                .find(|entry| entry_pair(entry) == *key)
                .and_then(Value::as_object_mut)
            {
                entry.insert(
                    "generation".to_string(),
                    Value::Number(serde_json::Number::from(new_generation)),
                );
            }
        }
    }

    ordered.sort_by(|left, right| {
        let left_seen = left.get("lastSeen").and_then(Value::as_str).unwrap_or("");
        let right_seen = right.get("lastSeen").and_then(Value::as_str).unwrap_or("");
        right_seen.cmp(left_seen)
    });
    ordered.truncate(params.capacity);
    let after = canonical_entries(&ordered);
    let changed = before != after;
    let generation = next_document_generation(&ordered, previous_generation);
    let value = document_value(generation, previous_applied, now_iso, &ordered);
    let serialized = serialize_document(&value);
    let document = OverlayDocument {
        generation,
        applied_generation: previous_applied,
        entries: ordered,
        version: 1,
        updated_at: Some(now_iso.to_string()),
        exists: true,
        modified_seconds: None,
    };
    let should_write = changed || !existing.exists;
    LimitedOverlayUpdate {
        update: OverlayUpdate {
            document,
            serialized,
            processed,
            rejected,
            changed,
            should_write,
            rejections,
        },
        accepted,
        limit_rejected,
    }
}

#[derive(Debug, Clone)]
pub struct MarkAppliedResult {
    pub should_write: bool,
    pub serialized: Option<String>,
    pub document: OverlayDocument,
}

pub fn mark_applied(existing_raw: Option<&str>, now_iso: &str) -> MarkAppliedResult {
    let existing = OverlayDocument::from_optional_raw(existing_raw);
    if existing.generation <= 0 || existing.applied_generation >= existing.generation {
        return MarkAppliedResult {
            should_write: false,
            serialized: None,
            document: existing,
        };
    }
    let value = document_value(
        existing.generation,
        existing.generation,
        now_iso,
        &existing.entries,
    );
    let serialized = serialize_document(&value);
    MarkAppliedResult {
        should_write: true,
        serialized: Some(serialized),
        document: OverlayDocument {
            applied_generation: existing.generation,
            updated_at: Some(now_iso.to_string()),
            exists: true,
            ..existing
        },
    }
}

#[derive(Debug, Clone)]
pub struct DomainsResult {
    pub domains: Vec<String>,
    pub serialized: Option<String>,
}

pub fn overlay_domains(
    existing_raw: Option<&str>,
    prune: bool,
    params: &OverlayParams,
    now: i64,
    now_iso: &str,
) -> DomainsResult {
    let existing = OverlayDocument::from_optional_raw(existing_raw);
    let pruned = prune_entries(
        &existing.entries,
        now,
        &params.whitelist,
        &params.protected_hosts,
        &params.blocked_subdomains,
        &params.explicit_whitelist,
    );
    let mut serialized = None;
    if prune && canonical_entries(&pruned) != canonical_entries(&existing.entries) {
        let generation = next_document_generation(&pruned, existing.generation.max(0));
        let value = document_value(
            generation,
            existing.applied_generation.max(0),
            now_iso,
            &pruned,
        );
        serialized = Some(serialize_document(&value));
    }
    let mut domains: Vec<String> = pruned
        .iter()
        .filter_map(|entry| {
            entry
                .get("dependencyHost")
                .and_then(Value::as_str)
                .map(ToString::to_string)
        })
        .collect::<HashSet<String>>()
        .into_iter()
        .collect();
    domains.sort();
    DomainsResult {
        domains,
        serialized,
    }
}

/// Formats bounded rejection output as the Linux CLI logs it on stderr.
pub fn format_rejection_lines(rejections: &[String]) -> Vec<String> {
    let mut distinct: Vec<String> = Vec::new();
    for rejection in rejections {
        if !distinct.contains(rejection) {
            distinct.push(rejection.clone());
        }
    }
    let mut lines: Vec<String> = distinct
        .iter()
        .take(10)
        .map(|rejection| format!("runtime-dependency rejected: {}", rejection))
        .collect();
    if distinct.len() > 10 {
        lines.push(format!(
            "runtime-dependency rejections not shown: {} more",
            distinct.len() - 10
        ));
    }
    lines
}

#[cfg(test)]
mod tests {
    use super::*;

    fn params() -> OverlayParams {
        OverlayParams {
            ttl_days: 7,
            capacity: 300,
            whitelist: vec!["allowed.example".to_string()],
            explicit_whitelist: vec![],
            protected_hosts: vec!["github.com".to_string()],
            blocked_subdomains: vec!["blocked.allowed.example".to_string()],
        }
    }

    #[test]
    fn new_entries_get_generation_and_metadata_refresh_does_not_bump() {
        let request = "{\"anchorHost\":\"allowed.example\",\"dependencyHost\":\"cdn.example\",\"requestType\":\"fetch\"}\n";
        let first = update_overlay(
            None,
            request,
            &params(),
            1_800_000_000,
            "2027-01-15T08:00:00Z",
        );
        assert_eq!(first.document.generation, 1);
        assert_eq!(first.processed, 1);
        assert_eq!(first.document.applied_generation, 0);
        assert!(first.changed);

        let second = update_overlay(
            Some(&first.serialized),
            request,
            &params(),
            1_800_000_100,
            "2027-01-15T08:01:40Z",
        );
        assert_eq!(second.document.generation, 1);
        assert!(second.changed, "metadata refresh must persist lastSeen");
    }

    #[test]
    fn per_entry_readiness_handles_legacy_entries() {
        let legacy = json!({"anchorHost":"allowed.example","dependencyHost":"legacy.example"});
        assert!(entry_is_ready(&legacy, 2, 2));
        assert!(!entry_is_ready(&legacy, 2, 1));
        let stamped = json!({"generation": 1});
        assert!(entry_is_ready(&stamped, 3, 1));
        assert!(!entry_is_ready(&stamped, 3, 0));
    }

    #[test]
    fn bad_request_type_is_rejected_without_affecting_other_entries() {
        let whitelist = vec!["anchor.example".to_string()];
        let entry = |dependency: &str, request_type: &str| {
            json!({
                "anchorHost": "anchor.example",
                "dependencyHost": dependency,
                "requestTypes": [request_type],
                "expiresAt": "2099-01-01T00:00:00Z",
            })
        };
        let bad = json!({
            "anchorHost": "anchor.example",
            "dependencyHost": "bad.other.example",
            "requestType": "script\nforged",
        });
        assert!(matches!(
            validate_candidate(bad.as_object().unwrap(), &whitelist, &[], &[], &[]),
            CandidateValidation::Rejected {
                rejection: CandidateRejection::InvalidPayload,
                ..
            }
        ));
        let kept = prune_entries(
            &[
                entry("bad.other.example", "script\nforged"),
                entry("good.other.example", "script"),
            ],
            0,
            &whitelist,
            &[],
            &[],
            &[],
        );
        assert_eq!(kept.len(), 1);
        assert_eq!(kept[0]["dependencyHost"], "good.other.example");
    }
}
