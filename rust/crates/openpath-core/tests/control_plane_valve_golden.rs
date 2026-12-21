#![allow(clippy::unwrap_used, clippy::expect_used)]

use openpath_core::control_plane_valve::{
    cache_is_fresh, disable_valve, enable_valve, is_unicast_ipv4, latin1_decode, latin1_encode,
    remove_orphan_valve, remove_valve_block_bytes, set_valve_block_bytes, ControlPlaneValveCache,
    VALVE_BEGIN_MARKER,
};
use openpath_core::time_util::format_utc;
use serde_json::Value;
use std::collections::BTreeMap;
use std::path::PathBuf;

const NOW_SECONDS: i64 = 1_800_000_000;

fn fixture() -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../tests/contracts/dns-control-plane-valve.golden.json");
    let raw = std::fs::read_to_string(&path)
        .unwrap_or_else(|error| panic!("failed to read {}: {}", path.display(), error));
    serde_json::from_str(&raw).unwrap()
}

fn base64_encode(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for chunk in bytes.chunks(3) {
        let first = chunk[0];
        let second = *chunk.get(1).unwrap_or(&0);
        let third = *chunk.get(2).unwrap_or(&0);
        out.push(char::from(ALPHABET[(first >> 2) as usize]));
        out.push(char::from(
            ALPHABET[(((first & 0x03) << 4) | (second >> 4)) as usize],
        ));
        out.push(if chunk.len() > 1 {
            char::from(ALPHABET[(((second & 0x0f) << 2) | (third >> 6)) as usize])
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            char::from(ALPHABET[(third & 0x3f) as usize])
        } else {
            '='
        });
    }
    out
}

fn count_occurrences(text: &str, needle: &str) -> usize {
    text.match_indices(needle).count()
}

fn block_line_count(hosts_text: &str) -> usize {
    let Some(begin) = hosts_text.find(VALVE_BEGIN_MARKER) else {
        return 0;
    };
    let rest = &hosts_text[begin + VALVE_BEGIN_MARKER.len()..];
    let Some(end) = rest.find("# END OpenPath control-plane valve") else {
        return 0;
    };
    rest[..end]
        .split(['\r', '\n'])
        .filter(|line| !line.is_empty() && !line.starts_with("# "))
        .count()
}

fn string_list(value: &Value) -> Vec<String> {
    value
        .as_array()
        .map(|items| {
            items
                .iter()
                .map(|item| item.as_str().unwrap().to_string())
                .collect()
        })
        .unwrap_or_default()
}

fn hosts_from_input(input: &Value) -> BTreeMap<String, Vec<String>> {
    let mut hosts = BTreeMap::new();
    if let Some(cache_hosts) = input.get("cacheHosts").and_then(Value::as_object) {
        for (name, addresses) in cache_hosts {
            hosts.insert(name.clone(), string_list(addresses));
        }
    } else if let Some(names) = input.get("cacheHostNames").and_then(Value::as_array) {
        let addresses = input
            .get("cacheAddresses")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();
        for (index, name) in names.iter().enumerate() {
            // The capture harness converts each nested cacheAddresses entry
            // through PowerShell's `[string]@(...)` (space-joined) before
            // writing the cache file; mirror that to replay the vector.
            let entry = match addresses.get(index) {
                Some(Value::Array(items)) => vec![items
                    .iter()
                    .map(|item| item.as_str().unwrap())
                    .collect::<Vec<_>>()
                    .join(" ")],
                Some(Value::String(text)) => vec![text.clone()],
                _ => Vec::new(),
            };
            hosts.insert(name.as_str().unwrap().to_string(), entry);
        }
    }
    hosts
}

fn cache_for_input(input: &Value, now_seconds: i64) -> ControlPlaneValveCache {
    let age_hours = input.get("ageHours").and_then(Value::as_f64).unwrap_or(0.0);
    let captured_at = if let Some(captured_at) = input.get("capturedAt") {
        captured_at.as_str().unwrap_or_default().to_string()
    } else {
        format_utc(now_seconds - (age_hours * 3600.0).round() as i64)
    };
    ControlPlaneValveCache {
        captured_at,
        hosts: hosts_from_input(input),
    }
}

fn assert_string_array(actual: &[String], expected: &Value) {
    assert_eq!(actual, string_list(expected).as_slice());
}

