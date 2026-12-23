#![allow(clippy::unwrap_used, clippy::expect_used)]

use openpath_dns_forwarder::policy::{
    Decision, DnsPolicyConfig, DnsPolicySnapshot, PolicyMode, UpstreamGroup,
};
use openpath_dns_forwarder::sslip::extract_ipv4;
use openpath_dns_forwarder::wire::{
    build_local_response, parse_dns_query, parse_dns_response, ParsedAnswer, ParsedResponse,
    RCODE_NXDOMAIN, RCODE_SERVFAIL, SYNTHETIC_A_TTL,
};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::net::{Ipv4Addr, Ipv6Addr, SocketAddr};
use std::path::PathBuf;

fn fixture() -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../tests/contracts/dns-policy-resolution.golden.json");
    let raw = std::fs::read_to_string(&path)
        .unwrap_or_else(|error| panic!("failed to read {}: {}", path.display(), error));
    serde_json::from_str(&raw).unwrap()
}

fn qtype_value(name: &str) -> u16 {
    match name {
        "A" => 1,
        "AAAA" => 28,
        "HTTPS" => 65,
        "ANY" => 255,
        other => panic!("unsupported golden qtype {other}"),
    }
}

fn build_query(id: u16, qname: &str, qtype: u16) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&id.to_be_bytes());
    out.extend_from_slice(&0x0100u16.to_be_bytes());
    out.extend_from_slice(&1u16.to_be_bytes());
    out.extend_from_slice(&[0u8; 6]);
    for label in qname.trim_end_matches('.').split('.') {
        out.push(label.len() as u8);
        out.extend_from_slice(label.as_bytes());
    }
    out.push(0);
    out.extend_from_slice(&qtype.to_be_bytes());
    out.extend_from_slice(&1u16.to_be_bytes());
    out
}

fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push_str(&format!("{byte:02x}"));
    }
    out
}

fn answer_matches(decoded: &ParsedAnswer, expected: &Value) -> bool {
    if decoded.rtype
        != match expected["type"].as_str().unwrap() {
            "A" => 1,
            "AAAA" => 28,
            "HTTPS" => 65,
            "ANY" => 255,
            other => panic!("unsupported golden answer type {other}"),
        }
    {
        return false;
    }
    if decoded.ttl != expected["ttl"].as_u64().unwrap() as u32 {
        return false;
    }
    if let Some(address) = expected.get("address").and_then(Value::as_str) {
        if decoded.rtype == 1 && decoded.rdata.len() == 4 {
            let parsed = Ipv4Addr::new(
                decoded.rdata[0],
                decoded.rdata[1],
                decoded.rdata[2],
                decoded.rdata[3],
            );
            return parsed.to_string() == address;
        }
        if decoded.rtype == 28 && decoded.rdata.len() == 16 {
            let mut octets = [0u8; 16];
            octets.copy_from_slice(&decoded.rdata);
            let parsed = Ipv6Addr::from(octets);
            return parsed.to_string() == address;
        }
        return false;
    }
    if let Some(expected_hex) = expected.get("rdataHex").and_then(Value::as_str) {
        return hex(&decoded.rdata) == expected_hex;
    }
    true
}

fn assert_local_response(
    decoded: &ParsedResponse,
    query_id: u16,
    qname: &str,
    expected_rcode: u8,
    expected_aa: bool,
    expected_answers: Option<&[Value]>,
) {
    assert_eq!(decoded.id, query_id);
    assert!(decoded.flags & 0x8000 != 0, "QR flag");
    assert!(decoded.flags & 0x0200 == 0, "TC flag");
    assert!(decoded.flags & 0x0080 != 0, "RA flag");
    assert_eq!(decoded.flags & 0x0400 != 0, expected_aa, "AA flag");
    assert_eq!(decoded.flags & 0x000f, u16::from(expected_rcode), "rcode");
    assert_eq!(decoded.questions.len(), 1);
    assert_eq!(decoded.questions[0].qname, qname.to_ascii_lowercase());
    match expected_answers {
        Some(expected) => {
            assert_eq!(decoded.answers.len(), expected.len());
            for (answer, expected_answer) in decoded.answers.iter().zip(expected) {
                assert!(
                    answer_matches(answer, expected_answer),
                    "answer mismatch: decoded={answer:?} expected={expected_answer}"
                );
            }
        }
        None => assert!(decoded.answers.is_empty()),
    }
}

