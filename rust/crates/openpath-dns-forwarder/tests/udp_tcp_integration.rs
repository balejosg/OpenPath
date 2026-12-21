#![allow(clippy::unwrap_used, clippy::expect_used)]

use arc_swap::ArcSwap;
use openpath_dns_forwarder::policy::{
    DnsFailureMode, DnsPolicyConfig, DnsPolicySnapshot, PortalMarkerMode,
};
use openpath_dns_forwarder::server::{handle_query, DnsServer};
use openpath_dns_forwarder::wire::{
    parse_dns_query, parse_dns_response, RCODE_FORMERR, RCODE_NXDOMAIN, RCODE_SERVFAIL,
};
use std::io::ErrorKind;
use std::net::{Ipv6Addr, SocketAddr};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream, UdpSocket};
use tokio::time::timeout;

#[derive(Clone)]
struct MockBehavior {
    kind: MockKind,
    delay: Duration,
    truncate_udp: bool,
}

#[derive(Clone, Copy)]
enum MockKind {
    Answer,
    NxDomain,
    ServFail,
    Refused,
    Silent,
}

impl MockBehavior {
    fn answer() -> Self {
        Self {
            kind: MockKind::Answer,
            delay: Duration::ZERO,
            truncate_udp: false,
        }
    }

    fn answer_delayed(delay: Duration) -> Self {
        Self {
            delay,
            ..Self::answer()
        }
    }

    fn kind(kind: MockKind) -> Self {
        Self {
            kind,
            delay: Duration::ZERO,
            truncate_udp: false,
        }
    }

    fn truncated_udp() -> Self {
        Self {
            truncate_udp: true,
            ..Self::answer()
        }
    }
}

struct MockUpstream {
    addr: SocketAddr,
    udp_hits: Arc<AtomicUsize>,
    tcp_hits: Arc<AtomicUsize>,
    received: Arc<Mutex<Vec<Vec<u8>>>>,
}

fn build_mock_response(query: &[u8], behavior: &MockBehavior, truncated: bool) -> Option<Vec<u8>> {
    if matches!(behavior.kind, MockKind::Silent) {
        return None;
    }
    let parsed = parse_dns_query(query).ok()?;
    let rcode = match behavior.kind {
        MockKind::Answer => 0u16,
        MockKind::NxDomain => 3u16,
        MockKind::ServFail => 2u16,
        MockKind::Refused => 5u16,
        MockKind::Silent => return None,
    };
    let answer_type = match parsed.qtype {
        1 | 255 => 1u16,
        28 => 28u16,
        65 => 65u16,
        _ => 1u16,
    };
    let mut flags = 0x8000u16 | 0x0080u16 | (parsed.flags & 0x0100) | rcode;
    if truncated {
        flags |= 0x0200;
    }
    let mut out = Vec::new();
    out.extend_from_slice(&parsed.id.to_be_bytes());
    out.extend_from_slice(&flags.to_be_bytes());
    out.extend_from_slice(&1u16.to_be_bytes());
    let answer_count: u16 = if !truncated && matches!(behavior.kind, MockKind::Answer) {
        1
    } else {
        0
    };
    out.extend_from_slice(&answer_count.to_be_bytes());
    out.extend_from_slice(&0u16.to_be_bytes());
    out.extend_from_slice(&0u16.to_be_bytes());
    out.extend_from_slice(&query[12..parsed.question_end]);
    if answer_count == 1 {
        let rdata: Vec<u8> = match answer_type {
            1 => vec![203, 0, 113, 99],
            28 => Ipv6Addr::new(0x2001, 0x0db8, 0, 0, 0, 0, 0, 99)
                .octets()
                .to_vec(),
            65 => vec![0x00, 0x01, 0x00],
            _ => vec![203, 0, 113, 99],
        };
        out.extend_from_slice(&[0xC0, 0x0C]);
        out.extend_from_slice(&answer_type.to_be_bytes());
        out.extend_from_slice(&1u16.to_be_bytes());
        out.extend_from_slice(&300u32.to_be_bytes());
        out.extend_from_slice(&(rdata.len() as u16).to_be_bytes());
        out.extend_from_slice(&rdata);
    }
    Some(out)
}

/// Attempts to find an ephemeral port that is free for both TCP and UDP. The
/// kernel picks the TCP port only, so another socket may already own the same
/// UDP port number.
const PORT_PAIR_ATTEMPTS: usize = 50;

