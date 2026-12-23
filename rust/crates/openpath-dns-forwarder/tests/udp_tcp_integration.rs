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
use tokio::net::{TcpListener, TcpSocket, TcpStream, UdpSocket};
use tokio::time::timeout;

#[derive(Clone)]
struct MockBehavior {
    kind: MockKind,
    delay: Duration,
    truncate_udp: bool,
    truncate_tcp: bool,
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
            truncate_tcp: false,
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
            truncate_tcp: false,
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
    DnsServer::bind("127.0.0.1:0".parse().unwrap(), slot.clone())
        .await
        .unwrap()
}

/// The health check before an engine switch listens on a free port, next to every UDP
/// socket of the machine.
#[tokio::test]
async fn a_free_port_is_found_when_its_udp_twin_is_taken() {
    let mut taken = Vec::new();
    for _ in 0..700 {
        taken.push(std::net::UdpSocket::bind("127.0.0.1:0").unwrap());
    }
    let slot = Arc::new(ArcSwap::from_pointee(DnsPolicySnapshot::from_config(
        &base_config(&[], &[]),
    )));
    for _ in 0..300 {
        let server = DnsServer::bind("127.0.0.1:0".parse().unwrap(), slot.clone())
            .await
            .unwrap();
        assert_eq!(
            server.udp_local_addr().unwrap(),
            server.tcp_local_addr().unwrap()
        );
    }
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
                    if let Some(response) =
                        build_mock_response(&query, &behavior, behavior.truncate_tcp)
                    {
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
async fn truncated_udp_is_relayed_to_udp_clients_and_retried_over_tcp_for_tcp_clients() {
    let behavior = MockBehavior::truncated_udp();
    let mock = start_mock(behavior.clone()).await;
    let (server, _slot) = start_server(base_config(&[mock.addr], &[])).await;

    let query = build_query(0x6300, "allowed.example.test", 1);
    let response = udp_roundtrip(server, &query, Duration::from_secs(2))
        .await
        .unwrap();
    assert_eq!(
        response,
        build_mock_response(&query, &behavior, true).unwrap(),
        "UDP client must get the truncated reply byte for byte"
    );
    assert_eq!(mock.tcp_hits.load(Ordering::SeqCst), 0);

    let query = build_query(0x6301, "allowed.example.test", 1);
    let response = tcp_roundtrip(server, &query).await;
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.flags & 0x0200, 0, "TCP client must not get TC=1");
    assert_eq!(decoded.answers.len(), 1);
    assert_eq!(mock.tcp_hits.load(Ordering::SeqCst), 1);
}

/// UDP upstream that truncates every answer and refuses TCP. The TCP socket is
/// bound but never listens, so no other test can take the port meanwhile.
async fn start_truncating_udp_only_upstream() -> (SocketAddr, TcpSocket) {
    for _ in 0..PORT_PAIR_ATTEMPTS {
        let tcp = TcpSocket::new_v4().unwrap();
        tcp.bind("127.0.0.1:0".parse().unwrap()).unwrap();
        let port = tcp.local_addr().unwrap().port();
        if let Ok(udp) = UdpSocket::bind(("127.0.0.1", port)).await {
            let addr = udp.local_addr().unwrap();
            serve_udp(udp, |query| {
                vec![build_mock_response(query, &MockBehavior::answer(), true).unwrap()]
            });
            return (addr, tcp);
        }
    }
    panic!("no port free for both TCP and UDP after {PORT_PAIR_ATTEMPTS} attempts");
}

/// Answers each query with the given datagrams, 20 ms apart.
fn serve_udp(socket: UdpSocket, replies: fn(&[u8]) -> Vec<Vec<u8>>) {
    tokio::spawn(async move {
        let mut buffer = vec![0u8; 65_535];
        while let Ok((len, peer)) = socket.recv_from(&mut buffer).await {
            for reply in replies(&buffer[..len]) {
                let _ = socket.send_to(&reply, peer).await;
                tokio::time::sleep(Duration::from_millis(20)).await;
            }
        }
    });
}

async fn start_scripted_upstream(replies: fn(&[u8]) -> Vec<Vec<u8>>) -> SocketAddr {
    let udp = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let addr = udp.local_addr().unwrap();
    serve_udp(udp, replies);
    addr
}

#[tokio::test]
async fn truncated_reply_survives_upstream_refusing_tcp() {
    let (upstream, _tcp) = start_truncating_udp_only_upstream().await;
    let (server, _slot) = start_server(base_config(&[upstream], &[])).await;
    let query = build_query(0x6310, "allowed.example.test", 1);
    let response = udp_roundtrip(server, &query, Duration::from_secs(2))
        .await
        .unwrap();
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.flags & 0x000f, 0);
    assert_ne!(decoded.flags & 0x0200, 0);
}

