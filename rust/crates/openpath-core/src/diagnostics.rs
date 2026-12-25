//! Extension diagnostics sanitizer, rate limiter and chatty-action aggregation.

use serde_json::{Map, Number, Value};
use std::collections::HashMap;

pub const EXTENSION_DIAGNOSTIC_ALLOWED_FIELDS: &[&str] = &[
    "ts",
    "kind",
    "tabId",
    "frameId",
    "type",
    "anchorHost",
    "dependencyHost",
    "host",
    "transport",
    "from",
    "to",
    "outcome",
    "ms",
    "reason",
    "navigationId",
    "methodKnown",
    "committed",
    "source",
];

pub const EXTENSION_DIAGNOSTIC_MAX_EVENTS: usize = 50;
pub const EXTENSION_DIAGNOSTIC_RATE_LIMIT: u32 = 60;
pub const EXTENSION_DIAGNOSTIC_RATE_WINDOW_SECONDS: i64 = 60;
pub const EXTENSION_DIAGNOSTIC_MAX_TEXT_CHARS: usize = 120;

pub fn is_url_like(text: &str) -> bool {
    text.contains("://")
}

fn truncate_chars(text: &str, max_chars: usize) -> String {
    text.chars().take(max_chars).collect()
}

/// Sanitizes one diagnostic event: only allowlisted fields survive, URLs and
/// free text are dropped, long strings are truncated.
pub fn sanitize_extension_diagnostic_event(event: &Value) -> Map<String, Value> {
    let mut sanitized = Map::new();
    let Some(object) = event.as_object() else {
        return sanitized;
    };
    for field in EXTENSION_DIAGNOSTIC_ALLOWED_FIELDS {
        let Some(value) = object.get(*field) else {
            continue;
        };
        if value.is_null() {
            continue;
        }
        match value {
            Value::Bool(boolean) => {
                sanitized.insert((*field).to_string(), Value::Bool(*boolean));
            }
            Value::Number(number) => {
                if let Some(integer) = number.as_i64() {
                    sanitized.insert((*field).to_string(), Value::Number(Number::from(integer)));
                } else if let Some(integer) = number.as_u64() {
                    sanitized.insert((*field).to_string(), Value::Number(Number::from(integer)));
                } else if let Some(float) = number.as_f64() {
                    let rounded = (float * 1000.0).round() / 1000.0;
                    if let Some(rounded_number) = Number::from_f64(rounded) {
                        sanitized.insert((*field).to_string(), Value::Number(rounded_number));
                    }
                }
            }
            Value::String(text) => {
                let trimmed = text.trim();
                if trimmed.is_empty() || is_url_like(trimmed) {
                    continue;
                }
                sanitized.insert(
                    (*field).to_string(),
                    Value::String(truncate_chars(trimmed, EXTENSION_DIAGNOSTIC_MAX_TEXT_CHARS)),
                );
            }
            _ => {}
        }
    }
    sanitized
}

/// Sanitizes up to 50 events and returns `(sanitized, dropped)`.
pub fn sanitize_diagnostic_events(message: &Value) -> (Vec<Map<String, Value>>, usize) {
    let events = message
        .get("events")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let mut sanitized_events = Vec::new();
    let mut dropped = 0usize;
    for event in events.iter().take(EXTENSION_DIAGNOSTIC_MAX_EVENTS) {
        let sanitized = sanitize_extension_diagnostic_event(event);
        if sanitized.is_empty() {
            dropped += 1;
            continue;
        }
        sanitized_events.push(sanitized);
    }
    if events.len() > EXTENSION_DIAGNOSTIC_MAX_EVENTS {
        dropped += events.len() - EXTENSION_DIAGNOSTIC_MAX_EVENTS;
    }
    (sanitized_events, dropped)
}

pub struct DiagnosticsRateLimiter {
    window_start: i64,
    messages: u32,
}

impl DiagnosticsRateLimiter {
    pub fn new(now_seconds: i64) -> Self {
        Self {
            window_start: now_seconds,
            messages: 0,
        }
    }