fn assert_local_matches_golden(
    decoded: &ParsedResponse,
    query_id: u16,
    qname: &str,
    expected_response: &Value,
) {
    let answers = expected_response["answers"].as_array().unwrap();
    assert_local_response(
        decoded,
        query_id,
        qname,
        expected_response["rcode"].as_u64().unwrap() as u8,
        expected_response["flags"]["aa"].as_bool().unwrap(),
        Some(answers.as_slice()),
    );
    assert_eq!(
        decoded.flags & 0x0100 != 0,
        expected_response["flags"]["rd"].as_bool().unwrap(),
        "RD flag"
    );
}

fn assert_forward_target(
    snapshot: &DnsPolicySnapshot,
    decision: Decision,
    expected_group: UpstreamGroup,
    expected_hits: &[Value],
    name_to_addr: &HashMap<String, SocketAddr>,
) {
    let Decision::Forward(group) = decision else {
        panic!("expected Forward decision, got {decision:?}");
    };
    assert_eq!(group, expected_group, "upstream group");
    let mut actual: Vec<SocketAddr> = snapshot.upstreams_for(group).to_vec();
    actual.sort();
    let mut expected: Vec<SocketAddr> = expected_hits
        .iter()
        .map(|hit| *name_to_addr.get(hit.as_str().unwrap()).unwrap())
        .collect();
    expected.sort();
    assert_eq!(actual, expected, "upstream target addresses");
}