async fn bind_port_pair() -> (TcpListener, UdpSocket) {
    for _ in 0..PORT_PAIR_ATTEMPTS {
        let tcp = TcpListener::bind(("127.0.0.1", 0)).await.unwrap();
        let port = tcp.local_addr().unwrap().port();
        match UdpSocket::bind(("127.0.0.1", port)).await {
            Ok(udp) => return (tcp, udp),
            Err(error) if error.kind() == ErrorKind::AddrInUse => continue,
            Err(error) => panic!("mock UDP bind failed: {error}"),
        }
    }
    panic!("no port free for both TCP and UDP after {PORT_PAIR_ATTEMPTS} attempts");
}

async fn bind_server(slot: &Arc<ArcSwap<DnsPolicySnapshot>>) -> DnsServer {
    for _ in 0..PORT_PAIR_ATTEMPTS {
        match DnsServer::bind("127.0.0.1:0".parse().unwrap(), slot.clone()).await {
            Ok(server) => return server,
            Err(error) if error.kind() == ErrorKind::AddrInUse => continue,
            Err(error) => panic!("DNS server bind failed: {error}"),
        }
    }
    panic!("no port free for both TCP and UDP after {PORT_PAIR_ATTEMPTS} attempts");
}

async fn start_mock(behavior: MockBehavior) -> MockUpstream {
    let (tcp, udp) = bind_port_pair().await;
    let udp = Arc::new(udp);
    let addr = udp.local_addr().unwrap();
    let udp_hits = Arc::new(AtomicUsize::new(0));
    let tcp_hits = Arc::new(AtomicUsize::new(0));
    let received = Arc::new(Mutex::new(Vec::new()));

    {
        let behavior = behavior.clone();
        let udp_hits = udp_hits.clone();
        let received = received.clone();
        let udp = udp.clone();
        tokio::spawn(async move {
            let mut buffer = vec![0u8; 65_535];
            loop {
                let Ok((len, peer)) = udp.recv_from(&mut buffer).await else {
                    break;
                };
                let query = buffer[..len].to_vec();
                udp_hits.fetch_add(1, Ordering::SeqCst);
                received.lock().unwrap().push(query.clone());
                let behavior = behavior.clone();
                let udp = udp.clone();
                tokio::spawn(async move {
                    if !behavior.delay.is_zero() {
                        tokio::time::sleep(behavior.delay).await;
                    }
                    let truncated = behavior.truncate_udp;
                    if let Some(response) = build_mock_response(&query, &behavior, truncated) {
                        let _ = udp.send_to(&response, peer).await;
                    }
                });
            }
        });
    }

    {
        let behavior = behavior.clone();
        let tcp_hits = tcp_hits.clone();
        let received = received.clone();
        tokio::spawn(async move {
            loop {
                let Ok((mut stream, _)) = tcp.accept().await else {
                    break;
                };
                let behavior = behavior.clone();
                let tcp_hits = tcp_hits.clone();
                let received = received.clone();
                tokio::spawn(async move {
                    let mut length_bytes = [0u8; 2];
                    if timeout(Duration::from_secs(2), stream.read_exact(&mut length_bytes))
                        .await
                        .ok()
                        .and_then(Result::ok)
                        .is_none()
                    {
                        return;
                    }
                    let query_len = usize::from(u16::from_be_bytes(length_bytes));
                    let mut query = vec![0u8; query_len];
                    if timeout(Duration::from_secs(2), stream.read_exact(&mut query))
                        .await
                        .ok()
                        .and_then(Result::ok)
                        .is_none()
                    {
                        return;
                    }
                    tcp_hits.fetch_add(1, Ordering::SeqCst);
                    received.lock().unwrap().push(query.clone());
                    if !behavior.delay.is_zero() {
                        tokio::time::sleep(behavior.delay).await;
                    }
                    if let Some(response) = build_mock_response(&query, &behavior, false) {
                        let Ok(length) = u16::try_from(response.len()) else {
                            return;
                        };
                        let mut frame = Vec::with_capacity(2 + response.len());
                        frame.extend_from_slice(&length.to_be_bytes());
                        frame.extend_from_slice(&response);
                        let _ = timeout(Duration::from_secs(2), stream.write_all(&frame)).await;
                    }
                });
            }
        });
    }

    MockUpstream {
        addr,
        udp_hits,
        tcp_hits,
        received,
    }
}

