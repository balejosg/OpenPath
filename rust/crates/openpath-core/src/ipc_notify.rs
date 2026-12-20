//! Non-blocking push to the local OpenPath agent control channel, ready for
//! the Phase 2 `openpathd` daemon. When the daemon does not exist the caller
//! silently keeps the on-disk queue fallback.

use std::time::Duration;

pub const DEFAULT_NOTIFY_TIMEOUT: Duration = Duration::from_millis(5);
pub const QUEUE_UPDATED_EVENT: &str = "queue-updated";

/// Builds the JSON line written to the control channel.
pub fn queue_updated_payload(kind: &str) -> Vec<u8> {
    let value = serde_json::json!({
        "event": QUEUE_UPDATED_EVENT,
        "kind": kind,
    });
    let mut bytes = serde_json::to_vec(&value).unwrap_or_default();
    bytes.push(b'\n');
    bytes
}

/// Abstraction over the OS control channel (named pipe on Windows, Unix
/// socket on Linux). Implementations must never panic and must stay bounded
/// by the timeout budget.
pub trait LocalDaemonNotifier {
    fn notify(&self, payload: &[u8]) -> bool;
}

/// Best-effort notification; never fails the queue write path.
pub fn try_notify_local_daemon(kind: &str, notifier: &dyn LocalDaemonNotifier) -> bool {
    let payload = queue_updated_payload(kind);
    if payload.is_empty() {
        return false;
    }
    notifier.notify(&payload)
}

#[cfg(unix)]
pub struct UnixSocketNotifier {
    pub path: std::path::PathBuf,
    pub timeout: Duration,
}

#[cfg(unix)]
impl UnixSocketNotifier {
    pub fn new(path: impl Into<std::path::PathBuf>) -> Self {
        Self {
            path: path.into(),
            timeout: DEFAULT_NOTIFY_TIMEOUT,
        }
    }
}

#[cfg(unix)]
impl LocalDaemonNotifier for UnixSocketNotifier {
    fn notify(&self, payload: &[u8]) -> bool {
        use std::io::Write;
        use std::os::unix::net::UnixStream;
        let Ok(mut stream) = UnixStream::connect(&self.path) else {
            return false;
        };
        let _ = stream.set_nonblocking(true);
        let _ = stream.set_write_timeout(Some(self.timeout));
        let mut written = 0usize;
        let deadline = std::time::Instant::now() + self.timeout;
        while written < payload.len() {
            match stream.write(&payload[written..]) {
                Ok(0) => return false,
                Ok(count) => written += count,
                Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => {
                    if std::time::Instant::now() >= deadline {
                        return false;
                    }
                    std::thread::yield_now();
                }
                Err(_) => return false,
            }
        }
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct RecordingNotifier;

    impl LocalDaemonNotifier for RecordingNotifier {
        fn notify(&self, payload: &[u8]) -> bool {
            CAPTURED.with(|cell| *cell.borrow_mut() = payload.to_vec());
            true
        }
    }

    thread_local! {
        static CAPTURED: std::cell::RefCell<Vec<u8>> = const { std::cell::RefCell::new(Vec::new()) };
    }

    #[test]
    fn payload_matches_control_channel_contract() {
        let payload = queue_updated_payload("runtime-dependency");
        let text = String::from_utf8(payload).unwrap();
        assert_eq!(
            text,
            "{\"event\":\"queue-updated\",\"kind\":\"runtime-dependency\"}\n"
        );
    }

    #[test]
    fn notifier_receives_payload() {
        let notifier = RecordingNotifier;
        assert!(try_notify_local_daemon("runtime-dependency", &notifier));
        CAPTURED.with(|cell| {
            let bytes = cell.borrow().clone();
            assert!(String::from_utf8(bytes).unwrap().contains("queue-updated"));
        });
    }
}
