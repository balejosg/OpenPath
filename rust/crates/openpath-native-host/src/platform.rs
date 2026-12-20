use crate::paths::{read_json_object, HostPaths};
use openpath_core::time_util::{current_unix_millis, current_unix_seconds, parse_iso8601_utc};
use sha2::{Digest, Sha256};
use std::net::{IpAddr, ToSocketAddrs};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

static REQUEST_COUNTER: AtomicU64 = AtomicU64::new(1);

pub fn hostname() -> String {
    if let Ok(name) = std::fs::read_to_string("/proc/sys/kernel/hostname") {
        let trimmed = name.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    for variable in ["COMPUTERNAME", "HOSTNAME"] {
        if let Ok(value) = std::env::var(variable) {
            let trimmed = value.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    "localhost".to_string()
}

pub fn embedded_version() -> &'static str {
    option_env!("OPENPATH_EMBEDDED_VERSION").unwrap_or("4.2.1")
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

/// Best-effort system DNS lookup matching the native host diagnostic field.
/// Reserved test TLDs short-circuit to avoid slow NXDOMAIN waits in fixtures.
pub fn resolve_domain_ip(domain: &str) -> Option<String> {
    if std::env::var("OPENPATH_DISABLE_DNS_LOOKUP").ok().as_deref() == Some("1") {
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
        let notifier = openpath_core::ipc_notify::UnixSocketNotifier::new(&paths.control_endpoint);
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
        let system_root = std::env::var("SystemRoot").unwrap_or_else(|_| "C:\\Windows".to_string());
        let executable = Path::new(&system_root)
            .join("System32")
            .join("schtasks.exe");
        let Ok(mut child) = Command::new(executable)
            .args(["/Run", "/TN", task_name])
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

/// Runs the Linux `openpath-update.sh --update` helper with a bounded timeout.
pub fn run_update_script(path: &Path, timeout_ms: u64) -> std::io::Result<UpdateScriptOutcome> {
    let mut child = Command::new(path)
        .arg("--update")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    let stdout_handle = child.stdout.take().map(|mut pipe| {
        std::thread::spawn(move || {
            use std::io::Read;
            let mut buffer = Vec::new();
            let _ = pipe.read_to_end(&mut buffer);
            String::from_utf8_lossy(&buffer).to_string()
        })
    });
    let stderr_handle = child.stderr.take().map(|mut pipe| {
        std::thread::spawn(move || {
            use std::io::Read;
            let mut buffer = Vec::new();
            let _ = pipe.read_to_end(&mut buffer);
            String::from_utf8_lossy(&buffer).to_string()
        })
    });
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
                break None;
            }
        }
    };
    let stdout = stdout_handle
        .and_then(|handle| handle.join().ok())
        .unwrap_or_default();
    let stderr = stderr_handle
        .and_then(|handle| handle.join().ok())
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

#[cfg(test)]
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
}
