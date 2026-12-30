use crate::paths::{read_json_object, HostPaths};
use openpath_core::time_util::{current_unix_millis, current_unix_seconds, parse_iso8601_utc};
use sha2::{Digest, Sha256};
use std::io::{Read, Write};
use std::net::{IpAddr, SocketAddr, TcpStream, ToSocketAddrs};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

static REQUEST_COUNTER: AtomicU64 = AtomicU64::new(1);

#[cfg(windows)]
pub fn hostname() -> String {
    crate::windows_network::netbios_computer_name().unwrap_or_else(|| "localhost".to_string())
}

#[cfg(not(windows))]
pub fn hostname() -> String {
    if let Ok(name) = std::fs::read_to_string("/proc/sys/kernel/hostname") {
        let trimmed = name.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    "localhost".to_string()
}

pub fn embedded_version() -> &'static str {
    option_env!("OPENPATH_EMBEDDED_VERSION").unwrap_or("4.2.1")
}

/// Self-assigned local IP addresses and hostnames governed by the `localhost`
/// policy rule (closes local proxy access via LAN IP or machine hostname).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LocalHosts {
    pub ips: Vec<String>,
    pub hostnames: Vec<String>,
}

/// Normalizes raw adapter IP addresses and computer names into canonical,
/// sorted, deduplicated lists suitable for `get-local-hosts`.
pub fn normalize_local_hosts<I, H>(raw_ips: I, raw_hostnames: H) -> LocalHosts
where
    I: IntoIterator<Item = IpAddr>,
    H: IntoIterator<Item = String>,
{
    let mut ips: Vec<String> = Vec::new();
    for ip in raw_ips {
        match ip {
            IpAddr::V4(v4) => {
                if !v4.is_loopback() && !v4.is_unspecified() {
                    ips.push(v4.to_string());
                }
            }
            IpAddr::V6(v6) => {
                if v6.is_loopback() || v6.is_unspecified() {
                    continue;
                }
                if let Some(v4) = v6.to_ipv4_mapped() {
                    if !v4.is_loopback() && !v4.is_unspecified() {
                        ips.push(v4.to_string());
                    }
                } else {
                    ips.push(v6.to_string().to_ascii_lowercase());
                }
            }
        }
    }
    ips.sort();
    ips.dedup();

    let mut hostnames: Vec<String> = Vec::new();
    for raw in raw_hostnames {
        let host = raw.trim().trim_end_matches('.').to_ascii_lowercase();
        if host.is_empty()
            || host == "localhost"
            || host.ends_with(".localhost")
            || host.parse::<IpAddr>().is_ok()
            || host
                .chars()
                .any(|ch| ch.is_whitespace() || ch.is_control() || ch == '/' || ch == ':')
        {
            continue;
        }
        hostnames.push(host.clone());
        let short = host.split('.').next().unwrap_or("");
        if !short.is_empty() && short != "localhost" {
            hostnames.push(short.to_string());
            hostnames.push(format!("{short}.local"));
        }
    }
    hostnames.sort();
    hostnames.dedup();

    LocalHosts { ips, hostnames }
}

/// Enumerates this machine's non-loopback unicast IPs and own hostnames.
/// Deliberately reads OS interfaces only (never an environment override).
pub fn local_hosts(extra_hostnames: &[String]) -> LocalHosts {
    #[cfg(windows)]
    let (raw_ips, mut raw_names) = (
        crate::windows_network::local_unicast_ips(),
        crate::windows_network::local_computer_names(),
    );
    #[cfg(unix)]
    let (raw_ips, mut raw_names) = (
        crate::unix_network::local_unicast_ips(),
        crate::unix_network::local_computer_names(),
    );
    #[cfg(not(any(windows, unix)))]
    let (raw_ips, mut raw_names): (Vec<IpAddr>, Vec<String>) = (Vec::new(), vec![hostname()]);
    raw_names.extend(extra_hostnames.iter().cloned());
    normalize_local_hosts(raw_ips, raw_names)
}

/// Generates a 32-hex request id compatible with `Guid.NewGuid().ToString("N")`.
pub fn new_request_id_32hex() -> String {
    let counter = REQUEST_COUNTER.fetch_add(1, Ordering::Relaxed);
    let mut hasher = Sha256::new();
    hasher.update(
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|duration| duration.as_nanos())
            .unwrap_or(0)
            .to_le_bytes(),
    );
    hasher.update(std::process::id().to_le_bytes());
    hasher.update(counter.to_le_bytes());
    let digest = hasher.finalize();
    digest
        .iter()
        .take(16)
        .map(|byte| format!("{:02x}", byte))
        .collect()
}

/// Addresses dnsmasq uses as the blocked sentinel (same list as the Python host).
pub const BLOCKED_DNS_SENTINELS: [&str; 4] = ["0.0.0.0", "::", "192.0.2.1", "100::"];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DomainResolution {
    pub resolves: bool,
    pub resolved_ip: Option<String>,
}