#[tokio::test]
async fn failed_tcp_retry_lets_another_upstream_win_for_tcp_clients() {
    let (broken, _tcp) = start_truncating_udp_only_upstream().await;
    let healthy = start_mock(MockBehavior::answer_delayed(Duration::from_millis(200))).await;
    let (server, _slot) = start_server(base_config(&[broken, healthy.addr], &[])).await;
    let query = build_query(0x6320, "allowed.example.test", 1);
    let decoded = parse_dns_response(&tcp_roundtrip(server, &query).await).unwrap();
    assert_eq!(decoded.flags & 0x020f, 0);
    assert_eq!(decoded.answers.len(), 1);
}

#[tokio::test]
async fn tcp_client_never_gets_a_truncated_reply() {
    let mock = start_mock(MockBehavior {
        truncate_tcp: true,
        ..MockBehavior::truncated_udp()
    })
    .await;
    let (server, _slot) = start_server(base_config(&[mock.addr], &[])).await;
    let query = build_query(0x6330, "allowed.example.test", 1);
    let decoded = parse_dns_response(&tcp_roundtrip(server, &query).await).unwrap();
    assert_eq!(decoded.flags & 0x0200, 0);
    assert_eq!(decoded.flags & 0x000f, RCODE_SERVFAIL as u16);
}

#[tokio::test]
async fn invalid_datagrams_are_ignored_until_the_valid_reply_arrives() {
    let upstream = start_scripted_upstream(|query| {
        let good = build_mock_response(query, &MockBehavior::answer(), false).unwrap();
        let mut wrong_id = good.clone();
        wrong_id[0] ^= 0xFF;
        let mut wrong_question = good.clone();
        wrong_question[13] = b'z';
        let mut not_a_response = good.clone();
        not_a_response[2] &= 0x7F;
        // Header-only error with a foreign TXID must not end the attempt.
        let mut foreign_error = wrong_id[..12].to_vec();
        foreign_error[3] = 0x85;
        foreign_error[4..12].fill(0);
        vec![
            vec![0u8; 3],
            wrong_id,
            wrong_question,
            not_a_response,
            foreign_error,
            good,
        ]
    })
    .await;
    let (server, _slot) = start_server(base_config(&[upstream], &[])).await;
    let query = build_query(0x6340, "allowed.example.test", 1);
    let response = udp_roundtrip(server, &query, Duration::from_secs(3))
        .await
        .unwrap();
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.flags & 0x000f, 0);
    assert_eq!(decoded.answers.len(), 1);
}

#[tokio::test]
async fn error_reply_without_question_fails_the_upstream_at_once() {
    let upstream = start_scripted_upstream(|query| {
        let mut refused = query[..12].to_vec();
        refused[2] = 0x81;
        refused[3] = 0x85;
        refused[4..12].fill(0);
        vec![refused]
    })
    .await;
    let (server, _slot) = start_server(base_config(&[upstream], &[])).await;
    let query = build_query(0x6350, "allowed.example.test", 1);
    let started = Instant::now();
    let response = udp_roundtrip(server, &query, Duration::from_secs(3))
        .await
        .unwrap();
    assert!(started.elapsed() < Duration::from_secs(1));
    assert_eq!(
        parse_dns_response(&response).unwrap().flags & 0x000f,
        RCODE_SERVFAIL as u16
    );
}

#[tokio::test]
async fn servfail_echoes_the_question() {
    let servfail = start_mock(MockBehavior::kind(MockKind::ServFail)).await;
    let (server, _slot) = start_server(base_config(&[servfail.addr], &[])).await;
    let query = build_query(0x6360, "allowed.example.test", 1);
    let response = udp_roundtrip(server, &query, Duration::from_secs(2))
        .await
        .unwrap();
    let decoded = parse_dns_response(&response).unwrap();
    assert_eq!(decoded.id, 0x6360);
    // QR + RD + RA + SERVFAIL, AA clear.
    assert_eq!(decoded.flags, 0x8182);
    assert_eq!(decoded.qdcount, 1);
    assert_eq!(response[12..], query[12..]);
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

    // A listed name covers its subdomains. They get the address of the listed name from
    // here: sslip.io itself would answer 198.51.100.7 to the second one.
    for name in [
        "child.203.0.113.10.sslip.io",
        "198-51-100-7.203.0.113.10.sslip.io",
    ] {
        let query = build_query(0x6502, name, 1);
        let response = udp_roundtrip(server, &query, Duration::from_secs(2))
            .await
            .unwrap();
        let decoded = parse_dns_response(&response).unwrap();
        assert_eq!(decoded.flags & 0x000f, 0, "{name}");
        assert_eq!(decoded.answers.len(), 1, "{name}");
        assert_eq!(decoded.answers[0].rdata, vec![203, 0, 113, 10], "{name}");
    }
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
