#![allow(clippy::unwrap_used, clippy::expect_used)]

use openpath_core::ipc_notify::queue_updated_payload;
use openpathd::ipc_protocol::{
    parse_message, LineFramer, PipeMessage, ReloadCooldown, MAX_LINE_BYTES,
};
use proptest::prelude::*;
use std::time::{Duration, Instant};

fn lines(chunks: &[Vec<u8>]) -> Vec<Vec<u8>> {
    let mut framer = LineFramer::default();
    chunks.iter().flat_map(|chunk| framer.push(chunk)).collect()
}

#[test]
fn understands_the_native_host_payloads_and_control_events() {
    let mut framer = LineFramer::default();
    let mut wire = queue_updated_payload("runtime-dependency");
    if !wire.ends_with(b"\n") {
        wire.push(b'\n');
    }
    let line = framer.push(&wire).remove(0);
    assert_eq!(
        parse_message(&line),
        Some(PipeMessage::RuntimeDependencyQueued)
    );
    assert_eq!(
        parse_message(br#"{"event":"queue-updated","kind":"captive-portal-recovery"}"#),
        Some(PipeMessage::CaptivePortalRecoveryQueued)
    );
    assert_eq!(
        parse_message(br#"{"event":"reload-dns"}"#),
        Some(PipeMessage::ReloadDns)
    );
    assert_eq!(
        parse_message(b"{\"event\":\"status-ping\"}\r"),
        Some(PipeMessage::StatusPing)
    );
}

#[test]
fn rejects_unknown_or_malformed_messages() {
    for bad in [
        &b""[..],
        b"{",
        b"[1]",
        b"\"reload-dns\"",
        br#"{"event":"shutdown"}"#,
        br#"{"event":"queue-updated"}"#,
        br#"{"event":"queue-updated","kind":"other"}"#,
        b"\xff\xfe{}",
    ] {
        assert_eq!(parse_message(bad), None, "{bad:?}");
    }
}

#[test]
fn an_oversized_line_is_discarded_and_the_next_one_survives() {
    let mut huge = vec![b'a'; MAX_LINE_BYTES + 1];
    huge.extend_from_slice(b"tail\n{\"event\":\"reload-dns\"}\n");
    assert_eq!(lines(&[huge]), vec![br#"{"event":"reload-dns"}"#.to_vec()]);
}

#[test]
fn a_line_of_exactly_the_quota_is_kept() {
    let mut wire = vec![b'a'; MAX_LINE_BYTES];
    wire.push(b'\n');
    assert_eq!(lines(&[wire])[0].len(), MAX_LINE_BYTES);
}

#[test]
fn reload_cooldown_spaces_pipe_reloads_by_100ms() {
    let start = Instant::now();
    let mut cooldown = ReloadCooldown::default();
    assert_eq!(cooldown.delay(start), Duration::ZERO);
    cooldown.mark(start);
    assert_eq!(
        cooldown.delay(start + Duration::from_millis(30)),
        Duration::from_millis(70)
    );
    assert_eq!(
        cooldown.delay(start + Duration::from_millis(100)),
        Duration::ZERO
    );
}

proptest! {
    #![proptest_config(ProptestConfig::with_cases(512))]

    #[test]
    fn arbitrary_streams_never_panic_and_retain_bounded_memory(
        chunks in prop::collection::vec(prop::collection::vec(any::<u8>(), 0..2048), 0..40),
        flood in 0usize..65_536,
    ) {
        let mut framer = LineFramer::default();
        for chunk in chunks.iter().cloned().chain([vec![b'x'; flood]]) {
            for line in framer.push(&chunk) {
                prop_assert!(line.len() <= MAX_LINE_BYTES);
                let _ = parse_message(&line);
            }
            prop_assert!(framer.retained_capacity() <= 8 * 1024);
        }
    }

    #[test]
    fn chunking_does_not_change_the_lines(
        stream in prop::collection::vec(prop_oneof![Just(b'\n'), Just(b'{'), any::<u8>()], 0..12_000),
        size in 1usize..700,
    ) {
        let chunked: Vec<Vec<u8>> = stream.chunks(size).map(<[u8]>::to_vec).collect();
        prop_assert_eq!(lines(&chunked), lines(&[stream]));
    }

    #[test]
    fn deeply_nested_json_is_rejected_without_overflow(depth in 1usize..2000) {
        let text = format!("{{\"event\":{}{}}}", "[".repeat(depth), "]".repeat(depth));
        prop_assert_eq!(parse_message(text.as_bytes()), None);
    }
}
