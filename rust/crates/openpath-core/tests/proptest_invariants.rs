#![allow(clippy::unwrap_used, clippy::expect_used)]

use openpath_core::diagnostics::{
    sanitize_extension_diagnostic_event, EXTENSION_DIAGNOSTIC_ALLOWED_FIELDS,
};
use openpath_core::domains::normalize_runtime_dependency_host;
use openpath_core::whitelist::parse_whitelist_sections;
use proptest::prelude::*;
use serde_json::{json, Value};
use std::collections::HashSet;

fn diagnostic_key_strategy() -> impl Strategy<Value = String> {
    prop_oneof![
        proptest::sample::select(EXTENSION_DIAGNOSTIC_ALLOWED_FIELDS.to_vec())
            .prop_map(String::from),
        "[A-Za-z0-9_-]{1,40}".prop_map(String::from),
    ]
}

proptest! {
    #[test]
    fn whitelist_parser_never_panics_on_arbitrary_text(text in ".*") {
        let parsed = parse_whitelist_sections(&text);
        let reparsed = parse_whitelist_sections(&text);
        prop_assert_eq!(parsed, reparsed);
    }

    #[test]
    fn host_normalization_is_idempotent(raw in ".{0,300}") {
        if let Some(normalized) = normalize_runtime_dependency_host(&raw) {
            prop_assert_eq!(
                normalize_runtime_dependency_host(&normalized),
                Some(normalized.clone())
            );
            let padded = format!("  {}.  ", normalized);
            prop_assert_eq!(
                normalize_runtime_dependency_host(&padded),
                Some(normalized)
            );
        }
    }

    #[test]
    fn diagnostic_sanitizer_only_leaks_allowlisted_fields(
        key in diagnostic_key_strategy(),
        value in ".{0,200}",
    ) {
        let mut map = serde_json::Map::new();
        map.insert(key.clone(), Value::String(value.clone()));
        let event = Value::Object(map);
        let sanitized = sanitize_extension_diagnostic_event(&event);
        let allowed: HashSet<&str> = EXTENSION_DIAGNOSTIC_ALLOWED_FIELDS.iter().copied().collect();
        if allowed.contains(key.as_str())
            && !value.trim().is_empty()
            && !value.contains("://")
        {
            prop_assert!(sanitized.contains_key(&key));
        }
        for field in sanitized.keys() {
            prop_assert!(allowed.contains(field.as_str()));
            if let Some(text) = sanitized.get(field).and_then(Value::as_str) {
                prop_assert!(text.chars().count() <= 120);
                prop_assert!(!text.contains("://"));
            }
        }
    }

    #[test]
    fn diagnostic_sanitizer_never_emits_urls(url in "https?://[a-z0-9./?=&_-]{1,80}") {
        let event = json!({ "kind": "transport", "host": url });
        let sanitized = sanitize_extension_diagnostic_event(&event);
        prop_assert!(!sanitized.contains_key("host"));
    }
}
