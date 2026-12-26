//! Windows wiring: the real platform, the pipe pool, the directory watchers
//! and the process modes that run the agent.

use crate::ffi::file_lock::FileLock;
use crate::files::{FileProtector, Paths};
use crate::ipc_protocol::{parse_message, LineFramer, PipeMessage};
use crate::locks::{NamedLock, WRITERS_LOCK_FILE, WRITERS_MUTEX};
use crate::log;
use crate::policy_loader::NetworkInfo;
use crate::runtime::{Agent, AgentOptions, Platform, RecoveryLauncher, Triggers};
use crate::security::{PIPE_SDDL, STUDENT_READABLE_FILE_SDDL};
use crate::watch::is_policy_input;
use openpath_core::captive_portal::RECOVERY_TASK_NAME;
use openpath_dns_forwarder::DnsCacheFlusher;
use std::io;
use std::net::{Ipv4Addr, SocketAddr};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::AsyncReadExt;
use tokio::net::windows::named_pipe::NamedPipeServer;
use tokio::sync::{OwnedSemaphorePermit, Semaphore};
use tokio::task::JoinSet;

pub const PIPE_NAME: &str = r"\\.\pipe\OpenPathAgentControl";
const PIPE_LISTENING: usize = 8;
const PIPE_MAX_READERS: usize = 56;
const PIPE_READ_DEADLINE: Duration = Duration::from_secs(2);
/// ERROR_NO_DATA: the client wrote and closed before the accept.
const CLIENT_ALREADY_GONE: i32 = 232;

pub struct Win32Network;

impl NetworkInfo for Win32Network {
    fn dhcp_resolvers(&self) -> Vec<Ipv4Addr> {
        crate::ffi::network::dhcp_resolvers()
    }
}

struct Protector;

impl FileProtector for Protector {
    fn make_student_readable(&self, path: &Path) -> io::Result<()> {
        crate::ffi::file_acl::set_protected_dacl(path, STUDENT_READABLE_FILE_SDDL)
    }
}

struct Flusher;

impl DnsCacheFlusher for Flusher {
    fn flush(&self) -> bool {
        crate::ffi::dns_cache::flush_resolver_cache()
    }
}

/// Runs the on-demand recovery task: the task scheduler ignores the request
/// while it is running, also when the native host started it.
struct RecoveryTask;

impl RecoveryLauncher for RecoveryTask {
    fn launch(&self) {
        let system_root = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".to_string());
        let spawned = std::process::Command::new(
            Path::new(&system_root)
                .join("System32")
                .join("schtasks.exe"),
        )
        .args(["/Run", "/TN", RECOVERY_TASK_NAME])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn();
        if let Ok(mut child) = spawned {
            std::thread::spawn(move || child.wait());
        }
    }
}

fn platform(paths: &Paths) -> Platform {
    let (name, rank) = WRITERS_MUTEX;
    let lock_path = paths.lock_file(WRITERS_LOCK_FILE);
    Platform {
        network: Arc::new(Win32Network),
        protector: Arc::new(Protector),
        flusher: Arc::new(Flusher),
        recovery: Arc::new(RecoveryTask),
        writers_lock: Arc::new(NamedLock::spawn(name, rank, move || {
            FileLock::open(lock_path)
        })),
    }
}

type OnMessage = Arc<dyn Fn(PipeMessage) + Send + Sync>;

/// Claims the pipe name. A squatter keeps it until it goes away; the service
/// keeps serving DNS and the queue watcher meanwhile.
async fn first_instance(log_path: &Path) -> NamedPipeServer {
    let mut delay = Duration::from_secs(1);
    loop {
        match crate::ffi::pipe_dacl::create_instance(PIPE_NAME, PIPE_SDDL, true) {
            Ok(server) => return server,
            Err(error) => log::write(
                log_path,
                "ERROR",
                &format!("cannot claim {PIPE_NAME} (possible pipe squatting): {error}"),
            ),
        }
        tokio::time::sleep(delay).await;
        delay = (delay * 2).min(Duration::from_secs(30));
    }
}

