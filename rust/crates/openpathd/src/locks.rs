//! Machine-wide locks shared with `EndpointLocks.ps1`.
//!
//! Each privileged lock is backed by an exclusive file handle (`share_mode(0)`)
//! under `<OpenPathRoot>\data\locks\` with a SYSTEM/Administrators-only DACL.
//! To keep acquisition/release semantics uniform across tokio tasks, each lock
//! runs on its own dedicated OS thread serialized by a `tokio::sync::Mutex`.

use std::sync::{mpsc, Arc};
use std::time::{Duration, Instant};
use tokio::sync::{oneshot, Mutex, OwnedMutexGuard};

pub const AGENT_UPDATE_MUTEX: (&str, u8) = ("Global\\OpenPathAgentUpdateLock", 1);
pub const UPDATE_CYCLE_MUTEX: (&str, u8) = ("Global\\OpenPathUpdateLock", 2);
/// Innermost lock: protects `whitelist.txt`, the overlay and fail-open markers.
pub const WRITERS_MUTEX: (&str, u8) = ("Global\\OpenPathAcrylicWriteLock", 10);
pub const WRITERS_LOCK_FILE: &str = "acrylic-write.lock";
/// Outer lock, only ever tried without waiting.
pub const NATIVE_HOST_ENSURE_MUTEX: (&str, u8) = ("Global\\OpenPathNativeHostEnsureLock", 0);

/// One OS mutex. Every method is called on the same dedicated thread.
pub trait OsMutex {
    /// `Ok(false)` when the timeout expired. An abandoned mutex counts as held.
    fn acquire(&mut self, timeout: Duration) -> Result<bool, String>;
    fn release(&mut self);
}

#[derive(Debug)]
pub enum LockError {
    Busy,
    Unavailable(String),
    OrderViolation { held: u8, requested: u8 },
}

impl std::fmt::Display for LockError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Busy => write!(formatter, "mutex busy"),
            Self::Unavailable(error) => write!(formatter, "mutex unavailable: {error}"),
            Self::OrderViolation { held, requested } => {
                write!(
                    formatter,
                    "lock rank {requested} requested while holding {held}"
                )
            }
        }
    }
}

enum Command {
    Acquire {
        deadline: Instant,
        serial: OwnedMutexGuard<()>,
        commands: mpsc::Sender<Command>,
        reply: oneshot::Sender<Result<LockGuard, LockError>>,
    },
    Release(OwnedMutexGuard<()>),
}

/// Releases on the owning thread when dropped, wherever that happens.
pub struct LockGuard {
    release: Option<(mpsc::Sender<Command>, OwnedMutexGuard<()>)>,
}

impl std::fmt::Debug for LockGuard {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("LockGuard")
    }
}

impl Drop for LockGuard {
    fn drop(&mut self) {
        if let Some((commands, serial)) = self.release.take() {
            let _ = commands.send(Command::Release(serial));
        }
    }
}

fn serve<M: OsMutex>(mut mutex: Result<M, String>, inbox: mpsc::Receiver<Command>) {
    // Ends when the lock and every guard (each holds a sender) are gone.
    while let Ok(command) = inbox.recv() {
        match command {
            Command::Release(serial) => {
                if let Ok(mutex) = mutex.as_mut() {
                    mutex.release();
                }
                drop(serial);
            }
            Command::Acquire {
                deadline,
                serial,
                commands,
                reply,
            } => {
                let outcome = match mutex.as_mut() {
                    Err(error) => Err(LockError::Unavailable(error.clone())),
                    Ok(mutex) => {
                        let remaining = deadline.saturating_duration_since(Instant::now());
                        match mutex.acquire(remaining) {
                            // A caller that stopped waiting drops the guard,
                            // which queues the release on this thread.
                            Ok(true) => Ok(LockGuard {
                                release: Some((commands, serial)),
                            }),
                            Ok(false) => Err(LockError::Busy),
                            Err(error) => Err(LockError::Unavailable(error)),
                        }
                    }
                };
                let _ = reply.send(outcome);
            }
        }
    }
}

pub struct NamedLock {
    name: String,
    rank: u8,
    serial: Arc<Mutex<()>>,
    commands: mpsc::Sender<Command>,
}

impl NamedLock {
    pub fn spawn<M, F>(name: &str, rank: u8, open: F) -> Self
    where
        M: OsMutex,
        F: FnOnce() -> Result<M, String> + Send + 'static,
    {
        let (commands, inbox) = mpsc::channel();
        std::thread::spawn(move || serve(open(), inbox));
        Self {
            name: name.to_string(),
            rank,
            serial: Arc::new(Mutex::new(())),
            commands,
        }
    }

    pub fn name(&self) -> &str {
        &self.name
    }

    pub async fn acquire(&self, timeout: Duration) -> Result<LockGuard, LockError> {
        let deadline = Instant::now() + timeout;
        let serial = tokio::time::timeout(timeout, self.serial.clone().lock_owned())
            .await
            .map_err(|_| LockError::Busy)?;
        let (reply, answer) = oneshot::channel();
        let stopped = || LockError::Unavailable("lock thread stopped".to_string());
        self.commands
            .send(Command::Acquire {
                deadline,
                serial,
                commands: self.commands.clone(),
                reply,
            })
            .map_err(|_| stopped())?;
        answer.await.map_err(|_| stopped())?
    }
}

/// Locks held by one operation; enforces the rank order between them.
#[derive(Debug, Default)]
pub struct LockScope {
    held: Vec<(u8, LockGuard)>,
}

impl LockScope {
    pub async fn acquire(&mut self, lock: &NamedLock, timeout: Duration) -> Result<(), LockError> {
        if let Some(held) = self.held.iter().map(|(rank, _)| *rank).max() {
            if lock.rank <= held {
                return Err(LockError::OrderViolation {
                    held,
                    requested: lock.rank,
                });
            }
        }
        let guard = lock.acquire(timeout).await?;
        self.held.push((lock.rank, guard));
        Ok(())
    }
}

impl Drop for LockScope {
    fn drop(&mut self) {
        while self.held.pop().is_some() {}
    }
}
