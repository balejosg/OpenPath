#![allow(clippy::unwrap_used, clippy::expect_used)]

use openpath_core::domains::{
    classify_local_content_url, is_loopback_host, normalize_runtime_dependency_host,
    valid_check_domains, LocalContentClass,
};
use openpath_core::overlay::{
    entry_is_ready, entry_state, mark_applied, overlay_domains, update_overlay, OverlayDocument,
    OverlayParams,
};
use openpath_core::time_util::{format_utc, parse_iso8601_utc};
use openpath_core::whitelist::{parse_whitelist_sections, section_hash};
use serde_json::Value;
use std::path::PathBuf;

fn contract_fixture(name: &str) -> String {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../tests/contracts")
        .join(name);
    std::fs::read_to_string(&path)
        .unwrap_or_else(|error| panic!("failed to read {}: {}", path.display(), error))
}

fn params_from(value: Option<&Value>) -> OverlayParams {
    let object = value.and_then(Value::as_object);
    let list = |key: &str| -> Vec<String> {
        object
            .and_then(|map| map.get(key))
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .filter_map(Value::as_str)
                    .map(ToString::to_string)
                    .collect()
            })
            .unwrap_or_default()
    };
    OverlayParams {
        ttl_days: object
            .and_then(|map| map.get("ttlDays"))
            .and_then(Value::as_i64)
            .unwrap_or(7),
        capacity: object
            .and_then(|map| map.get("capacity"))
            .and_then(Value::as_u64)
            .unwrap_or(300) as usize,
        whitelist: list("whitelist"),
        explicit_whitelist: list("explicitWhitelist"),
        protected_hosts: list("protectedHosts"),
        blocked_subdomains: list("blockedSubdomains"),
    }
}

#[test]
fn whitelist_sections_golden_vectors() {
    let raw = contract_fixture("whitelist-sections.golden.json");
    let doc: Value = serde_json::from_str(&raw).unwrap();
    assert_eq!(doc["schemaVersion"], 1);
    let cases = doc["cases"].as_array().unwrap();
    assert!(cases.len() >= 8);
    for case in cases {
        let name = case["name"].as_str().unwrap();
        let input = case["input"].as_str().unwrap();
        let expected = &case["expected"];
        let parsed = parse_whitelist_sections(input);
        let list = |key: &str| -> Vec<String> {
            expected[key]
                .as_array()
                .unwrap()
                .iter()
                .map(|value| value.as_str().unwrap().to_string())
                .collect()
        };
        assert_eq!(parsed.whitelist, list("whitelist"), "{} whitelist", name);
        assert_eq!(
            parsed.explicit_whitelist,
            list("explicitWhitelist"),
            "{} explicitWhitelist",
            name
        );
        assert_eq!(
            parsed.blocked_subdomains,
            list("blockedSubdomains"),
            "{} blockedSubdomains",
            name
        );
        assert_eq!(
            parsed.blocked_paths,
            list("blockedPaths"),
            "{} blockedPaths",
            name
        );
        assert_eq!(
            parsed.allowed_paths,
            list("allowedPaths"),
            "{} allowedPaths",
            name
        );
        assert_eq!(
            parsed.is_disabled,
            expected["isDisabled"].as_bool().unwrap(),
            "{} isDisabled",
            name
        );
        assert_eq!(
            parsed.read_succeeded,
            expected["readSucceeded"].as_bool().unwrap(),
            "{} readSucceeded",
            name
        );
        let hashes = expected["hashes"].as_object().unwrap();
        assert_eq!(
            section_hash(&parsed.whitelist),
            hashes["whitelist"].as_str().unwrap(),
            "{} whitelist hash",
            name
        );
        assert_eq!(
            section_hash(&parsed.blocked_subdomains),
            hashes["blockedSubdomains"].as_str().unwrap(),
            "{} blockedSubdomains hash",
            name
        );
        assert_eq!(
            section_hash(&parsed.blocked_paths),
            hashes["blockedPaths"].as_str().unwrap(),
            "{} blockedPaths hash",
            name
        );
        assert_eq!(
            section_hash(&parsed.allowed_paths),
            hashes["allowedPaths"].as_str().unwrap(),
            "{} allowedPaths hash",
            name
        );
    }
}