impl DomainResolution {
    pub fn unresolved() -> Self {
        Self {
            resolves: false,
            resolved_ip: None,
        }
    }
}

pub fn is_blocked_dns_sentinel(ip: &str) -> bool {
    BLOCKED_DNS_SENTINELS.contains(&ip.trim())
}

/// Applies the Python `resolve_domain_with_system_dns` semantics to an address
/// list: the first non-sentinel address resolves; if only sentinels appear the
/// first sentinel is still reported as the resolved IP with `resolves = false`.
pub fn classify_resolved_addresses<I>(addresses: I) -> DomainResolution
where
    I: IntoIterator<Item = IpAddr>,
{
    let mut first_blocked = None;
    for ip in addresses {
        let text = ip.to_string();
        if is_blocked_dns_sentinel(&text) {
            if first_blocked.is_none() {
                first_blocked = Some(text);
            }
            continue;
        }
        return DomainResolution {
            resolves: true,
            resolved_ip: Some(text),
        };
    }
    DomainResolution {
        resolves: false,
        resolved_ip: first_blocked,
    }
}

/// Best-effort system DNS lookup with the Linux Python host semantics.
pub fn resolve_domain(domain: &str, dns_lookup: bool) -> DomainResolution {
    if !dns_lookup {
        return DomainResolution::unresolved();
    }
    let lower = domain.trim().to_ascii_lowercase();
    if lower.ends_with(".invalid")
        || lower.ends_with(".test")
        || lower.ends_with(".example")
        || lower.ends_with(".localhost")
        || lower == "localhost"
    {
        return DomainResolution::unresolved();
    }
    let Ok(addresses) = (lower.as_str(), 443u16).to_socket_addrs() else {
        return DomainResolution::unresolved();
    };
    classify_resolved_addresses(addresses.map(|address| address.ip()))
}

/// Best-effort system DNS lookup matching the native host diagnostic field.
/// Reserved test TLDs short-circuit to avoid slow NXDOMAIN waits in fixtures.
pub fn resolve_domain_ip(domain: &str, dns_lookup: bool) -> Option<String> {
    if !dns_lookup {
        return None;
    }
    let lower = domain.trim().to_ascii_lowercase();
    if lower.ends_with(".invalid")
        || lower.ends_with(".test")
        || lower.ends_with(".example")
        || lower.ends_with(".localhost")
        || lower == "localhost"
    {
        return None;
    }
    let mut addresses = (lower.as_str(), 443u16).to_socket_addrs().ok()?;
    let mut fallback: Option<String> = None;
    for address in &mut addresses {
        let ip = address.ip();
        match ip {
            IpAddr::V4(v4) => return Some(v4.to_string()),
            IpAddr::V6(v6) => {
                if fallback.is_none() {
                    fallback = Some(v6.to_string());
                }
            }
        }
    }
    fallback
}

pub fn notify_daemon(paths: &HostPaths, kind: &str) -> bool {
    let _ = paths;
    #[cfg(windows)]
    {
        let notifier = crate::windows_notify::NamedPipeNotifier::new(
            r"\\.\pipe\OpenPathAgentControl",
            openpath_core::ipc_notify::DEFAULT_NOTIFY_TIMEOUT,
        );
        openpath_core::ipc_notify::try_notify_local_daemon(kind, &notifier)
    }
    #[cfg(unix)]
    {
        let Some(control_endpoint) = paths.control_endpoint.as_deref() else {
            return false;
        };
        let notifier = openpath_core::ipc_notify::UnixSocketNotifier::new(control_endpoint);
        openpath_core::ipc_notify::try_notify_local_daemon(kind, &notifier)
    }
    #[cfg(not(any(windows, unix)))]
    {
        let _ = (paths, kind);
        false
    }
}

/// Runs `schtasks.exe /Run /TN <task>` on Windows. Returns false on failure.
pub fn run_scheduled_task(task_name: &str) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let system_root = crate::windows_network::windows_directory();
        let executable = Path::new(&system_root)
            .join("System32")
            .join("schtasks.exe");
        let Ok(mut child) = Command::new(executable)
            .args(["/Run", "/TN", task_name])
            .creation_flags(CREATE_NO_WINDOW)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
        else {
            return false;
        };
        let deadline = Instant::now() + Duration::from_secs(60);
        loop {
            match child.try_wait() {
                Ok(Some(status)) => return status.success(),
                Ok(None) => {
                    if Instant::now() >= deadline {
                        let _ = child.kill();
                        let _ = child.wait();
                        return false;
                    }
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(_) => return false,
            }
        }
    }
    #[cfg(not(windows))]
    {
        // No scheduled tasks on Linux; systemd path units observe the queue.
        let _ = task_name;
        false
    }
}

