//! The service while it owns port 53: DNS server, one actor that applies file
//! and pipe triggers in order, and an independent heartbeat.

use crate::files::{write_atomic, FileProtector, Paths};
use crate::ipc_protocol::{PipeMessage, ReloadCooldown};
use crate::locks::NamedLock;
use crate::log;
use crate::policy_loader::{serves_dns, LoadedPolicy, NetworkInfo, PolicyLoader};
use crate::queue_drainer::{drain_queue, queued_files, seal_applied, DrainSettings};
use arc_swap::ArcSwap;
use openpath_core::time_util::{current_unix_millis, current_unix_seconds, format_utc};
use openpath_dns_forwarder::server::store_policy;
use openpath_dns_forwarder::{
    DnsCacheFlusher, DnsPolicySnapshot, DnsServer, PolicyMode, UpstreamGroup,
};
use serde_json::json;
use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicI64, AtomicU8, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::Notify;
use tokio::task::JoinHandle;

const COALESCE: Duration = Duration::from_millis(50);

const FILES: u8 = 1;
const PIPE_RELOAD: u8 = 2;
const QUEUE: u8 = 4;
const RECOVERY: u8 = 8;

pub trait RecoveryLauncher: Send + Sync {
    /// Starts the captive portal recovery unless it is already running.
    fn launch(&self);
}

#[derive(Clone)]
pub struct Platform {
    pub network: Arc<dyn NetworkInfo>,
    pub protector: Arc<dyn FileProtector>,
    pub flusher: Arc<dyn DnsCacheFlusher>,
    pub writers_lock: Arc<NamedLock>,
    pub recovery: Arc<dyn RecoveryLauncher>,
}

#[derive(Debug, Clone)]
pub struct AgentOptions {
    pub dns_address: SocketAddr,
    pub upstream_port: u16,
    pub heartbeat: Duration,
    pub lock_timeout: Duration,
}

/// Pending work. Flags rather than a queue, so a flood costs nothing.
#[derive(Debug, Default)]
pub struct Triggers {
    pending: AtomicU8,
    wake: Notify,
}

impl Triggers {
    fn raise(&self, flag: u8) {
        self.pending.fetch_or(flag, Ordering::SeqCst);
        self.wake.notify_one();
    }

    pub fn files_changed(&self) {
        self.raise(FILES);
    }

    pub fn queue(&self) {
        self.raise(QUEUE);
    }

    pub fn recovery(&self) {
        self.raise(RECOVERY);
    }

    pub fn dispatch(&self, message: PipeMessage) {
        match message {
            PipeMessage::RuntimeDependencyQueued => self.queue(),
            PipeMessage::CaptivePortalRecoveryQueued => self.recovery(),
            PipeMessage::ReloadDns => self.raise(PIPE_RELOAD),
            PipeMessage::StatusPing => {}
        }
    }
}

struct Applier {
    paths: Paths,
    platform: Platform,
    options: AgentOptions,
    settings: DrainSettings,
    slot: Arc<ArcSwap<DnsPolicySnapshot>>,
    applied_generation: Arc<AtomicI64>,
    started_at: String,
    loader: PolicyLoader,
    fingerprint: String,
    policy_generation: u64,
    inputs: BTreeMap<&'static str, Option<String>>,
    rejected: Vec<&'static str>,
    state: serde_json::Value,
    last_error: String,
}

impl Applier {
    fn load(&mut self) -> LoadedPolicy {
        let loaded = self.loader.load(
            &self.paths,
            self.platform.network.as_ref(),
            self.options.upstream_port,
            current_unix_seconds(),
        );
        if loaded.rejected != self.rejected {
            if !loaded.rejected.is_empty() {
                log::warn(
                    &self.paths.log(),
                    &format!("unreadable inputs ignored: {}", loaded.rejected.join(", ")),
                );
            }
            self.rejected = loaded.rejected.clone();
        }
        loaded
    }

    /// Logs a failure once until it changes or clears.
    fn report(&mut self, error: String) {
        if error != self.last_error {
            log::warn(&self.paths.log(), &error);
            self.last_error = error;
        }
    }

    /// Swaps the snapshot and empties the DNS cache only when the policy
    /// differs from the one being served, whoever asked for the reload.
    fn apply(&mut self, loaded: &LoadedPolicy) {
        let fingerprint = format!("{:?} {}", loaded.config, loaded.overlay_generation);
        if fingerprint != self.fingerprint {
            let snapshot = DnsPolicySnapshot::from_config(&loaded.config);
            if !store_policy(&self.slot, snapshot, self.platform.flusher.as_ref()) {
                log::warn(
                    &self.paths.log(),
                    "could not flush the Windows DNS client cache",
                );
            }
            self.fingerprint = fingerprint;
            self.policy_generation += 1;
        }
        self.inputs.clone_from(&loaded.inputs);
        self.applied_generation
            .store(loaded.overlay_applied, Ordering::SeqCst);
    }

