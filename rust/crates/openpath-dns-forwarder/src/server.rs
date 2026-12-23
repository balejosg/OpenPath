//! Loopback DNS server (`127.0.0.1:53` UDP + TCP) with upstream racing.
//!
//! UDP and TCP listeners share the same policy `ArcSwap`. UDP enforces the
//! 4096-byte EDNS0 passthrough ceiling and a 512-query in-flight cap; TCP
//! enforces a 64-connection semaphore, 2 s per-frame timeouts and a 4096-byte
//! query ceiling. Upstreams of the selected group are queried concurrently:
//! the first valid `NOERROR` or `NXDOMAIN` reply wins; failure codes are
//! ignored until the whole group fails, then the client receives `SERVFAIL`.
//! A truncated upstream reply is relayed as is to UDP clients, which then retry
//! over TCP; for TCP clients the server retries that upstream over TCP.

use crate::policy::{Decision, DnsPolicySnapshot, UpstreamGroup};
use crate::wire::{
    build_error_response, build_local_response, is_error_without_question, parse_dns_query,
    validate_upstream_reply, ParsedReply, RCODE_FORMERR, RCODE_NOERROR, RCODE_NXDOMAIN,
    RCODE_SERVFAIL,
};
use arc_swap::ArcSwap;
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream, UdpSocket};
use tokio::sync::Semaphore;
use tokio::task::JoinSet;
use tokio::time::timeout;

pub const DNS_LISTEN_ADDR: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 53);
pub const MAX_UDP_DATAGRAM_BYTES: usize = 4096;
pub const MAX_UDP_IN_FLIGHT: usize = 512;
pub const MAX_TCP_CONNS: usize = 64;
pub const MAX_TCP_QUERY_BYTES: usize = 4096;
pub const UPSTREAM_TIMEOUT: Duration = Duration::from_secs(2);
const ERRORS_BEFORE_PAUSE: u32 = 10;
const ERROR_PAUSE: Duration = Duration::from_millis(100);

/// Platform hook for flushing the client resolver cache after a policy swap.
/// Implementations must stay safe (`unsafe` FFI belongs in the daemon crate).
pub trait DnsCacheFlusher: Send + Sync {
    fn flush(&self) -> bool;
}

#[derive(Debug, Clone, Copy, Default)]
pub struct NoopDnsCacheFlusher;

impl DnsCacheFlusher for NoopDnsCacheFlusher {
    fn flush(&self) -> bool {
        true
    }
}

/// Atomically publishes a new policy snapshot and flushes the DNS cache.
pub fn store_policy(
    slot: &ArcSwap<DnsPolicySnapshot>,
    snapshot: DnsPolicySnapshot,
    flusher: &dyn DnsCacheFlusher,
) -> bool {
    slot.store(Arc::new(snapshot));
    flusher.flush()
}

/// The system picks a port that is free for TCP; its UDP twin may be taken or reserved.
const FREE_PORT_ATTEMPTS: u32 = 50;

pub struct DnsServer {
    udp: Arc<UdpSocket>,
    tcp: TcpListener,
    policy: Arc<ArcSwap<DnsPolicySnapshot>>,
}

impl DnsServer {
    pub async fn bind(
        address: SocketAddr,
        policy: Arc<ArcSwap<DnsPolicySnapshot>>,
    ) -> io::Result<Self> {
        if address.ip() != IpAddr::V4(Ipv4Addr::LOCALHOST) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "DNS server must bind to 127.0.0.1",
            ));
        }
        let mut attempts = if address.port() == 0 {
            FREE_PORT_ATTEMPTS
        } else {
            1
        };
        loop {
            attempts -= 1;
            let tcp = TcpListener::bind(address).await?;
            match UdpSocket::bind(tcp.local_addr()?).await {
                Ok(udp) => {
                    return Ok(Self {
                        udp: Arc::new(udp),
                        tcp,
                        policy,
                    })
                }
                Err(error) if attempts == 0 => return Err(error),
                Err(_) => {}
            }
        }
    }

    pub fn tcp_local_addr(&self) -> io::Result<SocketAddr> {
        self.tcp.local_addr()
    }

    pub fn udp_local_addr(&self) -> io::Result<SocketAddr> {
        self.udp.local_addr()
    }

    pub fn local_addr(&self) -> io::Result<SocketAddr> {
        self.tcp.local_addr()
    }

    pub fn policy_slot(&self) -> Arc<ArcSwap<DnsPolicySnapshot>> {
        self.policy.clone()
    }

    pub fn spawn(self) -> tokio::task::JoinHandle<()> {
        tokio::spawn(self.run())
    }

    pub async fn run(self) {
        let udp = self.udp;
        let tcp = self.tcp;
        let policy = self.policy;
        tokio::join!(run_udp(udp, policy.clone()), run_tcp(tcp, policy));
    }
}

