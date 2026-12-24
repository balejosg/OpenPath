#![allow(dead_code)]
use openpath_dns_forwarder::DnsCacheFlusher;
use openpathd::files::{FileProtector, Paths};
use openpathd::locks::{NamedLock, OsMutex, WRITERS_MUTEX};
use openpathd::network::{order_by_route, parse_name_servers};
use openpathd::policy_loader::NetworkInfo;
use openpathd::runtime::{Platform, RecoveryLauncher};
use std::io;
use std::net::{Ipv4Addr, SocketAddr, UdpSocket};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

pub const NOW: i64 = 1_800_000_000; // 2027-01-15T08:00:00Z
pub const UPSTREAM_ANSWER: Ipv4Addr = Ipv4Addr::new(203, 0, 113, 7);

/// Paths under a temporary root that is removed when the test drops it.
pub struct TestRoot(Paths);
impl std::ops::Deref for TestRoot {
    type Target = Paths;
    fn deref(&self) -> &Paths {
        &self.0
    }
}
impl Drop for TestRoot {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0.root);
    }
}

pub fn root(name: &str) -> TestRoot {
    let path = std::env::temp_dir().join(format!("openpathd-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&path);
    std::fs::create_dir_all(path.join("data/runtime-dependency-queue")).unwrap();
    TestRoot(Paths::new(path))
}

/// Writes a data file the way Windows PowerShell 5.1 does: with a UTF-8 BOM.
pub fn put(paths: &Paths, name: &str, text: &str) {
    std::fs::write(paths.data(name), format!("\u{feff}{text}")).unwrap();
}

pub fn baseline(paths: &Paths) {
    put(
        paths,
        "config.json",
        r#"{"primaryDNS":"127.0.0.1","secondaryDNS":"127.0.0.1","whitelistUrl":"https://control.school.org/w/x/whitelist.txt","apiUrl":"https://api.school.org","captivePortalDomains":["portal.school.org"]}"#,
    );
    put(
        paths,
        "whitelist.txt",
        "## WHITELIST\r\nallowed.org\r\n## BLOCKED-SUBDOMAINS\r\nbad.allowed.org\r\n",
    );
}

pub fn queue(paths: &Paths, name: &str, anchor: &str, dependency: &str) {
    put(
        paths,
        &format!("runtime-dependency-queue/{name}.json"),
        // ConvertTo-Json output spans several lines.
        &format!("{{\r\n  \"anchorHost\": \"{anchor}\",\r\n  \"dependencyHost\": \"{dependency}\",\r\n  \"requestType\": \"script\"\r\n}}\r\n"),
    );
}

#[derive(Default)]
pub struct Protector(pub Mutex<Vec<PathBuf>>);
impl FileProtector for Protector {
    fn make_student_readable(&self, path: &Path) -> io::Result<()> {
        self.0.lock().unwrap().push(path.to_path_buf());
        Ok(())
    }
}

pub struct Network(pub Vec<Ipv4Addr>);
impl NetworkInfo for Network {
    fn dhcp_resolvers(&self) -> Vec<Ipv4Addr> {
        self.0.clone()
    }
}

#[derive(Default)]
pub struct Flusher(pub AtomicUsize);
impl DnsCacheFlusher for Flusher {
    fn flush(&self) -> bool {
        self.0.fetch_add(1, Ordering::SeqCst);
        true
    }
}

#[derive(Default)]
pub struct Recovery(pub AtomicUsize);
impl RecoveryLauncher for Recovery {
    fn launch(&self) {
        self.0.fetch_add(1, Ordering::SeqCst);
    }
}

/// The writers mutex; `held` simulates a PowerShell writer owning it.
pub struct FakeMutex(pub Arc<AtomicBool>);
impl OsMutex for FakeMutex {
    fn acquire(&mut self, timeout: Duration) -> Result<bool, String> {
        let deadline = std::time::Instant::now() + timeout;
        while self.0.load(Ordering::SeqCst) {
            if std::time::Instant::now() >= deadline {
                return Ok(false);
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        Ok(true)
    }
    fn release(&mut self) {}
}

pub struct Fixture {
    pub protector: Arc<Protector>,
    pub flusher: Arc<Flusher>,
    pub recovery: Arc<Recovery>,
    pub writer_held: Arc<AtomicBool>,
}

pub fn platform() -> (Platform, Fixture) {
    let fixture = Fixture {
        protector: Arc::default(),
        flusher: Arc::default(),
        recovery: Arc::default(),
        writer_held: Arc::default(),
    };
    let held = fixture.writer_held.clone();
    let platform = Platform {
        network: Arc::new(Network(Vec::new())),
        protector: fixture.protector.clone(),
        flusher: fixture.flusher.clone(),
        recovery: fixture.recovery.clone(),
        writers_lock: Arc::new(NamedLock::spawn(
            WRITERS_MUTEX.0,
            WRITERS_MUTEX.1,
            move || Ok(FakeMutex(held)),
        )),
    };
    (platform, fixture)
}

fn read_name(packet: &[u8]) -> usize {
    let mut offset = 12;
    while packet[offset] != 0 {
        offset += usize::from(packet[offset]) + 1;
    }
    offset + 5
}

/// An upstream that answers every query with [`UPSTREAM_ANSWER`].
pub fn upstream() -> u16 {
    let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
    let port = socket.local_addr().unwrap().port();
    std::thread::spawn(move || {
        let mut buffer = [0u8; 4096];
        while let Ok((length, peer)) = socket.recv_from(&mut buffer) {
            let mut reply = buffer[..read_name(&buffer[..length])].to_vec();
            reply[2] = 0x81;
            reply[3] = 0x80;
            reply[7] = 1;
            reply[8..12].fill(0);
            reply.extend_from_slice(&[0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4]);
            reply.extend_from_slice(&UPSTREAM_ANSWER.octets());
            let _ = socket.send_to(&reply, peer);
        }
    });
    port
}

/// Returns the response code of an `A` query.
pub fn ask(server: SocketAddr, name: &str) -> u8 {
    let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
    socket
        .set_read_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    let mut query = vec![0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
    for label in name.split('.') {
        query.push(label.len() as u8);
        query.extend_from_slice(label.as_bytes());
    }
    query.extend_from_slice(&[0, 0, 1, 0, 1]);
    socket.send_to(&query, server).unwrap();
    let mut buffer = [0u8; 4096];
    socket.recv(&mut buffer).unwrap();
    buffer[3] & 0x0f
}

pub fn sha256(bytes: &[u8]) -> String {
    use sha2::Digest;
    sha2::Sha256::digest(bytes)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect()
}

/// Resolvers that change while the agent runs.
#[derive(Default)]
pub struct Roaming(pub Mutex<Vec<Ipv4Addr>>);
impl NetworkInfo for Roaming {
    fn dhcp_resolvers(&self) -> Vec<Ipv4Addr> {
        self.0.lock().unwrap().clone()
    }
}

/// The `DhcpNameServer` of every interface the registry remembers and the
/// interfaces that hold a default route, ordered as the Windows service does.
pub struct Interfaces {
    pub resolvers: Vec<(&'static str, &'static str)>,
    pub routes: Mutex<Vec<&'static str>>,
}

pub fn interfaces(
    resolvers: &[(&'static str, &'static str)],
    routes: &[&'static str],
) -> Interfaces {
    Interfaces {
        resolvers: resolvers.to_vec(),
        routes: Mutex::new(routes.to_vec()),
    }
}

impl NetworkInfo for Interfaces {
    fn dhcp_resolvers(&self) -> Vec<Ipv4Addr> {
        let interfaces: Vec<(String, Vec<Ipv4Addr>)> = self
            .resolvers
            .iter()
            .map(|(name, value)| (name.to_string(), parse_name_servers(value)))
            .collect();
        let routes: Vec<String> = self
            .routes
            .lock()
            .unwrap()
            .iter()
            .map(ToString::to_string)
            .collect();
        order_by_route(&interfaces, &routes)
    }
}