async fn start_server(config: DnsPolicyConfig) -> (SocketAddr, Arc<ArcSwap<DnsPolicySnapshot>>) {
    let snapshot = DnsPolicySnapshot::from_config(&config);
    let slot = Arc::new(ArcSwap::from_pointee(snapshot));
    let server = bind_server(&slot).await;
    let addr = server.local_addr().unwrap();
    drop(server.spawn());
    (addr, slot)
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

async fn udp_roundtrip(server: SocketAddr, query: &[u8], wait: Duration) -> Option<Vec<u8>> {
    let socket = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    socket.send_to(query, server).await.unwrap();
    let mut buffer = vec![0u8; 65_535];
    match timeout(wait, socket.recv_from(&mut buffer)).await {
        Ok(Ok((len, _))) => Some(buffer[..len].to_vec()),
        _ => None,
    }
}

async fn tcp_roundtrip(server: SocketAddr, query: &[u8]) -> Vec<u8> {
    let mut stream = TcpStream::connect(server).await.unwrap();
    let length = u16::try_from(query.len()).unwrap();
    let mut frame = Vec::with_capacity(2 + query.len());
    frame.extend_from_slice(&length.to_be_bytes());
    frame.extend_from_slice(query);
    stream.write_all(&frame).await.unwrap();
    let mut length_bytes = [0u8; 2];
    timeout(Duration::from_secs(3), stream.read_exact(&mut length_bytes))
        .await
        .unwrap()
        .unwrap();
    let response_len = usize::from(u16::from_be_bytes(length_bytes));
    let mut response = vec![0u8; response_len];
    timeout(Duration::from_secs(3), stream.read_exact(&mut response))
        .await
        .unwrap()
        .unwrap();
    response
}

fn base_config(primary: &[SocketAddr], portal: &[SocketAddr]) -> DnsPolicyConfig {
    DnsPolicyConfig {
        whitelisted_domains: vec!["allowed.example.test".to_string()],
        primary_upstreams: primary.to_vec(),
        portal_upstreams: portal.to_vec(),
        ..DnsPolicyConfig::default()
    }
}

#[tokio::test]
async fn forwards_a_aaaa_https_and_edns0_passthrough() {
    let mock = start_mock(MockBehavior::answer()).await;
    let (server, _slot) = start_server(base_config(&[mock.addr], &[])).await;

    for (index, qtype) in [1u16, 28, 65].into_iter().enumerate() {
        let query = build_query(0x6000 + index as u16, "allowed.example.test", qtype);
        let response = udp_roundtrip(server, &query, Duration::from_secs(2))
            .await
            .unwrap();
        let decoded = parse_dns_response(&response).unwrap();
        assert_eq!(decoded.questions[0].qtype, qtype);
        assert_eq!(decoded.answers.len(), 1);
        assert_eq!(decoded.answers[0].rtype, qtype);
        assert_eq!(
            mock.received.lock().unwrap()[index],
            query,
            "upstream must receive query bytes intact"
        );
    }

    // EDNS0 OPT record passthrough.
    let mut edns_query = build_query(0x6100, "allowed.example.test", 1);
    edns_query[10..12].copy_from_slice(&1u16.to_be_bytes()); // ARCOUNT=1
    edns_query.extend_from_slice(&[
        0x00, // root name
        0x00, 0x29, // TYPE OPT
        0x10, 0x00, // UDP payload 4096
        0x00, 0x00, 0x00, 0x00, // extended rcode/version/flags
        0x00, 0x00, // RDLEN
    ]);
    let before = mock.received.lock().unwrap().len();
    let response = udp_roundtrip(server, &edns_query, Duration::from_secs(2))
        .await
        .unwrap();
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.answers.len(), 1);
    assert_eq!(mock.received.lock().unwrap()[before], edns_query);

    // TCP client query follows the same upstream passthrough path.
    let query = build_query(0x6200, "allowed.example.test", 1);
    let response = tcp_roundtrip(server, &query).await;
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.answers.len(), 1);
}

#[tokio::test]
async fn truncated_udp_retries_tcp_for_udp_and_tcp_clients() {
    let mock = start_mock(MockBehavior::truncated_udp()).await;
    let (server, _slot) = start_server(base_config(&[mock.addr], &[])).await;

    let query = build_query(0x6300, "allowed.example.test", 1);
    let response = udp_roundtrip(server, &query, Duration::from_secs(2))
        .await
        .unwrap();
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.flags & 0x0200, 0, "client must not get TC=1");
    assert_eq!(decoded.answers.len(), 1);
    assert_eq!(decoded.answers[0].rtype, 1);
    assert!(mock.udp_hits.load(Ordering::SeqCst) >= 1);
    assert!(mock.tcp_hits.load(Ordering::SeqCst) >= 1);

    let query = build_query(0x6301, "allowed.example.test", 1);
    let response = tcp_roundtrip(server, &query).await;
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.answers.len(), 1);
    assert!(mock.tcp_hits.load(Ordering::SeqCst) >= 2);
}