/// Pause before the next receive/accept. Isolated errors are normal (Windows
/// reports `ConnectionReset` when a client closed its port); a persistent one
/// must not spin the loop.
fn error_backoff(consecutive_errors: u32) -> Option<Duration> {
    (consecutive_errors >= ERRORS_BEFORE_PAUSE).then_some(ERROR_PAUSE)
}

async fn run_udp(socket: Arc<UdpSocket>, policy: Arc<ArcSwap<DnsPolicySnapshot>>) {
    let in_flight = Arc::new(Semaphore::new(MAX_UDP_IN_FLIGHT));
    let mut buffer = vec![0u8; MAX_UDP_DATAGRAM_BYTES + 1];
    let mut errors = 0u32;
    loop {
        let (len, peer) = match socket.recv_from(&mut buffer).await {
            Ok(value) => value,
            Err(_) => {
                errors = errors.saturating_add(1);
                if let Some(pause) = error_backoff(errors) {
                    tokio::time::sleep(pause).await;
                }
                continue;
            }
        };
        errors = 0;
        if !(12..=MAX_UDP_DATAGRAM_BYTES).contains(&len) {
            continue;
        }
        let Ok(permit) = in_flight.clone().try_acquire_owned() else {
            continue;
        };
        let query = buffer[..len].to_vec();
        let socket = socket.clone();
        let policy = policy.clone();
        tokio::spawn(async move {
            let _permit = permit;
            let snapshot = policy.load_full();
            if let Some(response) = handle_query(&query, false, &snapshot).await {
                let _ = socket.send_to(&response, peer).await;
            }
        });
    }
}

async fn run_tcp(listener: TcpListener, policy: Arc<ArcSwap<DnsPolicySnapshot>>) {
    let connections = Arc::new(Semaphore::new(MAX_TCP_CONNS));
    let mut errors = 0u32;
    loop {
        let (stream, _) = match listener.accept().await {
            Ok(value) => value,
            Err(_) => {
                errors = errors.saturating_add(1);
                if let Some(pause) = error_backoff(errors) {
                    tokio::time::sleep(pause).await;
                }
                continue;
            }
        };
        errors = 0;
        let Ok(permit) = connections.clone().try_acquire_owned() else {
            drop(stream);
            continue;
        };
        let policy = policy.clone();
        tokio::spawn(async move {
            let _permit = permit;
            handle_tcp_connection(stream, policy).await;
        });
    }
}

async fn handle_tcp_connection(mut stream: TcpStream, policy: Arc<ArcSwap<DnsPolicySnapshot>>) {
    loop {
        let mut length_bytes = [0u8; 2];
        match timeout(UPSTREAM_TIMEOUT, stream.read_exact(&mut length_bytes)).await {
            Ok(Ok(_)) => {}
            _ => break,
        }
        let query_len = usize::from(u16::from_be_bytes(length_bytes));
        if !(12..=MAX_TCP_QUERY_BYTES).contains(&query_len) {
            break;
        }
        let mut query = vec![0u8; query_len];
        match timeout(UPSTREAM_TIMEOUT, stream.read_exact(&mut query)).await {
            Ok(Ok(_)) => {}
            _ => break,
        }
        let snapshot = policy.load_full();
        let Some(response) = handle_query(&query, true, &snapshot).await else {
            break;
        };
        let Ok(response_len) = u16::try_from(response.len()) else {
            break;
        };
        let mut frame = Vec::with_capacity(2 + response.len());
        frame.extend_from_slice(&response_len.to_be_bytes());
        frame.extend_from_slice(&response);
        match timeout(UPSTREAM_TIMEOUT, stream.write_all(&frame)).await {
            Ok(Ok(_)) => {}
            _ => break,
        }
    }
}