fn parse_timestamp_millis(value: &str) -> Option<i64> {
    parse_iso8601_utc(value).map(|seconds| seconds * 1000)
}

fn worker_heartbeat_millis(
    state: &serde_json::Map<String, serde_json::Value>,
    keys: &[&str],
) -> Option<i64> {
    for key in keys {
        let Some(value) = state.get(*key) else {
            continue;
        };
        if let Some(number) = value.as_i64() {
            return Some(number);
        }
        if let Some(number) = value.as_u64() {
            return Some(number as i64);
        }
        if let Some(text) = value.as_str() {
            if let Some(parsed) = parse_timestamp_millis(text) {
                return Some(parsed);
            }
        }
    }
    None
}

/// Matches `Test-OpenPathRuntimeDependencyWorkerFresh`.
pub fn worker_fresh(paths: &HostPaths, max_age_seconds: i64, busy_max_age_seconds: i64) -> bool {
    let Some(state) = read_json_object(&paths.worker_state_path) else {
        return false;
    };
    let reference_ms = current_unix_millis();
    if let Some(heartbeat_ms) =
        worker_heartbeat_millis(&state, &["heartbeatEpochMs", "heartbeatAt"])
    {
        let age_ms = reference_ms - heartbeat_ms;
        if age_ms >= -30_000 && age_ms <= max_age_seconds.max(1) * 1000 {
            return true;
        }
    }
    if let Some(busy_ms) = worker_heartbeat_millis(&state, &["busySinceEpochMs", "busySince"]) {
        let age_ms = reference_ms - busy_ms;
        return age_ms >= -30_000 && age_ms <= busy_max_age_seconds.max(1) * 1000;
    }
    false
}

/// Polls `condition` until it returns true or the timeout expires.
pub fn wait_condition<F: FnMut() -> bool>(
    timeout_seconds: u64,
    poll_millis: u64,
    mut condition: F,
) -> (bool, i64) {
    let started = Instant::now();
    let deadline = started + Duration::from_secs(timeout_seconds);
    while Instant::now() < deadline {
        std::thread::sleep(Duration::from_millis(poll_millis.max(1)));
        if condition() {
            return (true, started.elapsed().as_millis() as i64);
        }
    }
    (false, started.elapsed().as_millis() as i64)
}

pub fn current_utc_iso() -> String {
    openpath_core::time_util::format_utc(current_unix_seconds())
}

fn quote_argument(value: &str) -> String {
    if value.contains(' ') || value.contains('"') {
        format!("\"{}\"", value.replace('"', "\\\""))
    } else {
        value.to_string()
    }
}

pub struct UpdateScriptOutcome {
    pub exit_code: Option<i32>,
    pub stdout: String,
    pub stderr: String,
    pub timed_out: bool,
}

/// How long output is still collected after the script has exited or been killed.
const PIPE_DRAIN_GRACE: Duration = Duration::from_millis(500);

struct PipeCapture {
    buffer: Arc<Mutex<Vec<u8>>>,
    closed: mpsc::Receiver<()>,
}

/// Reads a pipe on a detached thread: a grandchild may keep it open long after
/// the script is gone, so the caller must never join the reader.
fn capture_pipe(mut pipe: impl Read + Send + 'static) -> PipeCapture {
    let buffer = Arc::new(Mutex::new(Vec::new()));
    let (sender, closed) = mpsc::channel();
    let target = Arc::downgrade(&buffer);
    std::thread::spawn(move || {
        let mut chunk = [0u8; 4096];
        loop {
            match pipe.read(&mut chunk) {
                Ok(0) => break,
                Ok(read) => {
                    // Keep draining once nobody listens, so the writer is not broken.
                    if let Some(target) = target.upgrade() {
                        target
                            .lock()
                            .unwrap_or_else(PoisonError::into_inner)
                            .extend_from_slice(&chunk[..read]);
                    }
                }
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
                Err(_) => break,
            }
        }
        let _ = sender.send(());
    });
    PipeCapture { buffer, closed }
}

impl PipeCapture {
    fn finish(self, deadline: Instant) -> String {
        let _ = self
            .closed
            .recv_timeout(deadline.saturating_duration_since(Instant::now()));
        let buffer = self.buffer.lock().unwrap_or_else(PoisonError::into_inner);
        String::from_utf8_lossy(&buffer).to_string()
    }
}