#[test]
fn golden_policy_vectors_match_phase2a_forwarder() {
    let doc = fixture();
    assert_eq!(doc["schemaVersion"], 1);

    let mut documented: HashMap<String, String> = HashMap::new();
    let mut documented_names = HashSet::new();
    for difference in doc["documentedDifferences"].as_array().unwrap() {
        let diff_name = difference["name"].as_str().unwrap().to_string();
        documented_names.insert(diff_name.clone());
        for query_key in difference["affectedQueries"].as_array().unwrap() {
            let query_key = query_key.as_str().unwrap().to_string();
            let previous = documented.insert(query_key, diff_name.clone());
            assert_eq!(previous, None, "duplicate documented difference query");
        }
    }
    assert!(documented_names.contains("unmatched-name-rcode"));
    assert!(documented_names.contains("sslip-io-any-forwarded"));
    assert!(documented_names.contains("sslip-io-whitelisted-subdomain-forwarded"));
    assert!(documented_names.contains("upstream-race-all-fail-timeout"));

    let cases = doc["cases"].as_array().unwrap();
    assert!(cases.len() >= 15);
    let mut seen_diff_names = HashSet::new();
    let mut query_id = 0x5000u16;

    for case in cases {
        let case_name = case["name"].as_str().unwrap();
        let mode_name = case["mode"].as_str().unwrap();
        let policy_value = case["policy"].clone();
        let mut config: DnsPolicyConfig = serde_json::from_value(policy_value).unwrap();
        let upstreams = &case["upstreams"];
        let behaviors = upstreams["behaviors"].as_object().unwrap();
        let mut name_to_addr = HashMap::new();
        for (index, name) in behaviors.keys().enumerate() {
            name_to_addr.insert(
                name.clone(),
                SocketAddr::from(([127, 0, 0, 1], 10_000 + index as u16)),
            );
        }
        let map_names = |value: &Value| -> Vec<SocketAddr> {
            value
                .as_array()
                .unwrap()
                .iter()
                .map(|name| *name_to_addr.get(name.as_str().unwrap()).unwrap())
                .collect()
        };
        config.primary_upstreams = map_names(&upstreams["primary"]);
        config.portal_upstreams = map_names(&upstreams["portal"]);
        config.portal_marker_upstream = upstreams["portalMarkerUpstream"]
            .as_str()
            .and_then(|name| name_to_addr.get(name).copied());

        let snapshot = DnsPolicySnapshot::from_config(&config);
        assert_eq!(snapshot.mode().as_str(), mode_name, "case {case_name} mode");
        let parsed_mode = mode_name.parse::<PolicyMode>().unwrap();
        assert_eq!(snapshot.mode(), parsed_mode, "case {case_name} parsed mode");

        for query in case["queries"].as_array().unwrap() {
            let query_name = query["name"].as_str().unwrap();
            let key = format!("{case_name}/{query_name}");
            let qname = query["qname"].as_str().unwrap();
            let qtype = qtype_value(query["qtype"].as_str().unwrap());
            let decision = snapshot.decide(qname, qtype);
            let wire_query = build_query(query_id, qname, qtype);
            let parsed_query = parse_dns_query(&wire_query).unwrap();
            let expected_hits = query["upstreamHits"].as_array().unwrap();
            let difference = documented.get(&key).map(String::as_str);

            match difference {
                Some("unmatched-name-rcode") => {
                    seen_diff_names.insert("unmatched-name-rcode".to_string());
                    assert_eq!(decision, Decision::NxDomain, "{key} must be locally denied");
                    let response = build_local_response(
                        &wire_query,
                        &parsed_query,
                        RCODE_NXDOMAIN,
                        None,
                        true,
                    );
                    let decoded = parse_dns_response(&response).unwrap();
                    assert_local_response(
                        &decoded,
                        query_id,
                        qname,
                        RCODE_NXDOMAIN,
                        true,
                        Some(&[]),
                    );
                }
                Some("sslip-io-any-forwarded")
                | Some("sslip-io-whitelisted-subdomain-forwarded") => {
                    seen_diff_names.insert(difference.unwrap().to_string());
                    let ip = extract_ipv4(qname)
                        .unwrap_or_else(|| panic!("{key} should encode an IPv4 address"));
                    assert_eq!(decision, Decision::SynthesizeA(ip), "{key}");
                    let response = build_local_response(
                        &wire_query,
                        &parsed_query,
                        0,
                        Some(ip.octets()),
                        true,
                    );
                    let decoded = parse_dns_response(&response).unwrap();
                    let expected_answer = serde_json::json!({
                        "type": "A",
                        "ttl": SYNTHETIC_A_TTL,
                        "address": ip.to_string()
                    });
                    assert_local_response(
                        &decoded,
                        query_id,
                        qname,
                        0,
                        true,
                        Some(&[expected_answer]),
                    );
                }
                Some("upstream-race-all-fail-timeout") => {
                    seen_diff_names.insert("upstream-race-all-fail-timeout".to_string());
                    assert_eq!(query["timedOut"].as_bool(), Some(true));
                    assert_forward_target(
                        &snapshot,
                        decision,
                        UpstreamGroup::Primary,
                        expected_hits,
                        &name_to_addr,
                    );
                    let response = build_local_response(
                        &wire_query,
                        &parsed_query,
                        RCODE_SERVFAIL,
                        None,
                        false,
                    );
                    let decoded = parse_dns_response(&response).unwrap();
                    assert_local_response(
                        &decoded,
                        query_id,
                        qname,
                        RCODE_SERVFAIL,
                        false,
                        Some(&[]),
                    );
                }
                Some(other) => panic!("unknown documented difference {other}"),
                None => {
                    if expected_hits.is_empty() {
                        let expected_response = &query["response"];
                        assert!(
                            !expected_response.is_null(),
                            "{key} local query should have a response"
                        );
                        assert!(
                            !matches!(decision, Decision::Forward(_)),
                            "{key} expected local decision, got {decision:?}"
                        );
                        let response = match &decision {
                            Decision::NxDomain => build_local_response(
                                &wire_query,
                                &parsed_query,
                                RCODE_NXDOMAIN,
                                None,
                                true,
                            ),
                            Decision::NoData => {
                                build_local_response(&wire_query, &parsed_query, 0, None, true)
                            }
                            Decision::SynthesizeA(ip) => build_local_response(
                                &wire_query,
                                &parsed_query,
                                0,
                                Some(ip.octets()),
                                true,
                            ),
                            Decision::Forward(_) => unreachable!(),
                        };
                        let decoded = parse_dns_response(&response).unwrap();
                        assert_local_matches_golden(&decoded, query_id, qname, expected_response);
                    } else {
                        let expected_group = if mode_name == "CaptivePortalLimited" {
                            UpstreamGroup::Marker
                        } else if matches!(snapshot.mode(), PolicyMode::FailOpen) {
                            UpstreamGroup::Open
                        } else if expected_hits
                            .iter()
                            .all(|hit| upstreams["portal"].as_array().unwrap().contains(hit))
                            && !upstreams["portal"].as_array().unwrap().is_empty()
                            && upstreams["primary"]
                                .as_array()
                                .unwrap()
                                .iter()
                                .all(|hit| !expected_hits.contains(hit))
                        {
                            UpstreamGroup::Portal
                        } else {
                            UpstreamGroup::Primary
                        };
                        assert_forward_target(
                            &snapshot,
                            decision,
                            expected_group,
                            expected_hits,
                            &name_to_addr,
                        );
                    }
                }
            }
            query_id = query_id.wrapping_add(1);
        }
    }

    assert_eq!(seen_diff_names, documented_names);
}