/// Handles one raw client query against the current policy snapshot.
pub async fn handle_query(
    query: &[u8],
    client_tcp: bool,
    policy: &DnsPolicySnapshot,
) -> Option<Vec<u8>> {
    if query.len() < 12 {
        return None;
    }
    let parsed = match parse_dns_query(query) {
        Ok(parsed) => parsed,
        Err(_) => return Some(build_error_response(query, RCODE_FORMERR)),
    };
    match policy.decide(&parsed.qname, parsed.qtype) {
        Decision::NxDomain => Some(build_local_response(
            query,
            &parsed,
            RCODE_NXDOMAIN,
            None,
            true,
        )),
        Decision::NoData => Some(build_local_response(
            query,
            &parsed,
            RCODE_NOERROR,
            None,
            true,
        )),
        Decision::SynthesizeA(ip) => Some(build_local_response(
            query,
            &parsed,
            RCODE_NOERROR,
            Some(ip.octets()),
            true,
        )),
        Decision::Forward(group) => {
            let upstreams = policy.upstreams_for(group);
            match forward_to_upstreams(query, upstreams, client_tcp).await {
                Ok(reply) => Some(reply),
                Err(_) => Some(build_local_response(
                    query,
                    &parsed,
                    RCODE_SERVFAIL,
                    None,
                    false,
                )),
            }
        }
    }
}

async fn forward_to_upstreams(
    query: &[u8],
    upstreams: &[SocketAddr],
    client_tcp: bool,
) -> Result<Vec<u8>, String> {
    if upstreams.is_empty() {
        return Err("no-upstreams".to_string());
    }
    let mut tasks = JoinSet::new();
    for upstream in upstreams {
        let upstream = *upstream;
        let query = query.to_vec();
        tasks.spawn(async move { forward_one(&query, upstream, client_tcp).await });
    }
    while let Some(joined) = tasks.join_next().await {
        if let Ok(Ok(reply)) = joined {
            return Ok(reply);
        }
    }
    Err("all-upstreams-failed".to_string())
}

async fn forward_one(
    query: &[u8],
    upstream: SocketAddr,
    client_tcp: bool,
) -> Result<Vec<u8>, String> {
    let (mut reply, mut header) = forward_udp(query, upstream).await?;
    if client_tcp && header.is_truncated() {
        reply = forward_tcp(query, upstream).await?;
        header = validate_upstream_reply(query, &reply).map_err(|error| error.to_string())?;
        if header.is_truncated() {
            return Err("tcp-reply-truncated".to_string());
        }
    }
    match header.rcode() {
        RCODE_NOERROR | RCODE_NXDOMAIN => Ok(reply),
        rcode => Err(format!("upstream-rcode-{rcode}")),
    }
}

/// Returns the first valid reply from `upstream`. Invalid datagrams are ignored
/// until the deadline, except a question-less error to this query: nothing
/// better will follow it.
async fn forward_udp(query: &[u8], upstream: SocketAddr) -> Result<(Vec<u8>, ParsedReply), String> {
    let bind_addr = if upstream.is_ipv4() {
        SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), 0)
    } else {
        SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), 0)
    };
    let socket = UdpSocket::bind(bind_addr)
        .await
        .map_err(|error| error.to_string())?;
    socket
        .send_to(query, upstream)
        .await
        .map_err(|error| error.to_string())?;
    let deadline = Instant::now() + UPSTREAM_TIMEOUT;
    let mut buffer = vec![0u8; 65_535];
    loop {
        let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
            return Err("udp-timeout".to_string());
        };
        if remaining.is_zero() {
            return Err("udp-timeout".to_string());
        }
        match timeout(remaining, socket.recv_from(&mut buffer)).await {
            Ok(Ok((len, from))) if from == upstream => {
                let reply = &buffer[..len];
                match validate_upstream_reply(query, reply) {
                    Ok(header) => return Ok((reply.to_vec(), header)),
                    Err(_) if is_error_without_question(query, reply) => {
                        return Err("upstream-error-without-question".to_string());
                    }
                    Err(_) => {}
                }
            }
            Ok(Ok((_len, _from))) => continue,
            Ok(Err(error)) => return Err(error.to_string()),
            Err(_) => return Err("udp-timeout".to_string()),
        }
    }
}