    fn publish(&mut self) {
        let snapshot = self.slot.load();
        let group = match snapshot.mode() {
            PolicyMode::FailOpen => UpstreamGroup::Open,
            PolicyMode::CaptivePortalLimited => UpstreamGroup::Marker,
            PolicyMode::Protected | PolicyMode::StaleFailsafe => UpstreamGroup::Primary,
        };
        let mut upstreams: Vec<String> = snapshot
            .upstreams_for(group)
            .iter()
            .map(ToString::to_string)
            .collect();
        // The two modes that serve the declared portal through its own resolvers.
        if matches!(
            snapshot.mode(),
            PolicyMode::Protected | PolicyMode::StaleFailsafe
        ) {
            for address in snapshot.upstreams_for(UpstreamGroup::Portal) {
                let address = address.to_string();
                if !upstreams.contains(&address) {
                    upstreams.push(address);
                }
            }
        }
        let state = json!({
            "pid": std::process::id(),
            "version": openpath_core::openpath_version(),
            "startedAtUtc": self.started_at,
            "policyGeneration": self.policy_generation,
            "appliedInputs": self.inputs,
            "rejectedInputs": self.rejected,
            "policyMode": snapshot.mode().as_str(),
            "upstreams": upstreams,
            "appliedOverlayGeneration": self.applied_generation.load(Ordering::SeqCst),
            "dnsListening": true,
            "lastWatchdogUtc": null,
            "sseConnected": false,
            "functions": ["dns", "runtime-dependency"],
        });
        if state != self.state {
            match write_atomic(
                &self.paths.agent_state(),
                state.to_string().as_bytes(),
                None,
            ) {
                Ok(()) => self.state = state,
                Err(error) => self.report(format!("agent state not written: {error}")),
            }
        }
    }

    /// One pass. The policy is applied and published first: a script waiting
    /// for that confirmation may be holding the writers mutex.
    async fn cycle(&mut self, triggers: &Triggers) {
        let loaded = self.load();
        self.apply(&loaded);
        self.publish();
        let whitelist_readable = !loaded.rejected.contains(&"whitelist.txt");
        let writable = !loaded.config.classroom_disabled && whitelist_readable;
        let queued = writable && loaded.whitelist_present && !queued_files(&self.paths).is_empty();
        let unsealed = writable && loaded.overlay_applied < loaded.overlay_generation;
        if !queued && !unsealed {
            return;
        }
        let lock = self.platform.writers_lock.clone();
        let acquired = tokio::select! {
            biased;
            guard = lock.acquire(self.options.lock_timeout) => guard,
            () = triggers.wake.notified() => {
                // Something new to apply; come back for the lock afterwards.
                triggers.wake.notify_one();
                return;
            }
        };
        let _guard = match acquired {
            Ok(guard) => guard,
            Err(error) => return self.report(format!("{}: {error}", lock.name())),
        };
        let protector = self.platform.protector.clone();
        match drain_queue(
            &self.paths,
            &self.settings,
            protector.as_ref(),
            current_unix_seconds(),
        ) {
            Ok(outcome) => {
                for line in &outcome.log_lines {
                    log::info(&self.paths.log(), line);
                }
                if outcome.remaining {
                    triggers.queue();
                }
            }
            Err(error) => self.report(format!("queue not drained: {error}")),
        }
        let loaded = self.load();
        self.apply(&loaded);
        // Served and flushed: only now may the native host report `ready`.
        if !loaded.config.classroom_disabled {
            match seal_applied(&self.paths, protector.as_ref(), current_unix_seconds()) {
                Ok(applied) => {
                    self.applied_generation.store(applied, Ordering::SeqCst);
                    self.last_error.clear();
                }
                Err(error) => self.report(format!("overlay not sealed: {error}")),
            }
        }
        // The native host reports `ready` from this file.
        write_heartbeat(
            &self.paths,
            protector.as_ref(),
            self.applied_generation.load(Ordering::SeqCst),
        );
        self.publish();
    }

