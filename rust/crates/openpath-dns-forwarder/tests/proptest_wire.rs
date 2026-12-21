#![allow(clippy::unwrap_used, clippy::expect_used)]

use openpath_dns_forwarder::wire::{
    build_local_response, parse_dns_query, parse_dns_response, validate_upstream_reply,
    RCODE_NOERROR, RCODE_NXDOMAIN,
};
use proptest::prelude::*;

fn build_query(id: u16, labels: &[String], qtype: u16, flags: u16) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(&id.to_be_bytes());
    out.extend_from_slice(&(flags & 0x7fff).to_be_bytes());
    out.extend_from_slice(&1u16.to_be_bytes());
    out.extend_from_slice(&[0u8; 6]);
    for label in labels {
        out.push(label.len() as u8);
        out.extend_from_slice(label.as_bytes());
    }
    out.push(0);
    out.extend_from_slice(&qtype.to_be_bytes());
    out.extend_from_slice(&1u16.to_be_bytes());
    out
}

fn valid_query() -> Vec<u8> {
    build_query(
        0x5001,
        &[
            "allowed".to_string(),
            "example".to_string(),
            "test".to_string(),
        ],
        1,
        0x0100,
    )
}

fn valid_reply(query: &[u8]) -> Vec<u8> {
    let parsed = parse_dns_query(query).unwrap();
    build_local_response(
        query,
        &parsed,
        RCODE_NOERROR,
        Some([203, 0, 113, 10]),
        false,
    )
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(2000))]

    #[test]
    fn arbitrary_packets_never_panic_or_loop(packet in prop::collection::vec(any::<u8>(), 0..=8192)) {
        let _ = parse_dns_query(&packet);
        let query = valid_query();
        let reply = valid_reply(&query);
        let _ = validate_upstream_reply(&query, &packet);
        let _ = validate_upstream_reply(&packet, &reply);
    }

    #[test]
    fn valid_queries_preserve_txid_flags_and_question(
        id in any::<u16>(),
        labels in prop::collection::vec("[a-z][a-z0-9]{0,10}", 1..=4),
        qtype in prop_oneof![
            Just(1u16),
            Just(28u16),
            Just(65u16),
            Just(255u16),
            any::<u16>(),
        ],
        flags in 0u16..=0x7fff,
    ) {
        let query = build_query(id, &labels, qtype, flags);
        let parsed = parse_dns_query(&query).unwrap();
        prop_assert_eq!(parsed.id, id);
        prop_assert_eq!(parsed.qtype, qtype);
        let expected_name = labels.join(".");
        prop_assert_eq!(&parsed.qname, &expected_name);
        let question_bytes = &query[12..parsed.question_end];

        let nxdomain = build_local_response(&query, &parsed, RCODE_NXDOMAIN, None, true);
        prop_assert_eq!(&nxdomain[0..2], &id.to_be_bytes());
        let decoded = parse_dns_response(&nxdomain).unwrap();
        prop_assert_eq!(decoded.id, id);
        let expected_flags = 0x8000u16 | 0x0080 | 0x0400 | (flags & 0x0100) | u16::from(RCODE_NXDOMAIN);
        prop_assert_eq!(decoded.flags, expected_flags);
        prop_assert_eq!(decoded.qdcount, 1);
        prop_assert_eq!(decoded.ancount, 0);
        prop_assert_eq!(decoded.nscount, 0);
        prop_assert_eq!(decoded.arcount, 0);
        prop_assert_eq!(&nxdomain[12..parsed.question_end], question_bytes);
        prop_assert_eq!(decoded.questions.len(), 1);
        prop_assert_eq!(&decoded.questions[0].qname, &expected_name);
        prop_assert_eq!(decoded.questions[0].qtype, qtype);
        prop_assert_eq!(decoded.questions[0].qclass, 1);

        let nodata = build_local_response(&query, &parsed, RCODE_NOERROR, None, true);
        prop_assert_eq!(&nodata[0..2], &id.to_be_bytes());
        let decoded = parse_dns_response(&nodata).unwrap();
        prop_assert_eq!(decoded.id, id);
        let expected_flags = 0x8000u16 | 0x0080 | 0x0400 | (flags & 0x0100) | u16::from(RCODE_NOERROR);
        prop_assert_eq!(decoded.flags, expected_flags);
        prop_assert_eq!(decoded.ancount, 0);
        prop_assert_eq!(decoded.answers.len(), 0);
        prop_assert_eq!(&nodata[12..parsed.question_end], question_bytes);
    }
}