    /// Records a batch message. Returns `true` when the message is rate limited.
    pub fn record(&mut self, now_seconds: i64) -> bool {
        if now_seconds - self.window_start >= EXTENSION_DIAGNOSTIC_RATE_WINDOW_SECONDS {
            self.window_start = now_seconds;
            self.messages = 0;
        }
        self.messages += 1;
        self.messages > EXTENSION_DIAGNOSTIC_RATE_LIMIT
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChattySummary {
    pub action: String,
    pub count: u64,
    pub window_seconds: i64,
}

#[derive(Debug, Default)]
pub struct ChattyAggregator {
    entries: HashMap<String, (u64, i64)>,
}

impl ChattyAggregator {
    pub fn new() -> Self {
        Self::default()
    }

    /// Records a chatty action; returns a summary once per 60 s window or 500
    /// messages for that action.
    pub fn record(&mut self, action: &str, now_seconds: i64) -> Option<ChattySummary> {
        let entry = self
            .entries
            .entry(action.to_string())
            .or_insert((0, now_seconds));
        entry.0 += 1;
        let elapsed = now_seconds - entry.1;
        if elapsed >= 60 || entry.0 >= 500 {
            let summary = ChattySummary {
                action: action.to_string(),
                count: entry.0,
                window_seconds: elapsed.max(0),
            };
            entry.0 = 0;
            entry.1 = now_seconds;
            return Some(summary);
        }
        None
    }
}

/// Actions that are aggregated instead of logged one line per message.
pub fn is_chatty_action(action: &str) -> bool {
    matches!(
        action,
        "check-local-runtime-dependency"
            | "get-policy-version"
            | "get-local-content-policy"
            | "get-signed-policy"
            | "get-blocked-paths"
            | "get-blocked-subdomains"
            | "get-allowed-paths"
            | "get-navigation-policy"
            | "get-local-hosts"
            | "report-extension-diagnostics"
            | "record-browser-activity"
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn sanitizer_keeps_only_allowlisted_fields_and_drops_urls() {
        let event = json!({
            "ts": 1791000000000_i64,
            "kind": "reload-decision",
            "reason": "reloaded",
            "url": "https://example.invalid/private",
            "secretField": "should-drop",
            "ms": 12.3456,
            "committed": true
        });
        let sanitized = sanitize_extension_diagnostic_event(&event);
        assert_eq!(
            sanitized.get("ts").and_then(Value::as_i64),
            Some(1791000000000)
        );
        assert_eq!(
            sanitized.get("kind").and_then(Value::as_str),
            Some("reload-decision")
        );
        assert_eq!(sanitized.get("ms").and_then(Value::as_f64), Some(12.346));
        assert_eq!(
            sanitized.get("committed").and_then(Value::as_bool),
            Some(true)
        );
        assert!(!sanitized.contains_key("url"));
        assert!(!sanitized.contains_key("secretField"));

        let dropped_url = sanitize_extension_diagnostic_event(&json!({
            "kind": "transport",
            "host": "https://example.invalid/x"
        }));
        assert!(!dropped_url.contains_key("host"));
    }

    #[test]
    fn url_detection_catches_embedded_schemes() {
        assert!(is_url_like("https://example.invalid/x"));
        assert!(is_url_like("redirect https://secret.example/path"));
        assert!(!is_url_like("plain text"));
        assert!(!is_url_like(""));
    }

    #[test]
    fn sanitizer_truncates_long_strings() {
        let long = "k".repeat(200);
        let sanitized = sanitize_extension_diagnostic_event(&json!({"kind": long}));
        assert_eq!(
            sanitized.get("kind").and_then(Value::as_str).unwrap().len(),
            120
        );
    }

    #[test]
    fn rate_limiter_allows_sixty_messages_per_window() {
        let mut limiter = DiagnosticsRateLimiter::new(1000);
        for index in 0..60 {
            assert!(!limiter.record(1000 + index), "message {} allowed", index);
        }
        assert!(
            limiter.record(1059),
            "61st message in the same window is limited"
        );
        assert!(!limiter.record(1120), "new window after 60s");
    }

    #[test]
    fn chatty_aggregator_emits_after_500_or_window() {
        let mut aggregator = ChattyAggregator::new();
        assert!(aggregator.record("get-policy-version", 100).is_none());
        let summary = aggregator.record("get-policy-version", 161);
        assert_eq!(summary.unwrap().count, 2);
        let mut burst = ChattyAggregator::new();
        let mut last = None;
        for index in 0..500 {
            last = burst.record("get-blocked-paths", 100);
            assert_eq!(last.is_some(), index == 499);
        }
        assert_eq!(last.unwrap().count, 500);
    }

    #[test]
    fn navigation_policy_reads_are_aggregated() {
        assert!(is_chatty_action("get-navigation-policy"));
        assert!(is_chatty_action("get-local-hosts"));
    }
}