    async fn run(mut self, triggers: Arc<Triggers>) {
        let mut cooldown = ReloadCooldown::default();
        let mut tick = tokio::time::interval(self.options.heartbeat);
        tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            tokio::select! {
                () = triggers.wake.notified() => tokio::time::sleep(COALESCE).await,
                _ = tick.tick() => {}
            }
            let pending = triggers.pending.swap(0, Ordering::SeqCst);
            if pending & RECOVERY != 0 {
                self.platform.recovery.launch();
            }
            if pending & PIPE_RELOAD != 0 {
                tokio::time::sleep(cooldown.delay(Instant::now())).await;
                cooldown.mark(Instant::now());
            }
            self.cycle(&triggers).await;
        }
    }
}

/// The native host treats a heartbeat older than 10 s as a dead worker.
fn write_heartbeat(paths: &Paths, protector: &dyn FileProtector, applied: i64) {
    let millis = current_unix_millis();
    let state = json!({
        "status": "running",
        "pid": std::process::id(),
        "heartbeatAt": format_utc(current_unix_seconds()),
        "heartbeatEpochMs": millis,
        "appliedGeneration": applied,
    });
    if let Err(error) = write_atomic(
        &paths.worker_state(),
        state.to_string().as_bytes(),
        Some(protector),
    ) {
        log::warn(&paths.log(), &format!("heartbeat not written: {error}"));
    }
}

pub struct RunningAgent {
    pub dns_address: SocketAddr,
    pub upstream_port: u16,
    pub triggers: Arc<Triggers>,
    tasks: Vec<JoinHandle<()>>,
}

impl RunningAgent {
    pub async fn shutdown(self) {
        for task in self.tasks {
            task.abort();
            let _ = task.await;
        }
    }
}

pub struct Agent;

impl Agent {
    /// `None` while Acrylic is the engine: the queue, the worker heartbeat and
    /// the overlay belong to the PowerShell agent, and only the state file
    /// says that this process is alive.
    pub async fn start_if_active(
        paths: Paths,
        platform: Platform,
        options: AgentOptions,
    ) -> Result<Option<RunningAgent>, String> {
        if serves_dns(&paths) {
            return Self::start(paths, platform, options).await.map(Some);
        }
        log::info(&paths.log(), "DNS engine is Acrylic; openpathd is idle");
        let state = json!({
            "pid": std::process::id(),
            "version": openpath_core::openpath_version(),
            "dnsListening": false,
            "functions": ["dns", "runtime-dependency"],
        });
        write_atomic(&paths.agent_state(), state.to_string().as_bytes(), None)
            .map_err(|error| format!("agent state not written: {error}"))?;
        Ok(None)
    }

    /// Fails only when the port cannot be bound.
    pub async fn start(
        paths: Paths,
        platform: Platform,
        options: AgentOptions,
    ) -> Result<RunningAgent, String> {
        let slot = Arc::new(ArcSwap::from_pointee(DnsPolicySnapshot::from_config(
            &Default::default(),
        )));
        let applied_generation = Arc::new(AtomicI64::new(0));
        let mut applier = Applier {
            paths: paths.clone(),
            platform: platform.clone(),
            options: options.clone(),
            settings: DrainSettings::from_env(),
            slot: slot.clone(),
            applied_generation: applied_generation.clone(),
            started_at: format_utc(current_unix_seconds()),
            loader: PolicyLoader::default(),
            fingerprint: String::new(),
            policy_generation: 0,
            inputs: BTreeMap::new(),
            rejected: Vec::new(),
            state: serde_json::Value::Null,
            last_error: String::new(),
        };
        let loaded = applier.load();
        applier.apply(&loaded);
        let server = DnsServer::bind(options.dns_address, slot)
            .await
            .map_err(|error| format!("cannot listen on {}: {error}", options.dns_address))?;
        let dns_address = server.local_addr().map_err(|error| error.to_string())?;
        let server = server.spawn();

        let triggers = Arc::new(Triggers::default());
        applier.cycle(&triggers).await;
        write_heartbeat(
            &paths,
            platform.protector.as_ref(),
            applied_generation.load(Ordering::SeqCst),
        );
        let heartbeat = {
            let period = options.heartbeat;
            tokio::spawn(async move {
                loop {
                    tokio::time::sleep(period).await;
                    write_heartbeat(
                        &paths,
                        platform.protector.as_ref(),
                        applied_generation.load(Ordering::SeqCst),
                    );
                }
            })
        };
        let actor = tokio::spawn(applier.run(triggers.clone()));
        Ok(RunningAgent {
            dns_address,
            upstream_port: options.upstream_port,
            triggers,
            tasks: vec![server, actor, heartbeat],
        })
    }
}
