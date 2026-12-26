#![allow(clippy::unwrap_used, clippy::expect_used)]

use openpathd::locks::{LockError, LockScope, NamedLock, OsMutex};
use std::sync::{Arc, Mutex};
use std::thread::ThreadId;
use std::time::Duration;

/// Records which thread performed each call; `external` simulates another process.
#[derive(Clone, Default)]
struct Probe {
    events: Arc<Mutex<Vec<(&'static str, ThreadId)>>>,
    external: Arc<Mutex<bool>>,
}

struct Fake(Probe);

impl OsMutex for Fake {
    fn acquire(&mut self, timeout: Duration) -> Result<bool, String> {
        let deadline = std::time::Instant::now() + timeout;
        while *self.0.external.lock().unwrap() {
            if std::time::Instant::now() >= deadline {
                return Ok(false);
            }
            std::thread::sleep(Duration::from_millis(2));
        }
        self.0
            .events
            .lock()
            .unwrap()
            .push(("acquire", std::thread::current().id()));
        Ok(true)
    }
    fn release(&mut self) {
        self.0
            .events
            .lock()
            .unwrap()
            .push(("release", std::thread::current().id()));
    }
}

fn lock(rank: u8, probe: &Probe) -> Arc<NamedLock> {
    let probe = probe.clone();
    Arc::new(NamedLock::spawn("Global\\Test", rank, move || {
        Ok(Fake(probe))
    }))
}

fn names(probe: &Probe) -> Vec<&'static str> {
    probe
        .events
        .lock()
        .unwrap()
        .iter()
        .map(|event| event.0)
        .collect()
}

async fn settle() {
    tokio::time::sleep(Duration::from_millis(80)).await;
}

#[tokio::test]
async fn release_happens_on_the_acquiring_thread_even_when_dropped_elsewhere() {
    let probe = Probe::default();
    let guard = lock(1, &probe)
        .acquire(Duration::from_secs(1))
        .await
        .unwrap();
    std::thread::spawn(move || drop(guard)).join().unwrap();
    settle().await;
    let events = probe.events.lock().unwrap().clone();
    assert_eq!(events.len(), 2);
    assert_eq!(events[0].1, events[1].1);
    assert_ne!(events[0].1, std::thread::current().id());
}

#[tokio::test]
async fn two_tasks_serialize_instead_of_reentering() {
    let probe = Probe::default();
    let shared = lock(1, &probe);
    let first = shared.acquire(Duration::from_secs(1)).await.unwrap();
    assert!(matches!(
        shared.acquire(Duration::from_millis(50)).await,
        Err(LockError::Busy)
    ));
    assert_eq!(names(&probe), ["acquire"]);
    drop(first);
    let _second = shared.acquire(Duration::from_secs(1)).await.unwrap();
    assert_eq!(names(&probe), ["acquire", "release", "acquire"]);
}

#[tokio::test]
async fn cancelling_a_waiter_still_releases_the_mutex_once_obtained() {
    let probe = Probe::default();
    let shared = lock(1, &probe);
    *probe.external.lock().unwrap() = true;
    let waiter = {
        let shared = shared.clone();
        tokio::spawn(async move { shared.acquire(Duration::from_secs(5)).await.map(drop) })
    };
    settle().await;
    waiter.abort();
    let _ = waiter.await;
    *probe.external.lock().unwrap() = false;
    settle().await;
    assert_eq!(names(&probe), ["acquire", "release"]);
    let events = probe.events.lock().unwrap().clone();
    assert_eq!(events[0].1, events[1].1);
}

#[tokio::test]
async fn waiting_on_one_mutex_does_not_block_another() {
    let outer_probe = Probe::default();
    let writer_probe = Probe::default();
    let outer = lock(2, &outer_probe);
    let writer = lock(10, &writer_probe);
    *outer_probe.external.lock().unwrap() = true;
    let blocked =
        tokio::spawn(async move { outer.acquire(Duration::from_secs(5)).await.map(drop) });
    settle().await;
    writer.acquire(Duration::from_millis(200)).await.unwrap();
    assert!(!blocked.is_finished());
    blocked.abort();
    *outer_probe.external.lock().unwrap() = false;
}

#[tokio::test]
async fn an_unavailable_os_mutex_is_reported() {
    let broken: NamedLock =
        NamedLock::spawn("Global\\Broken", 1, || Err::<Fake, _>("denied".into()));
    assert!(matches!(
        broken.acquire(Duration::from_millis(100)).await,
        Err(LockError::Unavailable(_))
    ));
}

#[tokio::test]
async fn a_scope_refuses_to_take_locks_out_of_rank_order() {
    let probe = Probe::default();
    let (update, agent) = (lock(2, &probe), lock(1, &probe));
    let mut scope = LockScope::default();
    scope
        .acquire(&update, Duration::from_secs(1))
        .await
        .unwrap();
    assert!(matches!(
        scope.acquire(&agent, Duration::from_secs(1)).await,
        Err(LockError::OrderViolation { .. })
    ));
}

#[test]
fn writers_lock_file_lives_under_data_locks() {
    use openpathd::files::Paths;
    use openpathd::locks::WRITERS_LOCK_FILE;

    let paths = Paths::new(std::path::Path::new("C:\\OpenPath"));
    let expected = paths
        .root
        .join("data")
        .join("locks")
        .join(WRITERS_LOCK_FILE);
    assert_eq!(paths.lock_file(WRITERS_LOCK_FILE), expected);
    assert_eq!(WRITERS_LOCK_FILE, "acrylic-write.lock");
}

#[test]
fn privileged_lock_dir_sddl_allows_only_system_and_administrators() {
    use openpathd::security::PRIVILEGED_LOCK_DIR_SDDL;

    assert!(PRIVILEGED_LOCK_DIR_SDDL.starts_with("D:P"));
    assert!(PRIVILEGED_LOCK_DIR_SDDL.contains("(A;OICI;FA;;;SY)"));
    assert!(PRIVILEGED_LOCK_DIR_SDDL.contains("(A;OICI;FA;;;BA)"));
    assert!(!PRIVILEGED_LOCK_DIR_SDDL.contains(";;;BU)"));
    assert!(!PRIVILEGED_LOCK_DIR_SDDL.contains(";;;WD)"));
}