async fn next_instance(log_path: &Path) -> NamedPipeServer {
    loop {
        match crate::ffi::pipe_dacl::create_instance(PIPE_NAME, PIPE_SDDL, false) {
            Ok(server) => return server,
            Err(error) => log::warn(log_path, &format!("pipe instance not created: {error}")),
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
}

/// One of the `PIPE_LISTENING` waiting instances. It replaces itself as soon
/// as a client connects, before anything is read, so a burst of clients does
/// not find the pipe busy.
async fn accept(
    mut server: NamedPipeServer,
    log_path: std::path::PathBuf,
    readers: Arc<Semaphore>,
    on_message: OnMessage,
) {
    loop {
        let connected = server.connect().await;
        let client = std::mem::replace(&mut server, next_instance(&log_path).await);
        if connected.is_err_and(|error| error.raw_os_error() != Some(CLIENT_ALREADY_GONE)) {
            continue;
        }
        let Ok(permit) = readers.clone().acquire_owned().await else {
            return;
        };
        tokio::spawn(read_client(client, permit, on_message.clone()));
    }
}

async fn serve_pipe(log_path: std::path::PathBuf, on_message: OnMessage) {
    let readers = Arc::new(Semaphore::new(PIPE_MAX_READERS));
    let first = first_instance(&log_path).await;
    // Dropped with this task, which aborts the acceptors.
    let mut acceptors = JoinSet::new();
    acceptors.spawn(accept(
        first,
        log_path.clone(),
        readers.clone(),
        on_message.clone(),
    ));
    for _ in 1..PIPE_LISTENING {
        let server = next_instance(&log_path).await;
        acceptors.spawn(accept(
            server,
            log_path.clone(),
            readers.clone(),
            on_message.clone(),
        ));
    }
    while acceptors.join_next().await.is_some() {}
}

async fn read_client(
    mut client: NamedPipeServer,
    _permit: OwnedSemaphorePermit,
    on_message: OnMessage,
) {
    let mut framer = LineFramer::default();
    let mut chunk = [0u8; 4096];
    let _ = tokio::time::timeout(PIPE_READ_DEADLINE, async {
        while let Ok(read) = client.read(&mut chunk).await {
            if read == 0 {
                break;
            }
            for line in framer.push(&chunk[..read]) {
                if let Some(message) = parse_message(&line) {
                    on_message(message);
                }
            }
        }
    })
    .await;
}

fn watch(paths: &Paths, directory: &Path, on_change: impl Fn(Option<&str>) + Send + 'static) {
    let watched = std::fs::create_dir_all(directory)
        .and_then(|()| crate::ffi::dir_watch::watch(directory, on_change));
    // The periodic pass still converges without the watcher.
    if let Err(error) = watched {
        log::warn(
            &paths.log(),
            &format!("not watching {}: {error}", directory.display()),
        );
    }
}

fn watch_inputs(paths: &Paths, triggers: &Arc<Triggers>) {
    let files = triggers.clone();
    watch(paths, &paths.root.join("data"), move |name| {
        if name.is_none_or(is_policy_input) {
            files.files_changed();
        }
    });
    let queue = triggers.clone();
    watch(paths, &paths.dependency_queue(), move |_| queue.queue());
    let recovery = triggers.clone();
    watch(paths, &paths.recovery_queue(), move |_| recovery.recovery());
}

/// Prints from its own thread: a slow console must not delay the pipe readers.
fn message_echo() -> std::sync::mpsc::Sender<PipeMessage> {
    let (sender, receiver) = std::sync::mpsc::channel::<PipeMessage>();
    std::thread::spawn(move || {
        for message in receiver {
            println!("pipe message: {message:?}");
        }
    });
    sender
}

/// Runs until `stop` resolves. Without port 53 (Acrylic is the engine) the
/// process only stays alive, leaving queue and heartbeat to the worker.
pub async fn run(
    paths: Paths,
    dns_address: SocketAddr,
    echo_messages: bool,
    stop: impl std::future::Future<Output = ()>,
    ready: impl FnOnce(),
) -> Result<(), String> {
    let options = AgentOptions {
        dns_address,
        upstream_port: 53,
        heartbeat: Duration::from_secs(2),
        lock_timeout: Duration::from_secs(5),
    };
    let started = Agent::start_if_active(paths.clone(), platform(&paths), options)
        .await
        .inspect_err(|error| log::write(&paths.log(), "ERROR", error))?;
    let Some(agent) = started else {
        ready();
        stop.await;
        return Ok(());
    };
    log::info(
        &paths.log(),
        &format!(
            "openpathd {} listening on {}",
            openpath_core::openpath_version(),
            agent.dns_address
        ),
    );
    watch_inputs(&paths, &agent.triggers);
    let triggers = agent.triggers.clone();
    let echo = echo_messages.then(message_echo);
    let pipe = tokio::spawn(serve_pipe(
        paths.log(),
        Arc::new(move |message| {
            if let Some(echo) = &echo {
                let _ = echo.send(message);
            }
            triggers.dispatch(message);
        }),
    ));
    // Anything queued while the service was down.
    agent.triggers.queue();
    ready();
    if echo_messages {
        println!("listening {}", agent.dns_address);
    }
    stop.await;
    pipe.abort();
    agent.shutdown().await;
    log::info(&paths.log(), "openpathd stopped");
    Ok(())
}