#[tokio::test]
async fn split_dns_routes_portal_domains_only_to_portal_upstreams() {
    let primary = start_mock(MockBehavior::answer()).await;
    let portal = start_mock(MockBehavior::answer()).await;
    let mut config = base_config(&[primary.addr], &[portal.addr]);
    config.captive_portal_domains = vec!["portal.internal.test".to_string()];
    let (server, _slot) = start_server(config).await;

    let query = build_query(0x6400, "portal.internal.test", 1);
    let response = udp_roundtrip(server, &query, Duration::from_secs(2))
        .await
        .unwrap();
    assert_eq!(parse_dns_response(&response).unwrap().answers.len(), 1);
    assert_eq!(portal.udp_hits.load(Ordering::SeqCst), 1);
    assert_eq!(primary.udp_hits.load(Ordering::SeqCst), 0);

    let query = build_query(0x6401, "allowed.example.test", 1);
    let response = udp_roundtrip(server, &query, Duration::from_secs(2))
        .await
        .unwrap();
    assert_eq!(parse_dns_response(&response).unwrap().answers.len(), 1);
    assert_eq!(primary.udp_hits.load(Ordering::SeqCst), 1);
    assert_eq!(portal.udp_hits.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn sslip_synthesis_and_denial_across_modes() {
    let mock = start_mock(MockBehavior::answer()).await;
    let mut config = base_config(&[mock.addr], &[]);
    config.whitelisted_domains = vec![
        "203.0.113.10.sslip.io".to_string(),
        "allowed.example.test".to_string(),
    ];
    let (server, _slot) = start_server(config.clone()).await;

    let query = build_query(0x6500, "203.0.113.10.sslip.io", 1);
    let response = udp_roundtrip(server, &query, Duration::from_secs(2))
        .await
        .unwrap();
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.answers.len(), 1);
    assert_eq!(decoded.answers[0].ttl, 300);
    assert_eq!(decoded.answers[0].rdata, vec![203, 0, 113, 10]);

    let query = build_query(0x6501, "203.0.113.10.sslip.io", 28);
    let response = udp_roundtrip(server, &query, Duration::from_secs(2))
        .await
        .unwrap();
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.flags & 0x000f, 0);
    assert_eq!(decoded.answers.len(), 0);
    assert_ne!(decoded.flags & 0x0400, 0);

    let query = build_query(0x6502, "child.203.0.113.10.sslip.io", 1);
    let response = udp_roundtrip(server, &query, Duration::from_secs(2))
        .await
        .unwrap();
    assert_eq!(parse_dns_response(&response).unwrap().flags & 0x000f, 3);
    assert_eq!(mock.udp_hits.load(Ordering::SeqCst), 0);

    // Unlisted sslip is denied in Protected, CaptivePortalLimited and
    // StaleFailsafe, but forwarded in FailOpen.
    let unlisted = build_query(0x6503, "203.0.113.55.sslip.io", 1);
    for (mode, mutate) in [
        (
            "protected",
            (|_config: &mut DnsPolicyConfig| {}) as fn(&mut DnsPolicyConfig),
        ),
        ("limited", |config: &mut DnsPolicyConfig| {
            config.portal_marker_mode = PortalMarkerMode::Limited;
            config.captive_portal_domains = vec!["portal.internal.test".to_string()];
        }),
        ("stale", |config: &mut DnsPolicyConfig| {
            config.stale_failsafe_active = true;
            config.control_domains = vec!["api.control.test".to_string()];
        }),
    ] {
        let mut mode_config = config.clone();
        mutate(&mut mode_config);
        let (mode_server, _slot) = start_server(mode_config).await;
        let response = udp_roundtrip(mode_server, &unlisted, Duration::from_secs(2))
            .await
            .unwrap();
        assert_eq!(
            parse_dns_response(&response).unwrap().flags & 0x000f,
            RCODE_NXDOMAIN as u16,
            "{mode} should deny unlisted sslip"
        );
    }
    let mut open_config = config.clone();
    open_config.classroom_disabled = true;
    open_config.dns_failure_mode = DnsFailureMode::Open;
    let (open_server, _slot) = start_server(open_config).await;
    let response = udp_roundtrip(open_server, &unlisted, Duration::from_secs(2))
        .await
        .unwrap();
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.flags & 0x000f, 0);
    assert_eq!(decoded.answers.len(), 1);
    assert_eq!(mock.udp_hits.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn upstream_race_rules() {
    let servfail = start_mock(MockBehavior::kind(MockKind::ServFail)).await;
    let slow_answer = start_mock(MockBehavior::answer_delayed(Duration::from_millis(250))).await;
    let (server, _slot) = start_server(base_config(&[servfail.addr, slow_answer.addr], &[])).await;
    let query = build_query(0x6600, "allowed.example.test", 1);
    let response = udp_roundtrip(server, &query, Duration::from_secs(2))
        .await
        .unwrap();
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.flags & 0x000f, 0);
    assert_eq!(decoded.answers.len(), 1);
    assert_eq!(servfail.udp_hits.load(Ordering::SeqCst), 1);
    assert_eq!(slow_answer.udp_hits.load(Ordering::SeqCst), 1);

    let refused = start_mock(MockBehavior::kind(MockKind::Refused)).await;
    let mut nxdomain_behavior = MockBehavior::kind(MockKind::NxDomain);
    nxdomain_behavior.delay = Duration::from_millis(50);
    let nxdomain = start_mock(nxdomain_behavior).await;
    let (server, _slot) = start_server(base_config(&[refused.addr, nxdomain.addr], &[])).await;
    let response = udp_roundtrip(server, &query, Duration::from_secs(2))
        .await
        .unwrap();
    assert_eq!(parse_dns_response(&response).unwrap().flags & 0x000f, 3);
    assert_eq!(refused.udp_hits.load(Ordering::SeqCst), 1);
    assert_eq!(nxdomain.udp_hits.load(Ordering::SeqCst), 1);

    let servfail = start_mock(MockBehavior::kind(MockKind::ServFail)).await;
    let mut refused_behavior = MockBehavior::kind(MockKind::Refused);
    refused_behavior.delay = Duration::from_millis(50);
    let refused = start_mock(refused_behavior).await;
    let (server, _slot) = start_server(base_config(&[servfail.addr, refused.addr], &[])).await;
    let started = Instant::now();
    let response = udp_roundtrip(server, &query, Duration::from_secs(2))
        .await
        .unwrap();
    assert!(started.elapsed() < Duration::from_secs(1));
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.flags & 0x000f, RCODE_SERVFAIL as u16);
    assert_eq!(servfail.udp_hits.load(Ordering::SeqCst), 1);
    assert_eq!(refused.udp_hits.load(Ordering::SeqCst), 1);

    let silent = start_mock(MockBehavior::kind(MockKind::Silent)).await;
    let answer = start_mock(MockBehavior::answer_delayed(Duration::from_millis(100))).await;
    let (server, _slot) = start_server(base_config(&[silent.addr, answer.addr], &[])).await;
    let started = Instant::now();
    let response = udp_roundtrip(server, &query, Duration::from_secs(2))
        .await
        .unwrap();
    assert!(started.elapsed() < Duration::from_secs(1));
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.answers.len(), 1);
    assert_eq!(silent.udp_hits.load(Ordering::SeqCst), 1);
    assert_eq!(answer.udp_hits.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn all_silent_upstreams_return_servfail_after_deadline() {
    let silent = start_mock(MockBehavior::kind(MockKind::Silent)).await;
    let (server, _slot) = start_server(base_config(&[silent.addr], &[])).await;
    let query = build_query(0x6700, "allowed.example.test", 1);
    let started = Instant::now();
    let response = udp_roundtrip(server, &query, Duration::from_secs(3))
        .await
        .unwrap();
    assert!(started.elapsed() >= Duration::from_millis(1800));
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.flags & 0x000f, RCODE_SERVFAIL as u16);
}

#[tokio::test]
async fn malformed_queries_are_dropped_or_formerr() {
    let mock = start_mock(MockBehavior::answer()).await;
    let config = base_config(&[mock.addr], &[]);
    let snapshot = DnsPolicySnapshot::from_config(&config);

    assert!(handle_query(&[0u8; 5], false, &snapshot).await.is_none());

    let mut bad = build_query(0x6800, "allowed.example.test", 1);
    bad[2] |= 0x80;
    let response = handle_query(&bad, false, &snapshot).await.unwrap();
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.id, 0x6800);
    assert_eq!(decoded.flags & 0x000f, RCODE_FORMERR as u16);
    assert_eq!(mock.udp_hits.load(Ordering::SeqCst), 0);
}