/// Runs the Linux `openpath-update.sh --update` helper with a bounded timeout.
pub fn run_update_script(path: &Path, timeout_ms: u64) -> std::io::Result<UpdateScriptOutcome> {
    let mut child = Command::new(path)
        .arg("--update")
        .env_clear()
        .env(
            "PATH",
            "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
        )
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    let stdout_capture = child.stdout.take().map(capture_pipe);
    let stderr_capture = child.stderr.take().map(capture_pipe);
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    let mut timed_out = false;
    let exit_status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break Some(status),
            Ok(None) => {
                if Instant::now() >= deadline {
                    timed_out = true;
                    let _ = child.kill();
                    let _ = child.wait();
                    break None;
                }
                std::thread::sleep(Duration::from_millis(25));
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                break None;
            }
        }
    };
    let drain_deadline = Instant::now() + PIPE_DRAIN_GRACE;
    let stdout = stdout_capture
        .map(|capture| capture.finish(drain_deadline))
        .unwrap_or_default();
    let stderr = stderr_capture
        .map(|capture| capture.finish(drain_deadline))
        .unwrap_or_default();
    Ok(UpdateScriptOutcome {
        exit_code: exit_status.and_then(|status| status.code()),
        stdout,
        stderr,
        timed_out,
    })
}