#[test]
fn runtime_dependency_overlay_golden_vectors() {
    let raw = contract_fixture("runtime-dependency-overlay.golden.json");
    let doc: Value = serde_json::from_str(&raw).unwrap();
    assert_eq!(doc["schemaVersion"], 1);
    let cases = doc["cases"].as_array().unwrap();
    assert!(cases.len() >= 10);
    for case in cases {
        let name = case["name"].as_str().unwrap();
        let operation = case["operation"].as_str().unwrap();
        let now = parse_iso8601_utc(case["now"].as_str().unwrap()).unwrap();
        let now_iso = format_utc(now);
        let existing_raw = case
            .get("overlay")
            .filter(|value| !value.is_null())
            .map(|value| serde_json::to_string(value).unwrap());
        let expected = &case["expected"];
        match operation {
            "update" => {
                let params = params_from(case.get("params"));
                let request_lines = case["requests"].as_str().unwrap_or_default();
                let result = update_overlay(
                    existing_raw.as_deref(),
                    request_lines,
                    &params,
                    now,
                    &now_iso,
                );
                assert_eq!(
                    result.processed,
                    expected["processed"].as_u64().unwrap() as usize,
                    "{}",
                    name
                );
                assert_eq!(
                    result.rejected,
                    expected["rejected"].as_u64().unwrap() as usize,
                    "{}",
                    name
                );
                assert_eq!(
                    result.changed,
                    expected["changed"].as_bool().unwrap(),
                    "{}",
                    name
                );
                assert_eq!(
                    result.should_write,
                    expected["written"].as_bool().unwrap(),
                    "{} written",
                    name
                );
                let stderr_lines: Vec<String> = result
                    .rejections
                    .iter()
                    .map(|line| format!("runtime-dependency rejected: {}", line))
                    .collect();
                let expected_stderr: Vec<String> = expected["stderr"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|value| value.as_str().unwrap().to_string())
                    .collect();
                assert_eq!(stderr_lines, expected_stderr, "{} rejections", name);
                if expected["written"].as_bool().unwrap() {
                    if let Some(expected_doc) = expected.get("document") {
                        let parsed: Value = serde_json::from_str(&result.serialized).unwrap();
                        assert_eq!(&parsed, expected_doc, "{} document", name);
                    }
                }
                if let Some(entry_count) = expected.get("entryCount").and_then(Value::as_u64) {
                    assert_eq!(
                        result.document.entries.len() as u64,
                        entry_count,
                        "{}",
                        name
                    );
                    assert_eq!(
                        result.document.generation,
                        expected["generation"].as_i64().unwrap(),
                        "{} generation",
                        name
                    );
                    assert_eq!(
                        result.document.applied_generation,
                        expected["appliedGeneration"].as_i64().unwrap(),
                        "{} appliedGeneration",
                        name
                    );
                }
            }
            "domains" => {
                let params = params_from(case.get("params"));
                let prune = case.get("prune").and_then(Value::as_bool).unwrap_or(false);
                let result =
                    overlay_domains(existing_raw.as_deref(), prune, &params, now, &now_iso);
                let expected_domains: Vec<String> = expected["domains"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|value| value.as_str().unwrap().to_string())
                    .collect();
                assert_eq!(result.domains, expected_domains, "{} domains", name);
                if expected["written"].as_bool().unwrap() {
                    let parsed: Value = serde_json::from_str(
                        result.serialized.as_deref().expect("expected rewrite"),
                    )
                    .unwrap();
                    assert_eq!(&parsed, &expected["document"], "{} document", name);
                } else {
                    assert!(result.serialized.is_none(), "{} should not rewrite", name);
                }
            }
            "mark-applied" => {
                let result = mark_applied(existing_raw.as_deref(), &now_iso);
                let expected_written = expected["written"].as_bool().unwrap();
                assert_eq!(result.should_write, expected_written, "{} written", name);
                if expected_written {
                    let parsed: Value =
                        serde_json::from_str(result.serialized.as_deref().unwrap()).unwrap();
                    let expected_doc = &expected["document"];
                    assert_eq!(&parsed, expected_doc, "{} document", name);
                    assert_eq!(
                        parsed["appliedGeneration"].as_i64().unwrap(),
                        parsed["generation"].as_i64().unwrap(),
                        "{} applied == generation",
                        name
                    );
                }
            }
            "readiness" => {
                let parsed = OverlayDocument::parse(existing_raw.as_deref().unwrap());
                for (index, query) in case["queries"].as_array().unwrap().iter().enumerate() {
                    let anchor = query["anchorHost"].as_str().unwrap();
                    let dependency = query["dependencyHost"].as_str().unwrap();
                    let expected_result = &expected["results"][index];
                    let state = entry_state(&parsed, anchor, dependency);
                    assert_eq!(
                        state.ready,
                        expected_result["ready"].as_bool().unwrap(),
                        "{} query {}",
                        name,
                        index
                    );
                    assert_eq!(
                        state.runtime_dependency_state(),
                        expected_result["runtimeDependencyState"].as_str().unwrap(),
                        "{} query {}",
                        name,
                        index
                    );
                }
                let legacy = parsed.entries.first().cloned().unwrap_or(Value::Null);
                assert!(
                    entry_is_ready(&legacy, parsed.generation, parsed.applied_generation)
                        || parsed.entries.is_empty()
                );
            }
            other => panic!("unknown golden operation: {}", other),
        }
    }
}