async fn forward_tcp(query: &[u8], upstream: SocketAddr) -> Result<Vec<u8>, String> {
    let mut stream = timeout(UPSTREAM_TIMEOUT, TcpStream::connect(upstream))
        .await
        .map_err(|_| "tcp-connect-timeout".to_string())?
        .map_err(|error| error.to_string())?;
    let _ = stream.set_nodelay(true);
    let query_len = u16::try_from(query.len()).map_err(|_| "query-too-large".to_string())?;
    let mut frame = Vec::with_capacity(2 + query.len());
    frame.extend_from_slice(&query_len.to_be_bytes());
    frame.extend_from_slice(query);
    timeout(UPSTREAM_TIMEOUT, stream.write_all(&frame))
        .await
        .map_err(|_| "tcp-write-timeout".to_string())?
        .map_err(|error| error.to_string())?;
    let mut length_bytes = [0u8; 2];
    timeout(UPSTREAM_TIMEOUT, stream.read_exact(&mut length_bytes))
        .await
        .map_err(|_| "tcp-read-timeout".to_string())?
        .map_err(|error| error.to_string())?;
    let response_len = usize::from(u16::from_be_bytes(length_bytes));
    let mut response = vec![0u8; response_len];
    timeout(UPSTREAM_TIMEOUT, stream.read_exact(&mut response))
        .await
        .map_err(|_| "tcp-body-timeout".to_string())?
        .map_err(|error| error.to_string())?;
    Ok(response)
}

/// Convenience helper for callers that need a raw upstream-group lookup.
pub fn resolved_upstreams(policy: &DnsPolicySnapshot, group: UpstreamGroup) -> &[SocketAddr] {
    policy.upstreams_for(group)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::policy::DnsPolicyConfig;

    fn query(name: &str, qtype: u16) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(&0x1234u16.to_be_bytes());
        out.extend_from_slice(&0x0100u16.to_be_bytes());
        out.extend_from_slice(&1u16.to_be_bytes());
        out.extend_from_slice(&[0u8; 6]);
        for label in name.split('.') {
            out.push(label.len() as u8);
            out.extend_from_slice(label.as_bytes());
        }
        out.push(0);
        out.extend_from_slice(&qtype.to_be_bytes());
        out.extend_from_slice(&1u16.to_be_bytes());
        out
    }

    #[test]
    fn socket_errors_pause_only_after_a_run_of_them() {
        assert_eq!(error_backoff(1), None);
        assert_eq!(error_backoff(9), None);
        assert_eq!(error_backoff(10), Some(Duration::from_millis(100)));
        assert_eq!(error_backoff(u32::MAX), Some(Duration::from_millis(100)));
    }

    #[test]
    fn handle_query_returns_none_for_short_and_formerr_for_bad_header() {
        let policy = DnsPolicySnapshot::from_config(&DnsPolicyConfig::default());
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        assert!(runtime
            .block_on(handle_query(&[0u8; 5], false, &policy))
            .is_none());

        let mut bad = query("example.test", 1);
        bad[2] |= 0x80; // QR=1 on a query
        let response = runtime
            .block_on(handle_query(&bad, false, &policy))
            .unwrap();
        assert_eq!(&response[0..2], &0x1234u16.to_be_bytes());
        assert_eq!(response[3] & 0x0f, RCODE_FORMERR);
    }
}