pub fn debug_command(task_name: &str) -> String {
    format!("schtasks /Run /TN {}", quote_argument(task_name))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PortalProbeState {
    Portal,
    Authenticated,
    NoNetwork,
}

#[derive(Debug, Clone, Copy)]
pub struct PortalProbeEndpoint {
    pub host: &'static str,
    pub port: u16,
    pub path: &'static str,
    pub expected_status: u16,
    pub expected_body: &'static str,
}

pub const PORTAL_PROBE_ENDPOINTS: [PortalProbeEndpoint; 3] = [
    PortalProbeEndpoint {
        host: "www.msftconnecttest.com",
        port: 80,
        path: "/connecttest.txt",
        expected_status: 200,
        expected_body: "Microsoft Connect Test",
    },
    PortalProbeEndpoint {
        host: "detectportal.firefox.com",
        port: 80,
        path: "/success.txt",
        expected_status: 200,
        expected_body: "success",
    },
    PortalProbeEndpoint {
        host: "clients3.google.com",
        port: 80,
        path: "/generate_204",
        expected_status: 204,
        expected_body: "",
    },
];

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

fn decode_chunked_body_bytes(body: &[u8]) -> Option<Vec<u8>> {
    let mut decoded = Vec::new();
    let mut remaining = body;
    loop {
        let (size_line, rest) = if let Some(index) = find_subslice(remaining, b"\r\n") {
            (&remaining[..index], &remaining[index + 2..])
        } else {
            let index = remaining.iter().position(|byte| *byte == b'\n')?;
            (&remaining[..index], &remaining[index + 1..])
        };
        let size_text = std::str::from_utf8(size_line).ok()?;
        let size_token = size_text.split(';').next()?.trim();
        let size = usize::from_str_radix(size_token, 16).ok()?;
        if size == 0 {
            return Some(decoded);
        }
        let separator = if rest.len() > size && rest.get(size) == Some(&b'\r') {
            2
        } else {
            1
        };
        let next_offset = size.checked_add(separator)?;
        if rest.len() < next_offset {
            return None;
        }
        decoded.extend_from_slice(&rest[..size]);
        remaining = &rest[next_offset..];
    }
}

fn parse_http_response(response: &[u8]) -> Option<(u16, String)> {
    let (header_bytes, body_bytes) = if let Some(index) = find_subslice(response, b"\r\n\r\n") {
        (&response[..index], &response[index + 4..])
    } else {
        let index = find_subslice(response, b"\n\n")?;
        (&response[..index], &response[index + 2..])
    };
    let headers = String::from_utf8_lossy(header_bytes);
    let status_line = headers.lines().next()?;
    let mut parts = status_line.split_whitespace();
    let _version = parts.next()?;
    let status: u16 = parts.next()?.parse().ok()?;
    let chunked = headers
        .to_ascii_lowercase()
        .contains("transfer-encoding: chunked");
    let body_text = if chunked {
        let decoded = decode_chunked_body_bytes(body_bytes).unwrap_or_default();
        String::from_utf8_lossy(&decoded).into_owned()
    } else {
        String::from_utf8_lossy(body_bytes).into_owned()
    };
    Some((status, body_text.trim().to_string()))
}

fn probe_connect_timeout(remaining: Duration, addresses_left: usize) -> Duration {
    if addresses_left <= 1 {
        return remaining;
    }
    let share = remaining / addresses_left as u32;
    share.max(Duration::from_millis(500)).min(remaining)
}

fn probe_portal_endpoint_addresses(
    endpoint: &PortalProbeEndpoint,
    addresses: &[SocketAddr],
    timeout: Duration,
) -> Option<(u16, String)> {
    let deadline = Instant::now() + timeout;
    let mut stream = None;
    for (index, address) in addresses.iter().enumerate() {
        let now = Instant::now();
        if now >= deadline {
            return None;
        }
        let remaining = deadline.saturating_duration_since(now);
        let connect_timeout = probe_connect_timeout(remaining, addresses.len() - index);
        if let Ok(connected) = TcpStream::connect_timeout(address, connect_timeout) {
            stream = Some(connected);
            break;
        }
    }
    let mut stream = stream?;
    let now = Instant::now();
    if now >= deadline {
        return None;
    }
    let io_timeout = deadline
        .saturating_duration_since(now)
        .max(Duration::from_millis(1));
    let _ = stream.set_read_timeout(Some(io_timeout));
    let _ = stream.set_write_timeout(Some(io_timeout));
    let request = format!(
        "GET {} HTTP/1.1\r\nHost: {}\r\nConnection: close\r\nUser-Agent: openpath-native-host\r\n\r\n",
        endpoint.path, endpoint.host
    );
    stream.write_all(request.as_bytes()).ok()?;
    let _ = stream.flush();
    let mut response = Vec::new();
    let mut buffer = [0u8; 1024];
    loop {
        if Instant::now() >= deadline {
            break;
        }
        match stream.read(&mut buffer) {
            Ok(0) => break,
            Ok(read) => {
                response.extend_from_slice(&buffer[..read]);
                if response.len() >= 65_536 {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    parse_http_response(&response)
}

fn probe_portal_endpoint(
    endpoint: &PortalProbeEndpoint,
    timeout: Duration,
) -> Option<(u16, String)> {
    let addresses: Vec<SocketAddr> = (endpoint.host, endpoint.port)
        .to_socket_addrs()
        .ok()?
        .collect();
    if addresses.is_empty() {
        return None;
    }
    probe_portal_endpoint_addresses(endpoint, &addresses, timeout)
}

/// Probes the well-known connectivity endpoints with plain HTTP GET requests
/// (no redirects) and classifies the network state like the PowerShell host.
pub fn probe_portal_state_from(
    endpoints: &[PortalProbeEndpoint],
    timeout: Duration,
    potential_captive_network: impl FnOnce() -> bool,
) -> PortalProbeState {
    let total = endpoints.len();
    if total == 0 {
        return PortalProbeState::NoNetwork;
    }
    let mut success = 0usize;
    let mut transport_fail = 0usize;
    for endpoint in endpoints {
        let Some((status, body)) = probe_portal_endpoint(endpoint, timeout) else {
            transport_fail += 1;
            continue;
        };
        if status == endpoint.expected_status
            && (endpoint.expected_body.is_empty() || body == endpoint.expected_body)
        {
            success += 1;
        }
    }
    // A portal can drop every probe; a routed adapter tells it apart from no network.
    if transport_fail >= total {
        return if potential_captive_network() {
            PortalProbeState::Portal
        } else {
            PortalProbeState::NoNetwork
        };
    }
    let threshold = total / 2 + 1;
    if success >= threshold {
        PortalProbeState::Authenticated
    } else {
        PortalProbeState::Portal
    }
}

/// True when a non-loopback adapter is up and has a real gateway. The Linux
/// host never had this check.
fn potential_captive_network() -> bool {
    #[cfg(windows)]
    {
        crate::windows_network::has_routed_adapter()
    }
    #[cfg(not(windows))]
    {
        false
    }
}

pub fn probe_portal_state(enabled: bool, timeout: Duration) -> PortalProbeState {
    if !enabled {
        return PortalProbeState::NoNetwork;
    }
    probe_portal_state_from(&PORTAL_PROBE_ENDPOINTS, timeout, potential_captive_network)
}

pub fn parse_task_diagnostics_output(output: &str) -> serde_json::Value {
    let mut map = serde_json::Map::new();
    let mut task_state = String::new();
    let mut last_result: Option<i64> = None;
    let mut last_result_hex = String::new();
    let mut last_run_time = String::new();
    let mut next_run_time = String::new();
    let mut missed_runs: Option<i64> = None;
    for raw_line in output.lines() {
        let Some(colon) = raw_line.find(':') else {
            continue;
        };
        let key = raw_line[..colon].trim();
        let value = raw_line[colon + 1..].trim();
        match key {
            "Status" | "Estado" => task_state = value.to_string(),
            "Last Result" | "Ultimo resultado" | "Último resultado" => {
                if let Ok(parsed) = value.parse::<i64>() {
                    last_result = Some(parsed);
                    last_result_hex = format!("0x{:08X}", (parsed as u32));
                }
            }
            "Last Run Time" | "Ultima hora de ejecucion" | "Última hora de ejecución" => {
                last_run_time = value.to_string();
            }
            "Next Run Time" | "Proxima hora de ejecucion" | "Próxima hora de ejecución" => {
                next_run_time = value.to_string();
            }
            "Missed Runs" | "Ejecuciones omitidas" => {
                if let Ok(parsed) = value.parse::<i64>() {
                    missed_runs = Some(parsed);
                }
            }
            _ => {}
        }
    }
    map.insert("taskState".to_string(), serde_json::json!(task_state));
    if let Some(value) = last_result {
        map.insert("taskLastResult".to_string(), serde_json::json!(value));
        map.insert(
            "taskLastResultHex".to_string(),
            serde_json::json!(last_result_hex),
        );
    }
    map.insert(
        "taskLastRunTime".to_string(),
        serde_json::json!(last_run_time),
    );
    map.insert(
        "taskNextRunTime".to_string(),
        serde_json::json!(next_run_time),
    );
    if let Some(value) = missed_runs {
        map.insert(
            "taskNumberOfMissedRuns".to_string(),
            serde_json::json!(value),
        );
    }
    serde_json::Value::Object(map)
}

pub fn query_scheduled_task_diagnostics(task_name: &str) -> serde_json::Value {
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        let system_root = crate::windows_network::windows_directory();
        let executable = Path::new(&system_root)
            .join("System32")
            .join("schtasks.exe");
        let child = Command::new(executable)
            .args(["/Query", "/TN", task_name, "/FO", "LIST", "/V"])
            .creation_flags(CREATE_NO_WINDOW)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn();
        let Ok(mut child) = child else {
            return serde_json::json!({"taskDiagnosticsError": "schtasks-query-failed"});
        };
        let stdout_handle = child.stdout.take().map(|mut pipe| {
            std::thread::spawn(move || {
                let mut buffer = Vec::new();
                let _ = pipe.read_to_end(&mut buffer);
                String::from_utf8_lossy(&buffer).to_string()
            })
        });
        let stderr_handle = child.stderr.take().map(|mut pipe| {
            std::thread::spawn(move || {
                let mut buffer = Vec::new();
                let _ = pipe.read_to_end(&mut buffer);
                String::from_utf8_lossy(&buffer).to_string()
            })
        });
        let deadline = Instant::now() + Duration::from_secs(30);
        let status = loop {
            match child.try_wait() {
                Ok(Some(status)) => break Some(status),
                Ok(None) => {
                    if Instant::now() >= deadline {
                        let _ = child.kill();
                        let _ = child.wait();
                        break None;
                    }
                    std::thread::sleep(Duration::from_millis(25));
                }
                Err(_) => {
                    let _ = child.kill();
                    break None;
                }
            }
        };
        let stdout = stdout_handle
            .and_then(|handle| handle.join().ok())
            .unwrap_or_default();
        let _ = stderr_handle.and_then(|handle| handle.join().ok());
        if !status.map(|value| value.success()).unwrap_or(false) {
            return serde_json::json!({"taskDiagnosticsError": "schtasks-query-failed"});
        }
        parse_task_diagnostics_output(&stdout)
    }
    #[cfg(not(windows))]
    {
        let _ = task_name;
        serde_json::json!({})
    }
}

#[cfg(test)]
#[allow(clippy::disallowed_methods)] // Test fixtures may use the system temporary directory.
mod tests {
    use super::*;

    #[test]
    fn request_ids_are_thirty_two_hex_and_unique() {
        let first = new_request_id_32hex();
        let second = new_request_id_32hex();
        assert_eq!(first.len(), 32);
        assert!(first.bytes().all(|byte| byte.is_ascii_hexdigit()));
        assert_ne!(first, second);
    }

    #[test]
    fn quoted_arguments_handle_spaces() {
        assert_eq!(quote_argument("OpenPath-Update"), "OpenPath-Update");
        assert_eq!(quote_argument("A B"), "\"A B\"");
    }

    fn serve_probe_responses(responses: Vec<&'static str>) -> (u16, std::thread::JoinHandle<()>) {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let handle = std::thread::spawn(move || {
            for response in responses {
                let (mut stream, _) = listener.accept().unwrap();
                let mut buffer = [0u8; 1024];
                let _ = stream.read(&mut buffer);
                let _ = stream.write_all(response.as_bytes());
                let _ = stream.flush();
            }
        });
        (port, handle)
    }

    fn loopback_endpoints(port: u16) -> [PortalProbeEndpoint; 3] {
        [
            PortalProbeEndpoint {
                host: "127.0.0.1",
                port,
                path: "/connecttest.txt",
                expected_status: 200,
                expected_body: "Microsoft Connect Test",
            },
            PortalProbeEndpoint {
                host: "127.0.0.1",
                port,
                path: "/success.txt",
                expected_status: 200,
                expected_body: "success",
            },
            PortalProbeEndpoint {
                host: "127.0.0.1",
                port,
                path: "/generate_204",
                expected_status: 204,
                expected_body: "",
            },
        ]
    }

    #[test]
    fn classifies_resolved_addresses_with_blocked_sentinels() {
        let real = IpAddr::V4(std::net::Ipv4Addr::new(1, 1, 1, 1));
        let sentinel_v4 = IpAddr::V4(std::net::Ipv4Addr::new(192, 0, 2, 1));
        let sentinel_v6: IpAddr = "100::".parse().unwrap();
        assert_eq!(
            classify_resolved_addresses([sentinel_v6, real]),
            DomainResolution {
                resolves: true,
                resolved_ip: Some("1.1.1.1".to_string()),
            }
        );
        assert_eq!(
            classify_resolved_addresses([sentinel_v4, sentinel_v6]),
            DomainResolution {
                resolves: false,
                resolved_ip: Some("192.0.2.1".to_string()),
            }
        );
        assert_eq!(
            classify_resolved_addresses(std::iter::empty()),
            DomainResolution::unresolved()
        );
    }

    #[test]
    fn probe_connect_timeout_shares_remaining_time_across_addresses() {
        assert_eq!(
            probe_connect_timeout(Duration::from_secs(2), 2),
            Duration::from_secs(1)
        );
        assert_eq!(
            probe_connect_timeout(Duration::from_secs(2), 8),
            Duration::from_millis(500)
        );
        assert_eq!(
            probe_connect_timeout(Duration::from_millis(300), 3),
            Duration::from_millis(300)
        );
        assert_eq!(
            probe_connect_timeout(Duration::from_secs(2), 1),
            Duration::from_secs(2)
        );
        assert_eq!(
            probe_connect_timeout(Duration::from_secs(2), 0),
            Duration::from_secs(2)
        );
    }

    #[test]
    fn probes_loopback_endpoints_to_authenticated_and_portal_states() {
        let (port, handle) = serve_probe_responses(vec![
            "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nMicrosoft Connect Test",
            "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nsuccess",
            "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n",
        ]);
        assert_eq!(
            probe_portal_state_from(&loopback_endpoints(port), Duration::from_secs(2), || {
                unreachable!("network check only runs when every probe fails")
            }),
            PortalProbeState::Authenticated
        );
        handle.join().unwrap();

        let (port, handle) = serve_probe_responses(vec![
            "HTTP/1.1 302 Found\r\nLocation: http://portal.test/login\r\nConnection: close\r\n\r\n",
            "HTTP/1.1 302 Found\r\nLocation: http://portal.test/login\r\nConnection: close\r\n\r\n",
            "HTTP/1.1 302 Found\r\nLocation: http://portal.test/login\r\nConnection: close\r\n\r\n",
        ]);
        assert_eq!(
            probe_portal_state_from(&loopback_endpoints(port), Duration::from_secs(2), || {
                unreachable!("network check only runs when every probe fails")
            }),
            PortalProbeState::Portal
        );
        handle.join().unwrap();
    }

    #[test]
    fn probe_tries_resolved_addresses_until_one_connects() {
        let (port, handle) = serve_probe_responses(vec![
            "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nMicrosoft Connect Test",
        ]);
        let closed_listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let closed_address = closed_listener.local_addr().unwrap();
        drop(closed_listener);
        let good_address = std::net::SocketAddr::from(([127, 0, 0, 1], port));
        let endpoint = PortalProbeEndpoint {
            host: "127.0.0.1",
            port,
            path: "/connecttest.txt",
            expected_status: 200,
            expected_body: "Microsoft Connect Test",
        };
        let result = probe_portal_endpoint_addresses(
            &endpoint,
            &[closed_address, good_address],
            Duration::from_secs(2),
        );
        assert_eq!(result, Some((200, "Microsoft Connect Test".to_string())));
        handle.join().unwrap();
    }

    #[test]
    fn probe_classifies_total_transport_failure_by_local_network_evidence() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        drop(listener);
        for (has_gateway, expected) in [
            (true, PortalProbeState::Portal),
            (false, PortalProbeState::NoNetwork),
        ] {
            assert_eq!(
                probe_portal_state_from(
                    &loopback_endpoints(port),
                    Duration::from_millis(200),
                    || has_gateway
                ),
                expected
            );
        }
    }

    #[cfg(unix)]
    fn run_shell_update(body: &str, timeout_ms: u64) -> (UpdateScriptOutcome, Duration) {
        use std::os::unix::fs::PermissionsExt;
        static SCRIPT: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "openpath-update-{}-{}.sh",
            std::process::id(),
            SCRIPT.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
        let (outcome, elapsed) = loop {
            let started = Instant::now();
            match run_update_script(&path, timeout_ms) {
                Ok(outcome) => break (outcome, started.elapsed()),
                // A sibling test may still hold the script open across its fork.
                Err(error) if error.kind() == std::io::ErrorKind::ExecutableFileBusy => {}
                Err(error) => panic!("{error}"),
            }
        };
        let _ = std::fs::remove_file(&path);
        (outcome, elapsed)
    }

    #[cfg(unix)]
    #[test]
    fn update_script_timeout_is_not_extended_by_a_grandchild_holding_the_pipes() {
        let (outcome, elapsed) =
            run_shell_update("echo partial; echo oops >&2; sleep 6; true", 500);
        assert!(elapsed < Duration::from_secs(3), "{elapsed:?}");
        assert!(outcome.timed_out);
        assert_eq!(outcome.exit_code, None);
        assert_eq!(outcome.stdout, "partial\n");
        assert_eq!(outcome.stderr, "oops\n");
    }

    #[cfg(unix)]
    #[test]
    fn update_script_exit_code_is_returned_while_a_grandchild_keeps_the_pipes() {
        let (outcome, elapsed) = run_shell_update("echo done; sleep 6 & exit 3", 20_000);
        assert!(elapsed < Duration::from_secs(3), "{elapsed:?}");
        assert!(!outcome.timed_out);
        assert_eq!(outcome.exit_code, Some(3));
        assert_eq!(outcome.stdout, "done\n");
    }

    #[test]
    fn parses_chunked_http_body_when_server_uses_transfer_encoding() {
        let parsed = parse_http_response(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n16\r\nMicrosoft Connect Test\r\n0\r\n\r\n",
        )
        .unwrap();
        assert_eq!(parsed.0, 200);
        assert_eq!(parsed.1, "Microsoft Connect Test");
    }

    #[test]
    fn parses_chunked_http_body_with_non_utf8_bytes_without_panicking() {
        // Latin-1 portal login page (e.g. "Conexi\xF3n") + UTF-8 char split across chunks.
        let mut raw = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n8\r\nConexi".to_vec();
        raw.extend_from_slice(&[0xF3, b'n']);
        raw.extend_from_slice(b"\r\n1\r\n");
        raw.push(0xC3);
        raw.extend_from_slice(b"\r\n1\r\n");
        raw.push(0xB1);
        raw.extend_from_slice(b"\r\n0\r\n\r\n");
        let parsed = parse_http_response(&raw).unwrap();
        assert_eq!(parsed.0, 200);
        assert!(parsed.1.ends_with('\u{00F1}'));
    }

    #[test]
    fn parses_task_diagnostics_output_from_english_and_spanish_schtasks() {
        let english = "TaskName: \\OpenPath-CaptivePortalRecovery\r\nStatus: Disabled\r\nLast Result: 267011\r\nLast Run Time: 12/20/2026 1:00:00 PM\r\nNext Run Time: N/A\r\nMissed Runs: 3\r\n";
        let parsed = parse_task_diagnostics_output(english);
        assert_eq!(parsed["taskState"], "Disabled");
        assert_eq!(parsed["taskLastResult"], 267011);
        assert_eq!(parsed["taskLastResultHex"], "0x00041303");
        assert_eq!(parsed["taskLastRunTime"], "12/20/2026 1:00:00 PM");
        assert_eq!(parsed["taskNextRunTime"], "N/A");
        assert_eq!(parsed["taskNumberOfMissedRuns"], 3);

        let spanish = "Estado: Deshabilitado\r\nÚltimo resultado: 0\r\nÚltima hora de ejecución: 12/20/2026\r\nPróxima hora de ejecución: N/A\r\nEjecuciones omitidas: 1\r\n";
        let parsed = parse_task_diagnostics_output(spanish);
        assert_eq!(parsed["taskState"], "Deshabilitado");
        assert_eq!(parsed["taskLastResult"], 0);
        assert_eq!(parsed["taskLastResultHex"], "0x00000000");
        assert_eq!(parsed["taskNumberOfMissedRuns"], 1);
    }

    #[test]
    fn normalize_local_hosts_excludes_loopback_maps_v4_and_expands_hostnames() {
        let raw_ips: Vec<IpAddr> = vec![
            "127.0.0.1".parse().unwrap(),
            "::1".parse().unwrap(),
            "0.0.0.0".parse().unwrap(),
            "::".parse().unwrap(),
            "::ffff:127.0.0.1".parse().unwrap(),
            "::ffff:172.23.1.50".parse().unwrap(),
            "172.23.1.50".parse().unwrap(),
            "192.168.56.1".parse().unwrap(),
            "fe80::1".parse().unwrap(),
            "2001:DB8::1".parse().unwrap(),
        ];
        let raw_names = vec![
            "  AULA-PC09.LAN. ".to_string(),
            "localhost".to_string(),
            "app.localhost".to_string(),
            "172.23.1.50".to_string(),
            "bad host/name".to_string(),
            "aula-pc09".to_string(),
        ];
        let normalized = normalize_local_hosts(raw_ips, raw_names);
        assert_eq!(
            normalized.ips,
            vec!["172.23.1.50", "192.168.56.1", "2001:db8::1", "fe80::1"]
        );
        assert_eq!(
            normalized.hostnames,
            vec!["aula-pc09", "aula-pc09.lan", "aula-pc09.local"]
        );
    }
}