#[test]
fn loopback_hosts_fixture_matches_contract() {
    let raw = contract_fixture("loopback-hosts.json");
    let cases: Vec<Value> = serde_json::from_str(&raw).unwrap();
    for case in cases {
        let host = case["host"].as_str().unwrap();
        let expected = case["loopback"].as_bool().unwrap();
        if host.starts_with('[') {
            // Bracketed IPv6 literals are classified by the extension; the
            // native host rejects them during domain validation.
            let accepted = valid_check_domains(&[Value::String(host.to_string())], 50);
            assert!(
                accepted.is_empty(),
                "{} must be rejected by domain validation",
                host
            );
            continue;
        }
        assert_eq!(is_loopback_host(host), expected, "{}", host);
    }
}

#[test]
fn local_content_urls_fixture_matches_contract() {
    let raw = contract_fixture("local-content-urls.json");
    let cases: Vec<Value> = serde_json::from_str(&raw).unwrap();
    for case in cases {
        let url = case["url"].as_str().unwrap();
        let expected = match case["class"].as_str().unwrap() {
            "governed" => LocalContentClass::Governed,
            "safe" => LocalContentClass::Safe,
            "none" => LocalContentClass::None,
            other => panic!("unknown class {}", other),
        };
        assert_eq!(classify_local_content_url(url), expected, "{}", url);
    }
}

#[test]
fn domain_fixtures_match_normalization() {
    let valid = contract_fixture("domain-valid.txt");
    for line in valid.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        assert!(
            normalize_runtime_dependency_host(line).is_some(),
            "expected valid: {}",
            line
        );
    }
    let invalid = contract_fixture("domain-invalid.txt");
    for line in invalid.lines() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        assert!(
            normalize_runtime_dependency_host(line).is_none(),
            "expected invalid: {}",
            line
        );
    }
}

#[test]
fn contract_constants_match_whitelist_format_contract() {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../shared/contracts/whitelist-format.contract.json");
    let raw = std::fs::read_to_string(path).unwrap();
    let contract: Value = serde_json::from_str(&raw).unwrap();
    assert_eq!(
        openpath_core::contract_constants::WHITELIST_DISABLED_SENTINEL,
        contract["disabledSentinel"].as_str().unwrap()
    );
    assert_eq!(
        openpath_core::contract_constants::WHITELIST_LOOPBACK_RULE,
        contract["loopbackRule"].as_str().unwrap()
    );
    assert_eq!(
        openpath_core::contract_constants::WHITELIST_SECTION_HEADER_WHITELIST,
        contract["sectionHeaders"]["whitelist"].as_str().unwrap()
    );
    assert_eq!(
        openpath_core::contract_constants::WINDOWS_CAPTIVE_PORTAL_PROBE_DOMAINS.len(),
        contract["captivePortalProbeDomains"]["windows"]
            .as_array()
            .unwrap()
            .len()
    );
}