#[test]
fn control_plane_valve_golden_vectors() {
    let doc = fixture();
    assert_eq!(doc["schemaVersion"], 1);
    let cases = doc["cases"].as_array().unwrap();
    assert!(cases.len() >= 14);
    let mut seen_operations = Vec::new();

    for case in cases {
        let name = case["name"].as_str().unwrap();
        let operation = case["operation"].as_str().unwrap();
        let input = &case["input"];
        let expected = &case["expected"];
        seen_operations.push(operation.to_string());

        match operation {
            "set-block" => {
                let current = latin1_encode(input["hostsLatin1"].as_str().unwrap());
                let lines = string_list(&input["lines"]);
                let (first, first_changed) = set_valve_block_bytes(&current, &lines);
                let (second, second_changed) = set_valve_block_bytes(&first, &lines);
                let first_text = latin1_decode(&first);
                assert_eq!(
                    first_changed,
                    expected["changed"].as_bool().unwrap(),
                    "{name} changed"
                );
                assert!(expected["success"].as_bool().unwrap(), "{name} success");
                assert_eq!(
                    second_changed,
                    expected["secondChanged"].as_bool().unwrap(),
                    "{name} secondChanged"
                );
                assert_eq!(
                    base64_encode(&first),
                    expected["hostsBase64"].as_str().unwrap(),
                    "{name} hostsBase64"
                );
                assert_eq!(
                    first_text,
                    expected["hostsLatin1"].as_str().unwrap(),
                    "{name} hostsLatin1"
                );
                assert_eq!(
                    base64_encode(&second),
                    expected["secondHostsBase64"].as_str().unwrap(),
                    "{name} secondHostsBase64"
                );
                assert_eq!(
                    count_occurrences(&first_text, VALVE_BEGIN_MARKER),
                    expected["blockCount"].as_u64().unwrap() as usize,
                    "{name} blockCount"
                );
                if let Some(needle) = input.get("staleNeedle").and_then(Value::as_str) {
                    assert_eq!(
                        first_text.contains(needle),
                        expected["staleNeedlePresent"].as_bool().unwrap(),
                        "{name} staleNeedlePresent"
                    );
                }
            }
            "remove-block" => {
                let current = latin1_encode(input["textLatin1"].as_str().unwrap());
                let first = remove_valve_block_bytes(&current);
                let second = remove_valve_block_bytes(&first);
                let first_text = latin1_decode(&first);
                assert_eq!(
                    first_text,
                    expected["resultLatin1"].as_str().unwrap(),
                    "{name} resultLatin1"
                );
                assert_eq!(
                    base64_encode(&first),
                    expected["resultBase64"].as_str().unwrap(),
                    "{name} resultBase64"
                );
                assert_eq!(
                    first == second,
                    expected["idempotent"].as_bool().unwrap(),
                    "{name} idempotent"
                );
                assert_eq!(
                    count_occurrences(&first_text, VALVE_BEGIN_MARKER),
                    expected["blockCount"].as_u64().unwrap() as usize,
                    "{name} blockCount"
                );
            }
            "test-ipv4" => {
                let results = expected["results"].as_array().unwrap();
                for result in results {
                    let address = result["address"].as_str().unwrap();
                    assert_eq!(
                        is_unicast_ipv4(address),
                        result["accepted"].as_bool().unwrap(),
                        "{name} {address}"
                    );
                }
            }
            "cache-fresh" => {
                let max_age_days = input["maxAgeDays"].as_u64().unwrap() as u32;
                for item in input["cases"].as_array().unwrap() {
                    let case_name = item["name"].as_str().unwrap();
                    let captured_at = if let Some(captured_at) = item.get("capturedAt") {
                        captured_at.as_str().unwrap_or_default().to_string()
                    } else {
                        let age_hours = item["ageHours"].as_f64().unwrap();
                        format_utc(NOW_SECONDS - (age_hours * 3600.0).round() as i64)
                    };
                    let expected_row = expected["results"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .find(|row| row["name"].as_str() == Some(case_name))
                        .unwrap();
                    assert_eq!(
                        cache_is_fresh(&captured_at, max_age_days, NOW_SECONDS),
                        expected_row["fresh"].as_bool().unwrap(),
                        "{name}/{case_name}"
                    );
                }
            }
            "enable-valve" => {
                let current = latin1_encode(input["hostsLatin1"].as_str().unwrap());
                let cache = cache_for_input(input, NOW_SECONDS);
                let result = enable_valve(
                    &current,
                    &cache,
                    NOW_SECONDS,
                    input["reason"].as_str().unwrap(),
                );
                assert_eq!(
                    result.activated,
                    expected["activated"].as_bool().unwrap(),
                    "{name} activated"
                );
                match expected.get("reasonCode") {
                    Some(Value::String(reason)) => {
                        assert_eq!(result.reason_code, Some(reason.as_str()), "{name} reason")
                    }
                    _ => assert_eq!(result.reason_code, None, "{name} reason"),
                }
                assert_string_array(&result.valve_hosts, &expected["valveHosts"]);
                let hosts_text = latin1_decode(&result.hosts);
                assert_eq!(
                    base64_encode(&result.hosts),
                    expected["hostsBase64"].as_str().unwrap(),
                    "{name} hostsBase64"
                );
                assert_eq!(
                    hosts_text,
                    expected["hostsLatin1"].as_str().unwrap(),
                    "{name} hostsLatin1"
                );
                assert_eq!(
                    count_occurrences(&hosts_text, VALVE_BEGIN_MARKER),
                    expected["blockCount"].as_u64().unwrap() as usize,
                    "{name} blockCount"
                );
                assert_eq!(
                    block_line_count(&hosts_text),
                    expected["blockLineCount"].as_u64().unwrap() as usize,
                    "{name} blockLineCount"
                );
                let state_present = result.state.is_some();
                assert_eq!(
                    state_present,
                    expected["statePresent"].as_bool().unwrap(),
                    "{name} statePresent"
                );
                match (&result.state, expected.get("stateMode")) {
                    (Some(state), Some(Value::String(mode))) => {
                        assert_eq!(&state.mode, mode, "{name} stateMode");
                        assert_eq!(
                            Some(state.reason.as_str()),
                            expected.get("stateReason").and_then(Value::as_str),
                            "{name} stateReason"
                        );
                        assert_string_array(&state.valve_hosts, &expected["stateValveHosts"]);
                    }
                    (None, _) => {
                        assert!(expected.get("stateMode").is_none_or(Value::is_null));
                        assert!(expected.get("stateReason").is_none_or(Value::is_null));
                        assert_string_array(&result.valve_hosts, &expected["stateValveHosts"]);
                    }
                    _ => panic!("{name} unexpected state expectation"),
                }
            }
            "disable-valve" => {
                let original = latin1_encode(input["hostsLatin1"].as_str().unwrap());
                let cache = cache_for_input(input, NOW_SECONDS);
                let enabled = enable_valve(
                    &original,
                    &cache,
                    NOW_SECONDS,
                    input["reason"].as_str().unwrap(),
                );
                assert!(enabled.activated, "{name} enable for disable case");
                let first = disable_valve(&enabled.hosts, enabled.state.is_some());
                let second = disable_valve(&first.hosts, first.state_present);
                assert_eq!(
                    base64_encode(&enabled.hosts),
                    expected["enabledBase64"].as_str().unwrap(),
                    "{name} enabledBase64"
                );
                assert_eq!(
                    base64_encode(&first.hosts),
                    expected["restoredBase64"].as_str().unwrap(),
                    "{name} restoredBase64"
                );
                assert_eq!(
                    base64_encode(&first.hosts) == base64_encode(&original),
                    expected["restoredMatchesOriginal"].as_bool().unwrap(),
                    "{name} restoredMatchesOriginal"
                );
                assert_eq!(
                    first.success,
                    expected["firstSuccess"].as_bool().unwrap(),
                    "{name} firstSuccess"
                );
                assert_eq!(
                    first.changed,
                    expected["firstChanged"].as_bool().unwrap(),
                    "{name} firstChanged"
                );
                assert_eq!(
                    second.success,
                    expected["secondSuccess"].as_bool().unwrap(),
                    "{name} secondSuccess"
                );
                assert_eq!(
                    second.changed,
                    expected["secondChanged"].as_bool().unwrap(),
                    "{name} secondChanged"
                );
                assert_eq!(
                    first.state_present || second.state_present,
                    expected["statePresent"].as_bool().unwrap(),
                    "{name} statePresent"
                );
            }
            "orphan-valve" => {
                let original = latin1_encode(input["hostsLatin1"].as_str().unwrap());
                let cache = cache_for_input(input, NOW_SECONDS);
                let enabled = enable_valve(&original, &cache, NOW_SECONDS, "dns_proxy_down");
                assert!(enabled.activated, "{name} enable for orphan case");
                let keep_state = input["keepState"].as_bool().unwrap();
                let (first_hosts, first_removed) = remove_orphan_valve(&enabled.hosts, keep_state);
                let (second_hosts, second_removed) = remove_orphan_valve(&first_hosts, keep_state);
                assert_eq!(
                    first_removed,
                    expected["firstRemoved"].as_bool().unwrap(),
                    "{name} firstRemoved"
                );
                assert_eq!(
                    second_removed,
                    expected["secondRemoved"].as_bool().unwrap(),
                    "{name} secondRemoved"
                );
                assert_eq!(
                    base64_encode(&enabled.hosts),
                    expected["beforeBase64"].as_str().unwrap(),
                    "{name} beforeBase64"
                );
                assert_eq!(
                    base64_encode(&first_hosts),
                    expected["afterFirstBase64"].as_str().unwrap(),
                    "{name} afterFirstBase64"
                );
                assert_eq!(
                    base64_encode(&second_hosts),
                    expected["afterSecondBase64"].as_str().unwrap(),
                    "{name} afterSecondBase64"
                );
                assert_eq!(
                    base64_encode(&first_hosts) == base64_encode(&original),
                    expected["restoredMatchesOriginal"].as_bool().unwrap(),
                    "{name} restoredMatchesOriginal"
                );
            }
            other => panic!("unknown valve golden operation {other}"),
        }
    }

    for expected_operation in [
        "set-block",
        "remove-block",
        "test-ipv4",
        "cache-fresh",
        "enable-valve",
        "disable-valve",
        "orphan-valve",
    ] {
        assert!(
            seen_operations
                .iter()
                .any(|item| item == expected_operation),
            "missing golden operation {expected_operation}"
        );
    }
}
