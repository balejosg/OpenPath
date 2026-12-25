use crate::logging::Logger;
use crate::paths::{
    conf_switch_on, config_switch_on, file_modified_seconds, file_mtime_seconds, read_bytes_shared,
    read_etc_conf, read_json_object, read_native_state, read_text_shared, read_whitelist_sections,
    HostPaths,
};
use crate::platform;
use openpath_core::captive_portal::{
    invalid_host_response, is_valid_request_id, linux_portal_marker_active, marker_summary,
    parse_active_marker, recent_success_response, recovery_hosts, recovery_request_payload,
    ACTION_RECOVER, RECENT_SUCCESS_SECONDS, RECOVERY_TASK_NAME,
};
use openpath_core::diagnostics::{
    is_chatty_action, sanitize_diagnostic_events, ChattyAggregator, DiagnosticsRateLimiter,
};
use openpath_core::domains::{
    host_matches_any, is_loopback_host, normalize_runtime_dependency_host as normalize_host,
    policy_blocked_subdomain_matches, protected_hosts_for, url_host, valid_check_domains,
    whitelist_set_covers,
};
use openpath_core::overlay::{
    entry_is_ready, entry_state, entry_state as overlay_entry_state, OverlayDocument,
};
use openpath_core::policy::{
    embedded_only, linux_policy_version, local_content_verdict,
    windows_policy_version_with_markers, DecisionKind, GuardSuspension, PolicySnapshot,
    PreparedPolicy,
};
use openpath_core::runtime_dependency::{
    has_sensitive_field, normalize_message_host, parse_mode, queue_request_payload,
    resolve_candidate, CandidateInputs, CandidateResolution, RuntimeDependencyMode,
    ACTION_ALLOW_LOCAL, ACTION_ALLOW_LOCAL_BATCH, ACTION_CHECK_LOCAL,
    RUNTIME_DEPENDENCY_BATCH_LIMIT, RUNTIME_DEPENDENCY_SOURCE,
};
use openpath_core::time_util::{current_unix_seconds, format_utc, parse_iso8601_utc};
use openpath_core::whitelist::{has_loopback_rule, section_hash, WhitelistSections};
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::fs::{self, OpenOptions};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

const MAX_MESSAGE_BYTES: usize = 1_048_576;
const PROTOCOL_VERSION: u16 = 2;
const MAX_DOMAINS: usize = 50;
const LOG_MAX_MESSAGE_COUNT_PROFILE_TRIGGER: u64 = 10;

// ---------------------------------------------------------------------------
// Framed stdio transport
// ---------------------------------------------------------------------------

struct FrameReader<R: Read> {
    reader: R,
    prefetched: Vec<u8>,
    prefetched_index: usize,
    preamble_checked: bool,
}

enum FrameOutcome {
    Message(Value),
    Malformed(String),
    Closed(StopReason),
}

enum StopReason {
    StdinEof,
    InvalidLength([u8; 4]),
    PayloadEof,
}

impl<R: Read> FrameReader<R> {
    fn new(reader: R) -> Self {
        Self {
            reader,
            prefetched: Vec::new(),
            prefetched_index: 0,
            preamble_checked: false,
        }
    }

    fn read_some(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if self.prefetched_index < self.prefetched.len() {
            let available = self.prefetched.len() - self.prefetched_index;
            let take = available.min(buffer.len());
            buffer[..take].copy_from_slice(
                &self.prefetched[self.prefetched_index..self.prefetched_index + take],
            );
            self.prefetched_index += take;
            if self.prefetched_index >= self.prefetched.len() {
                self.prefetched.clear();
                self.prefetched_index = 0;
            }
            return Ok(take);
        }
        loop {
            match self.reader.read(buffer) {
                Ok(count) => return Ok(count),
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            }
        }
    }

    fn fill_exact(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        let mut offset = 0usize;
        while offset < buffer.len() {
            let count = self.read_some(&mut buffer[offset..])?;
            if count == 0 {
                break;
            }
            offset += count;
        }
        Ok(offset)
    }

    fn ensure_preamble(&mut self) -> Option<StopReason> {
        if self.preamble_checked {
            return None;
        }
        self.preamble_checked = true;
        let mut prefix = [0u8; 3];
        let filled = self.fill_exact(&mut prefix).unwrap_or_default();
        if filled < 3 {
            return Some(StopReason::StdinEof);
        }
        if !(prefix[0] == 0xEF && prefix[1] == 0xBB && prefix[2] == 0xBF) {
            self.prefetched = prefix.to_vec();
            self.prefetched_index = 0;
        }
        None
    }

    fn next_frame(&mut self) -> FrameOutcome {
        if let Some(reason) = self.ensure_preamble() {
            return FrameOutcome::Closed(reason);
        }
        let mut length_buffer = [0u8; 4];
        let filled = self.fill_exact(&mut length_buffer).unwrap_or_default();
        if filled < 4 {
            return FrameOutcome::Closed(StopReason::StdinEof);
        }
        let length = i32::from_le_bytes(length_buffer);
        if length <= 0 || length as usize > MAX_MESSAGE_BYTES {
            return FrameOutcome::Closed(StopReason::InvalidLength(length_buffer));
        }
        let length = length as usize;
        let mut payload = vec![0u8; length];
        let read = match self.fill_exact(&mut payload) {
            Ok(count) => count,
            Err(_) => return FrameOutcome::Closed(StopReason::PayloadEof),
        };
        if read < length {
            return FrameOutcome::Closed(StopReason::PayloadEof);
        }
        let text = match std::str::from_utf8(&payload) {
            Ok(text) => text,
            Err(_) => return FrameOutcome::Malformed("invalid-utf8".to_string()),
        };
        let text = text.strip_prefix('\u{FEFF}').unwrap_or(text);
        match serde_json::from_str::<Value>(text) {
            Ok(value) => FrameOutcome::Message(value),
            Err(error) => FrameOutcome::Malformed(error.to_string()),
        }
    }
}

fn write_frame<W: Write>(writer: &mut W, value: &Value) -> io::Result<()> {
    let bytes = serde_json::to_vec(value)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
    let length = u32::try_from(bytes.len())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "frame too large"))?;
    writer.write_all(&length.to_le_bytes())?;
    writer.write_all(&bytes)?;
    writer.flush()
}

// ---------------------------------------------------------------------------
// Host state
// ---------------------------------------------------------------------------

struct LoadedPolicy {
    snapshot: PolicySnapshot,
    known: bool,
    version: String,
    sections: WhitelistSections,
}

struct TaskOutcome {
    success: bool,
    result: Value,
    update_trigger_ms: i64,
    update_wait_ms: i64,
    elapsed_ms: i64,
    fast_path: bool,
    fallback: bool,
    worker: bool,
    task_name: String,
}

impl TaskOutcome {
    fn from_result(result: Value, elapsed_ms: i64) -> Self {
        let success = result
            .get("success")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let update_trigger_ms = result
            .get("updateTriggerMs")
            .and_then(Value::as_i64)
            .unwrap_or(0);
        let update_wait_ms = result
            .get("updateWaitMs")
            .and_then(Value::as_i64)
            .unwrap_or(0);
        let elapsed_from_result = result
            .get("elapsedMs")
            .and_then(Value::as_i64)
            .unwrap_or(elapsed_ms);
        let fast_path = result
            .get("runtimeDependencyFastPath")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let fallback = result
            .get("runtimeDependencyFallback")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let worker = result
            .get("runtimeDependencyWorker")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let task_name = result
            .get("updateTaskName")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        Self {
            success,
            result,
            update_trigger_ms,
            update_wait_ms,
            elapsed_ms: elapsed_from_result,
            fast_path,
            fallback,
            worker,
            task_name,
        }
    }
}

struct Host {
    paths: HostPaths,
    logger: Logger,
    diagnostics_limiter: DiagnosticsRateLimiter,
    chatty: ChattyAggregator,
    diagnostics_first_logged: bool,
    dependency_ready_state: HashMap<String, bool>,
    stdin_stop_logged: bool,
    message_count: u64,
    process_started: Instant,
    startup_ping_ms: Option<u128>,
    startup_first_enqueue_ms: Option<i64>,
    startup_first_enqueue_at_ms: Option<u128>,
    startup_profile_written: bool,
    portal_probe_cache: HashMap<String, (Instant, String)>,
    #[cfg(test)]
    portal_probe_override: Option<String>,
    #[cfg(test)]
    portal_probe_calls: u32,
}

pub fn run_native_host() -> i32 {
    let process_started = Instant::now();
    let paths = HostPaths::discover();
    let logger = Logger::new(paths.log_path.clone());
    logger.write(&format!(
        "Native host initialization completed pid={} log={}",
        std::process::id(),
        paths.log_path.display()
    ));
    let mut host = Host {
        paths,
        logger,
        diagnostics_limiter: DiagnosticsRateLimiter::new(current_unix_seconds()),
        chatty: ChattyAggregator::new(),
        diagnostics_first_logged: false,
        dependency_ready_state: HashMap::new(),
        stdin_stop_logged: false,
        message_count: 0,
        process_started,
        startup_ping_ms: None,
        startup_first_enqueue_ms: None,
        startup_first_enqueue_at_ms: None,
        startup_profile_written: false,
        portal_probe_cache: HashMap::new(),
        #[cfg(test)]
        portal_probe_override: None,
        #[cfg(test)]
        portal_probe_calls: 0,
    };
    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut reader = FrameReader::new(stdin.lock());
    let mut writer = stdout.lock();
    loop {
        match reader.next_frame() {
            FrameOutcome::Closed(reason) => {
                host.log_stdin_stop(reason);
                break;
            }
            FrameOutcome::Malformed(error) => {
                host.logger
                    .write(&format!("Fatal protocol error: {}", error));
                let response = json!({
                    "success": false,
                    "error": error,
                });
                if write_frame(&mut writer, &response).is_err() {
                    break;
                }
            }
            FrameOutcome::Message(message) => {
                host.message_count += 1;
                let action = action_of(&message);
                if !is_chatty_action(&action) {
                    host.logger.log_stage(
                        "message-received",
                        &[],
                        0,
                        &[
                            ("action".to_string(), action.clone()),
                            ("index".to_string(), host.message_count.to_string()),
                        ],
                    );
                }
                let started = Instant::now();
                let response = host.handle_message(&message);
                if write_frame(&mut writer, &response).is_err() {
                    break;
                }
                if is_chatty_action(&action) {
                    if let Some(summary) = host.chatty.record(&action, current_unix_seconds()) {
                        host.logger.log_stage(
                            "chatty-aggregate",
                            &[],
                            0,
                            &[
                                ("action".to_string(), summary.action),
                                ("count".to_string(), summary.count.to_string()),
                                (
                                    "windowSeconds".to_string(),
                                    summary.window_seconds.to_string(),
                                ),
                            ],
                        );
                    }
                } else {
                    host.logger.log_stage(
                        "response-sent",
                        &[],
                        0,
                        &[
                            ("action".to_string(), action.clone()),
                            ("index".to_string(), host.message_count.to_string()),
                            (
                                "totalMs".to_string(),
                                started.elapsed().as_millis().to_string(),
                            ),
                        ],
                    );
                }
                host.record_startup_milestones(&action, started.elapsed().as_millis() as i64);
            }
        }
    }
    host.write_startup_profile();
    host.logger.write(&format!(
        "Native host process exiting pid={}",
        std::process::id()
    ));
    0
}

fn action_of(message: &Value) -> String {
    match message.get("action") {
        Some(Value::String(value)) => value.clone(),
        Some(Value::Null) | None => String::new(),
        Some(Value::Bool(value)) => {
            if *value {
                "True".to_string()
            } else {
                "False".to_string()
            }
        }
        Some(Value::Number(number)) => number.to_string(),
        _ => String::new(),
    }
}

impl Host {
    fn log_stdin_stop(&mut self, reason: StopReason) {
        if self.stdin_stop_logged {
            return;
        }
        self.stdin_stop_logged = true;
        let line = match reason {
            StopReason::StdinEof => "Native host stdin read stopped: reason=stdin-eof".to_string(),
            StopReason::PayloadEof => {
                "Native host stdin read stopped: reason=payload-eof".to_string()
            }
            StopReason::InvalidLength(header) => format!(
                "Native host stdin read stopped: reason=invalid-frame-length header={}",
                header
                    .iter()
                    .map(|byte| format!("{:02x}", byte))
                    .collect::<String>()
            ),
        };
        self.logger.write(&line);
    }

    fn record_startup_milestones(&mut self, action: &str, elapsed_ms: i64) {
        if self.startup_profile_written {
            return;
        }
        if action == "ping" && self.startup_ping_ms.is_none() {
            self.startup_ping_ms = Some(self.process_started.elapsed().as_millis());
        }
        if matches!(
            action,
            "allow-local-runtime-dependency" | "allow-local-runtime-dependency-batch"
        ) && self.startup_first_enqueue_ms.is_none()
        {
            self.startup_first_enqueue_ms = Some(elapsed_ms);
            self.startup_first_enqueue_at_ms = Some(self.process_started.elapsed().as_millis());
        }
        let milestones_closed = self.startup_first_enqueue_ms.is_some()
            || self.message_count >= LOG_MAX_MESSAGE_COUNT_PROFILE_TRIGGER;
        if self.startup_ping_ms.is_some() && milestones_closed {
            self.write_startup_profile();
        }
    }

    fn write_startup_profile(&mut self) {
        if self.startup_profile_written {
            return;
        }
        self.startup_profile_written = true;
        let ping_ms = self.startup_ping_ms.unwrap_or(0);
        let first_enqueue_ms = self
            .startup_first_enqueue_ms
            .map(|value| value.to_string())
            .unwrap_or_else(|| "-1".to_string());
        let first_enqueue_at_ms = self
            .startup_first_enqueue_at_ms
            .map(|value| value.to_string())
            .unwrap_or_else(|| "-1".to_string());
        self.logger.log_stage(
            "startup-profile",
            &[],
            0,
            &[
                ("processToScriptMs".to_string(), "0".to_string()),
                ("pingMs".to_string(), ping_ms.to_string()),
                ("firstEnqueueMs".to_string(), first_enqueue_ms),
                ("firstEnqueueAtMs".to_string(), first_enqueue_at_ms),
            ],
        );
    }

    fn state(&self) -> Map<String, Value> {
        read_native_state(&self.paths)
    }

    fn state_string(&self, state: &Map<String, Value>, key: &str) -> String {
        state
            .get(key)
            .and_then(Value::as_str)
            .map(|value| value.trim().to_string())
            .unwrap_or_default()
    }

    fn machine_name(&self, state: &Map<String, Value>) -> String {
        let name = self.state_string(state, "machineName");
        if !name.is_empty() {
            name
        } else {
            platform::hostname()
        }
    }

    fn whitelist_url(&self, state: &Map<String, Value>) -> String {
        let from_state = self.state_string(state, "whitelistUrl");
        if !from_state.is_empty() {
            return from_state;
        }
        if !cfg!(windows) {
            return read_etc_conf(&self.paths, "whitelist-url.conf");
        }
        String::new()
    }

    fn api_url(&self, state: &Map<String, Value>) -> String {
        let request_url = self.state_string(state, "requestApiUrl");
        let api_url = if !request_url.is_empty() {
            request_url
        } else {
            self.state_string(state, "apiUrl")
        };
        let raw = if !api_url.is_empty() {
            api_url
        } else if !cfg!(windows) {
            read_etc_conf(&self.paths, "api-url.conf")
        } else {
            String::new()
        };
        raw.trim_end_matches('/').to_string()
    }

    /// The token for student requests: the server's limited `requestToken` when
    /// there is one, otherwise the token embedded in the whitelist URL.
    fn machine_token(&self, state: &Map<String, Value>) -> String {
        let request_token = self.state_string(state, "requestToken");
        if !request_token.is_empty() {
            return request_token;
        }
        let whitelist_url = self.whitelist_url(state);
        crate::paths::extract_machine_token(&whitelist_url)
    }

    fn version(&self, state: &Map<String, Value>) -> String {
        let from_state = self.state_string(state, "version");
        if !from_state.is_empty() {
            return from_state;
        }
        if let Ok(version) = std::env::var("OPENPATH_VERSION") {
            if !version.trim().is_empty() {
                return version.trim().to_string();
            }
        }
        platform::embedded_version().to_string()
    }

    fn capabilities(&self) -> Vec<&'static str> {
        let transport_disabled = crate::paths::persistent_transport_disabled(&self.paths);
        let diagnostics_disabled = crate::paths::extension_diagnostics_disabled(&self.paths);
        let mut capabilities = Vec::new();
        if !transport_disabled {
            capabilities.push("runtime-dependency-enqueue");
        }
        capabilities.push("runtime-dependency-check-batch");
        capabilities.push("message-id-echo");
        capabilities.push("signed-policy");
        // Announced whatever the kill switches say: they are read on every call.
        capabilities.push("navigation-policy");
        capabilities.push("local-hosts");
        if !transport_disabled {
            capabilities.push("runtime-dependency-auto-reload");
        }
        if !transport_disabled && !diagnostics_disabled {
            capabilities.push("extension-diagnostics");
        }
        if !transport_disabled {
            capabilities.push("browser-activity");
        }
        capabilities
    }

    fn configured_portal_domains(&self) -> Vec<String> {
        let mut domains: Vec<String> = Vec::new();
        let Some(object) = crate::paths::read_json_object(&self.paths.config_path) else {
            return domains;
        };
        let Some(items) = object.get("captivePortalDomains").and_then(Value::as_array) else {
            return domains;
        };
        for item in items {
            let Some(raw) = item.as_str() else {
                continue;
            };
            let raw = raw.trim();
            if raw.is_empty()
                || raw.contains("://")
                || raw.contains('/')
                || raw.contains('?')
                || raw.contains('#')
                || raw.contains('@')
            {
                continue;
            }
            let Some(normalized) = normalize_host(raw.trim_end_matches('.')) else {
                continue;
            };
            if !domains.contains(&normalized) {
                domains.push(normalized);
            }
        }
        domains
    }

    fn extra_protected_hosts(&self, state: &Map<String, Value>) -> Vec<String> {
        let mut hosts = Vec::new();
        let mut add = |value: &str| {
            if let Some(host) = url_host(value) {
                if !hosts.contains(&host) {
                    hosts.push(host);
                }
            }
        };
        for key in ["apiUrl", "requestApiUrl", "whitelistUrl"] {
            if let Some(value) = state.get(key).and_then(Value::as_str) {
                add(value);
            }
        }
        if !cfg!(windows) {
            for file_name in ["whitelist-url.conf", "api-url.conf", "health-api-url.conf"] {
                let value = read_etc_conf(&self.paths, file_name);
                if !value.is_empty() {
                    add(&value);
                }
            }
        }
        hosts
    }

    fn captive_hosts(&self, state: &Map<String, Value>) -> Vec<String> {
        let mut hosts: Vec<String> = Vec::new();
        if let Some(items) = state.get("captivePortalDomains").and_then(Value::as_array) {
            for item in items {
                if let Some(value) = item.as_str() {
                    if let Some(normalized) = normalize_host(value) {
                        if !hosts.contains(&normalized) {
                            hosts.push(normalized);
                        }
                    }
                }
            }
        }
        for domain in self.configured_portal_domains() {
            if !hosts.contains(&domain) {
                hosts.push(domain);
            }
        }
        if let Ok(raw) = std::env::var("CAPTIVE_PORTAL_SPLIT_DNS_HOSTS") {
            for item in raw.split(',') {
                if let Some(normalized) = normalize_host(item) {
                    if !hosts.contains(&normalized) {
                        hosts.push(normalized);
                    }
                }
            }
        }
        hosts
    }

    fn overlay_document(&self) -> OverlayDocument {
        let raw = read_text_shared(&self.paths.overlay_path);
        if raw.is_empty() {
            return OverlayDocument::default();
        }
        let mut document = OverlayDocument::parse(&raw);
        document.modified_seconds = file_modified_seconds(&self.paths.overlay_path);
        document
    }

    fn runtime_dependency_domains(&self, state: &Map<String, Value>) -> Vec<String> {
        if cfg!(windows) || self.paths.state_path.is_file() {
            state_dependency_domains(state)
        } else {
            overlay_dependency_domains(&self.overlay_document())
        }
    }

    /// Learned list for `get-navigation-policy`: a readable overlay is the
    /// authority on both platforms (the Windows state copy can lag behind it);
    /// the state list is only the fallback without one.
    fn learned_dependency_domains(&self, state: &Map<String, Value>) -> Vec<String> {
        self.learned_dependency_domains_with(state, read_text_shared)
    }

    /// One read decides both "readable" and the content: the PowerShell writer
    /// is not atomic, so a second read can find the file half written.
    fn learned_dependency_domains_with(
        &self,
        state: &Map<String, Value>,
        read: impl FnOnce(&Path) -> String,
    ) -> Vec<String> {
        let raw = read(&self.paths.overlay_path);
        if serde_json::from_str::<Map<String, Value>>(&raw).is_ok() {
            overlay_dependency_domains(&OverlayDocument::parse(&raw))
        } else {
            state_dependency_domains(state)
        }
    }

    // -----------------------------------------------------------------------
    // Embedded-only navigation guard
    // -----------------------------------------------------------------------

    fn navigation_guard_disabled(&self) -> bool {
        if self.is_windows_policy_layout() {
            config_switch_on(
                &self.paths.state_path,
                "embeddedOnlyNavigationGuardDisabled",
            )
        } else {
            conf_switch_on(&self.paths.navigation_guard_conf)
        }
    }

    /// Reads only what the agent publishes; never probes nor triggers recovery.
    fn navigation_portal_in_progress(&self) -> bool {
        let now = current_unix_seconds();
        if self.is_windows_policy_layout() {
            let raw = read_text_shared(&self.paths.captive_public_path);
            parse_active_marker(&raw, 0, now).is_some()
        } else {
            linux_portal_marker_active(&read_text_shared(&self.paths.captive_state_path), now)
        }
    }

    fn dns_failure_mode_open(&self) -> bool {
        let (path, key) = if self.is_windows_policy_layout() {
            (&self.paths.failure_mode_public_path, "mode")
        } else {
            (&self.paths.health_status_path, "status")
        };
        let Some(object) = read_json_object(path) else {
            return false;
        };
        let value = object.get(key).and_then(Value::as_str).unwrap_or("");
        if self.is_windows_policy_layout() {
            // The projection expires by itself: a program that holds the file
            // open stops the agent from deleting it.
            value.eq_ignore_ascii_case("open")
                && object
                    .get("expiresAt")
                    .and_then(Value::as_str)
                    .and_then(parse_iso8601_utc)
                    .is_some_and(|expires_at| current_unix_seconds() < expires_at)
        } else {
            value == "FAIL_OPEN"
        }
    }

    fn declared_portal_domains(&self, policy: &LoadedPolicy) -> Vec<String> {
        let mut domains = policy.snapshot.captive_hosts.clone();
        if !self.is_windows_policy_layout() {
            let raw = read_text_shared(&self.paths.portal_domains_conf);
            domains.extend(
                raw.lines()
                    .filter_map(|line| normalize_host(line.split('#').next().unwrap_or(""))),
            );
        }
        domains
    }

    fn navigation_policy_action(
        &self,
        message: &Value,
        state: &Map<String, Value>,
        policy: &LoadedPolicy,
    ) -> Value {
        let domains = message_domains(message);
        let verdicts = embedded_only(
            &policy.snapshot,
            self.is_windows_policy_layout(),
            self.learned_dependency_domains(state),
            &self.declared_portal_domains(policy),
            GuardSuspension {
                kill_switch: self.navigation_guard_disabled(),
                portal_in_progress: self.navigation_portal_in_progress(),
                failure_mode_open: self.dns_failure_mode_open(),
            },
            &domains,
        );
        let results: Vec<Value> = domains
            .iter()
            .zip(verdicts)
            .map(|(domain, embedded)| {
                json!({
                    "domain": domain,
                    "embedded_only": embedded,
                    "policy_version": policy.version,
                })
            })
            .collect();
        json!({
            "success": true,
            "action": "get-navigation-policy",
            "results": results,
        })
    }

    fn disabled_flag_active(&self) -> bool {
        if cfg!(windows) && std::env::var_os("OPENPATH_SYSTEM_DISABLED_FLAG").is_none() {
            return false;
        }
        self.paths.system_disabled_flag.is_file()
    }

    fn load_policy(&self, state: &Map<String, Value>) -> LoadedPolicy {
        let Some((sections, raw)) = read_whitelist_sections(&self.paths.whitelist_path) else {
            let empty = WhitelistSections::default();
            let snapshot = PolicySnapshot {
                known: false,
                active: false,
                version: String::new(),
                error: Some("policy-unavailable".to_string()),
                sections: empty.clone(),
                runtime_dependencies: Vec::new(),
                protected_hosts: Vec::new(),
                captive_hosts: Vec::new(),
            };
            return LoadedPolicy {
                snapshot,
                known: false,
                version: String::new(),
                sections: empty,
            };
        };
        let disabled_flag = self.disabled_flag_active();
        let active = !(sections.is_disabled || disabled_flag);
        let protected_extra = self.extra_protected_hosts(state);
        let protected_hosts = protected_hosts_for(cfg!(windows), &protected_extra);
        let captive_hosts = self.captive_hosts(state);
        let runtime_dependencies = self.runtime_dependency_domains(state);
        let version = if self.paths.state_path.is_file() || cfg!(windows) {
            let state_raw = if self.paths.state_path.is_file() {
                read_bytes_shared(&self.paths.state_path).unwrap_or_default()
            } else {
                Vec::new()
            };
            let mut markers: Vec<&str> = Vec::new();
            if self.navigation_portal_in_progress() {
                markers.push("@portal-active");
            }
            if self.dns_failure_mode_open() {
                markers.push("@dns-fail-open");
            }
            windows_policy_version_with_markers(&raw, &state_raw, &markers)
        } else {
            let mut material: Vec<String> = protected_hosts.clone();
            for host in &captive_hosts {
                if !material.contains(host) {
                    material.push(host.clone());
                }
            }
            for host in &runtime_dependencies {
                if !material.contains(host) {
                    material.push(host.clone());
                }
            }
            // Added only while they apply, so other revisions stay stable.
            // `@` cannot appear in a host name.
            if self.navigation_guard_disabled() {
                material.push("@guard-disabled".to_string());
            }
            if self.navigation_portal_in_progress() {
                material.push("@portal-active".to_string());
            }
            if self.dns_failure_mode_open() {
                material.push("@dns-fail-open".to_string());
            }
            linux_policy_version(&raw, disabled_flag, &material)
        };
        let snapshot = PolicySnapshot {
            known: true,
            active,
            version: version.clone(),
            error: None,
            sections: sections.clone(),
            runtime_dependencies,
            protected_hosts,
            captive_hosts,
        };
        LoadedPolicy {
            snapshot,
            known: true,
            version,
            sections,
        }
    }

    fn write_queue_request(
        &self,
        anchor_host: &str,
        dependency_host: &str,
        request_type: &str,
    ) -> Result<String, String> {
        let queue_dir = &self.paths.queue_dir;
        if !cfg!(windows) && !self.paths.windows_layout {
            if !queue_dir.is_dir() {
                return Err("Queue directory not configured".to_string());
            }
        } else {
            fs::create_dir_all(queue_dir).map_err(|error| error.to_string())?;
        }
        // Linux installs the queue directory as 1733 (write+execute, no read),
        // so students can enqueue requests without listing the queue. Skip
        // deduplication when the directory cannot be listed and write directly.
        let mut entries: Vec<PathBuf> = match fs::read_dir(queue_dir) {
            Ok(entries) => entries
                .filter_map(|entry| entry.ok().map(|item| item.path()))
                .filter(|path| path.extension().and_then(|ext| ext.to_str()) == Some("json"))
                .collect(),
            Err(error) if error.kind() == io::ErrorKind::PermissionDenied => Vec::new(),
            Err(error) => return Err(error.to_string()),
        };
        entries.sort();
        for path in &entries {
            let raw = read_text_shared(path);
            if raw.trim().is_empty() {
                continue;
            }
            let Ok(value) = serde_json::from_str::<Value>(&raw) else {
                continue;
            };
            let queued_anchor = value
                .get("anchorHost")
                .and_then(Value::as_str)
                .and_then(normalize_host);
            let queued_dependency = value
                .get("dependencyHost")
                .and_then(Value::as_str)
                .and_then(normalize_host);
            let queued_type = value
                .get("requestType")
                .and_then(Value::as_str)
                .map(|text| text.trim().to_ascii_lowercase());
            if queued_anchor.as_deref() == Some(anchor_host)
                && queued_dependency.as_deref() == Some(dependency_host)
                && queued_type.as_deref() == Some(request_type)
            {
                return Ok(path.to_string_lossy().to_string());
            }
        }
        let request_id = platform::new_request_id_32hex();
        let queued_at = format_utc(current_unix_seconds());
        let payload = queue_request_payload(anchor_host, dependency_host, request_type, &queued_at);
        let text = serde_json::to_string(&payload).map_err(|error| error.to_string())?;
        let request_path = atomic_write_queue_file(
            queue_dir,
            &format!("{}.json", request_id),
            text.as_bytes(),
            Some(0o600),
        )?;
        platform::notify_daemon(&self.paths, "runtime-dependency");
        Ok(request_path.to_string_lossy().to_string())
    }

    fn send_enqueue_trigger(&self) -> bool {
        if platform::worker_fresh(&self.paths, 10, 120) {
            return false;
        }
        platform::run_scheduled_task("OpenPath-RuntimeDependencyApply")
    }

    fn overlay_entry_ready(&self, anchor_host: &str, dependency_host: &str) -> bool {
        let overlay = self.overlay_document();
        overlay_entry_state(&overlay, anchor_host, dependency_host).ready
    }

    fn wait_for_overlay_entries(&self, pairs: &[(String, String)]) -> (bool, i64) {
        if pairs.is_empty() {
            return (true, 0);
        }
        let timeout_ms = std::env::var("OPENPATH_RUNTIME_DEPENDENCY_READY_TIMEOUT_MS")
            .ok()
            .and_then(|value| value.parse::<u64>().ok())
            .unwrap_or(8_000);
        let poll_ms = std::env::var("OPENPATH_RUNTIME_DEPENDENCY_READY_POLL_MS")
            .ok()
            .and_then(|value| value.parse::<u64>().ok())
            .unwrap_or(100)
            .clamp(10, 1000);
        let started = Instant::now();
        let deadline = started + std::time::Duration::from_millis(timeout_ms);
        loop {
            let all_ready = pairs
                .iter()
                .all(|(anchor, dependency)| self.overlay_entry_ready(anchor, dependency));
            if all_ready {
                return (true, started.elapsed().as_millis() as i64);
            }
            let now = Instant::now();
            if now >= deadline {
                return (false, started.elapsed().as_millis() as i64);
            }
            std::thread::sleep(
                std::time::Duration::from_millis(poll_ms)
                    .min(deadline.saturating_duration_since(now)),
            );
        }
    }

    fn whitelist_contains_domains(&self, domains: &[String]) -> bool {
        if domains.is_empty() {
            return true;
        }
        let Some((sections, _)) = read_whitelist_sections(&self.paths.whitelist_path) else {
            return false;
        };
        let entries: Vec<String> = sections
            .whitelist
            .iter()
            .map(|entry| entry.trim().trim_end_matches('.').to_ascii_lowercase())
            .filter(|entry| !entry.is_empty())
            .collect();
        let loopback_allowed = has_loopback_rule(&sections.whitelist);
        // Same precedence as `check`: a blocked subdomain beats parent coverage,
        // unless it is protected infrastructure or the policy is inactive.
        let blocked = if sections.is_disabled || self.disabled_flag_active() {
            Vec::new()
        } else {
            policy_blocked_subdomain_matches(&sections, !self.is_windows_policy_layout())
        };
        let protected =
            protected_hosts_for(cfg!(windows), &self.extra_protected_hosts(&self.state()));
        domains.iter().all(|raw| {
            let domain = raw.trim().trim_end_matches('.').to_ascii_lowercase();
            if domain.is_empty() {
                return false;
            }
            if loopback_allowed && is_loopback_host(&domain) {
                return true;
            }
            if whitelist_set_covers(&domain, &blocked) && !host_matches_any(&domain, &protected) {
                return false;
            }
            entries
                .iter()
                .any(|entry| entry == &domain || domain.ends_with(&format!(".{entry}")))
        })
    }

    fn runtime_dependency_ready(&self, request_path: &str, domains: &[String]) -> bool {
        if !request_path.is_empty() && Path::new(request_path).exists() {
            return false;
        }
        if domains.is_empty() {
            return true;
        }
        let document = self.overlay_document();
        for domain in domains {
            let Some(normalized) = normalize_host(domain) else {
                return false;
            };
            let matched = document.entries.iter().any(|entry| {
                entry
                    .get("dependencyHost")
                    .and_then(Value::as_str)
                    .and_then(normalize_host)
                    .as_deref()
                    == Some(normalized.as_str())
                    && entry_is_ready(entry, document.generation, document.applied_generation)
            });
            if !matched {
                return false;
            }
        }
        true
    }

    fn update_task(
        &self,
        domains: &[String],
        runtime_domains: &[String],
        request_path: &str,
        timeout_seconds: u64,
    ) -> TaskOutcome {
        let started = Instant::now();
        let has_runtime_wait = !runtime_domains.is_empty();
        let result = if !has_runtime_wait && self.whitelist_contains_domains(domains) {
            json!({
                "success": true,
                "action": "update-whitelist",
                "message": "OpenPath update task triggered",
                "domains": domains,
            })
        } else if has_runtime_wait && platform::worker_fresh(&self.paths, 10, 120) {
            self.logger.log_stage(
                "worker-fresh",
                runtime_domains,
                0,
                &[("skippedTaskTrigger".to_string(), "true".to_string())],
            );
            let (ready, wait_ms) = platform::wait_condition(timeout_seconds, 100, || {
                self.whitelist_contains_domains(domains)
                    && self.runtime_dependency_ready(request_path, runtime_domains)
            });
            if !ready {
                json!({
                    "success": false,
                    "action": "update-whitelist",
                    "error": format!("Runtime dependency worker did not apply expected domains: {}", join_domains(domains, runtime_domains)),
                    "domains": domains,
                    "runtimeDependencyFastPath": true,
                    "runtimeDependencyWorker": true,
                    "runtimeDependencyFallback": false,
                    "updateTaskName": "OpenPath-RuntimeDependencyWorker",
                    "updateTriggerMs": 0,
                    "updateWaitMs": wait_ms,
                })
            } else {
                json!({
                    "success": true,
                    "action": "update-whitelist",
                    "message": "OpenPath runtime dependency worker applied expected domains",
                    "domains": domains,
                    "runtimeDependencyFastPath": true,
                    "runtimeDependencyWorker": true,
                    "runtimeDependencyFallback": false,
                    "updateTaskName": "OpenPath-RuntimeDependencyWorker",
                    "updateTriggerMs": 0,
                    "updateWaitMs": wait_ms,
                })
            }
        } else if cfg!(windows) {
            let base_task = if has_runtime_wait {
                "OpenPath-RuntimeDependencyApply"
            } else {
                "OpenPath-Update"
            };
            let _update_lock = acquire_update_trigger_lock(&self.paths);
            let already_ready = self.whitelist_contains_domains(domains)
                && (!has_runtime_wait
                    || self.runtime_dependency_ready(request_path, runtime_domains));
            if already_ready {
                if !has_runtime_wait {
                    json!({
                        "success": true,
                        "action": "update-whitelist",
                        "message": "OpenPath update task triggered",
                        "domains": domains,
                    })
                } else {
                    json!({
                        "success": true,
                        "action": "update-whitelist",
                        "message": "OpenPath update task wrote expected domains",
                        "domains": domains,
                        "runtimeDependencyFastPath": true,
                        "runtimeDependencyFallback": false,
                        "updateTaskName": base_task,
                        "updateTriggerMs": 0,
                        "updateWaitMs": 0,
                    })
                }
            } else {
                let trigger_started = Instant::now();
                let mut task_name = base_task.to_string();
                let mut triggered = platform::run_scheduled_task(&task_name);
                let mut fallback = false;
                let mut trigger_ms = trigger_started.elapsed().as_millis() as i64;
                if !triggered && has_runtime_wait && task_name != "OpenPath-Update" {
                    fallback = true;
                    task_name = "OpenPath-Update".to_string();
                    let retry_started = Instant::now();
                    triggered = platform::run_scheduled_task(&task_name);
                    trigger_ms += retry_started.elapsed().as_millis() as i64;
                }
                if !triggered {
                    json!({
                        "success": false,
                        "action": "update-whitelist",
                        "error": "schtasks exit code 1",
                        "domains": domains,
                        "runtimeDependencyFastPath": has_runtime_wait,
                        "runtimeDependencyFallback": fallback,
                        "updateTaskName": task_name,
                        "updateTriggerMs": trigger_ms,
                        "updateWaitMs": 0,
                    })
                } else {
                    let (ready, wait_ms) = platform::wait_condition(timeout_seconds, 100, || {
                        self.whitelist_contains_domains(domains)
                            && self.runtime_dependency_ready(request_path, runtime_domains)
                    });
                    if !ready {
                        json!({
                            "success": false,
                            "action": "update-whitelist",
                            "error": format!("OpenPath update task did not write expected domains: {}", join_domains(domains, runtime_domains)),
                            "domains": domains,
                            "runtimeDependencyFastPath": has_runtime_wait,
                            "runtimeDependencyFallback": fallback,
                            "updateTaskName": task_name,
                            "updateTriggerMs": trigger_ms,
                            "updateWaitMs": wait_ms,
                        })
                    } else {
                        json!({
                            "success": true,
                            "action": "update-whitelist",
                            "message": "OpenPath update task wrote expected domains",
                            "domains": domains,
                            "runtimeDependencyFastPath": has_runtime_wait,
                            "runtimeDependencyFallback": fallback,
                            "updateTaskName": task_name,
                            "updateTriggerMs": trigger_ms,
                            "updateWaitMs": wait_ms,
                        })
                    }
                }
            }
        } else {
            let timeout_ms = std::env::var("OPENPATH_RUNTIME_DEPENDENCY_READY_TIMEOUT_MS")
                .ok()
                .and_then(|value| value.parse::<u64>().ok())
                .unwrap_or(timeout_seconds * 1000);
            let poll_ms = std::env::var("OPENPATH_RUNTIME_DEPENDENCY_READY_POLL_MS")
                .ok()
                .and_then(|value| value.parse::<u64>().ok())
                .unwrap_or(100)
                .clamp(10, 1000);
            let (ready, wait_ms) =
                platform::wait_condition(timeout_ms.div_ceil(1000).max(1), poll_ms, || {
                    self.whitelist_contains_domains(domains)
                        && self.runtime_dependency_ready(request_path, runtime_domains)
                });
            if !ready {
                json!({
                    "success": false,
                    "action": "update-whitelist",
                    "error": format!("OpenPath update task did not write expected domains: {}", join_domains(domains, runtime_domains)),
                    "domains": domains,
                    "runtimeDependencyFastPath": has_runtime_wait,
                    "runtimeDependencyFallback": false,
                    "updateTaskName": if has_runtime_wait { "OpenPath-RuntimeDependencyApply" } else { "OpenPath-Update" },
                    "updateTriggerMs": 0,
                    "updateWaitMs": wait_ms,
                })
            } else {
                json!({
                    "success": true,
                    "action": "update-whitelist",
                    "message": "OpenPath update task wrote expected domains",
                    "domains": domains,
                    "runtimeDependencyFastPath": has_runtime_wait,
                    "runtimeDependencyFallback": false,
                    "updateTaskName": if has_runtime_wait { "OpenPath-RuntimeDependencyApply" } else { "OpenPath-Update" },
                    "updateTriggerMs": 0,
                    "updateWaitMs": wait_ms,
                })
            }
        };
        let elapsed_ms = started.elapsed().as_millis() as i64;
        TaskOutcome::from_result(result, elapsed_ms)
    }

    fn update_whitelist_action(&self, domains: &[String]) -> (Value, i64) {
        let started = Instant::now();
        let result = if cfg!(windows) || self.paths.windows_layout {
            // Windows-style update task path (the parity fixture uses it).
            let outcome = self.update_task(domains, &[], "", 45);
            outcome.result
        } else {
            self.trigger_update_script(domains)
        };
        let elapsed_ms = started.elapsed().as_millis() as i64;
        let mut value = result;
        if let Some(object) = value.as_object_mut() {
            object.insert("elapsedMs".to_string(), json!(elapsed_ms));
        }
        (value, elapsed_ms)
    }

    fn trigger_update_script(&self, domains: &[String]) -> Value {
        let requires_convergence = !domains.is_empty();
        if requires_convergence && self.whitelist_contains_domains(domains) {
            return json!({
                "success": true,
                "action": "update-whitelist",
                "message": "OpenPath update wrote expected domains",
                "domains": domains,
            });
        }
        if let Some(parent) = self.paths.update_lock_path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        let lock_file = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&self.paths.update_lock_path);
        let _guard = match lock_file {
            Ok(file) => {
                let _ = file.lock();
                Some(file)
            }
            Err(_) => None,
        };
        if requires_convergence && self.whitelist_contains_domains(domains) {
            return json!({
                "success": true,
                "action": "update-whitelist",
                "message": "OpenPath update wrote expected domains",
                "domains": domains,
            });
        }
        if !self.paths.update_script.is_file() {
            return json!({
                "success": false,
                "action": "update-whitelist",
                "domains": domains,
                "error": "Update script not found",
            });
        }
        let started = Instant::now();
        let outcome = match platform::run_update_script(
            &self.paths.update_script,
            self.paths.update_timeout_ms,
        ) {
            Ok(outcome) => outcome,
            Err(error) => {
                return json!({
                    "success": false,
                    "action": "update-whitelist",
                    "domains": domains,
                    "error": error.to_string(),
                });
            }
        };
        if outcome.timed_out {
            return json!({
                "success": false,
                "action": "update-whitelist",
                "domains": domains,
                "error": "Update timed out",
            });
        }
        if outcome.exit_code != Some(0) {
            let error = if outcome.stderr.trim().is_empty() {
                format!("Update exited with code {}", outcome.exit_code.unwrap_or(1))
            } else {
                outcome.stderr.trim().to_string()
            };
            return json!({
                "success": false,
                "action": "update-whitelist",
                "domains": domains,
                "output": outcome.stdout,
                "error": error,
            });
        }
        if !requires_convergence {
            return json!({
                "success": true,
                "action": "update-whitelist",
                "domains": domains,
                "message": "OpenPath update triggered",
                "output": outcome.stdout,
            });
        }
        let elapsed_ms = started.elapsed().as_millis() as u64;
        let remaining = self.paths.update_timeout_ms.saturating_sub(elapsed_ms);
        let deadline = Instant::now() + std::time::Duration::from_millis(remaining);
        loop {
            if self.whitelist_contains_domains(domains) {
                return json!({
                    "success": true,
                    "action": "update-whitelist",
                    "domains": domains,
                    "message": "OpenPath update wrote expected domains",
                    "output": outcome.stdout,
                });
            }
            let now = Instant::now();
            if now >= deadline {
                break;
            }
            std::thread::sleep(
                std::time::Duration::from_millis(100).min(deadline.saturating_duration_since(now)),
            );
        }
        json!({
            "success": false,
            "action": "update-whitelist",
            "domains": domains,
            "output": outcome.stdout,
            "error": format!("OpenPath update did not write expected domains: {}", domains.join(", ")),
        })
    }

    // -----------------------------------------------------------------------
    // Message handling
    // -----------------------------------------------------------------------

    fn handle_message(&mut self, message: &Value) -> Value {
        let null_message = message.is_null();
        let action = action_of(message);
        let started = Instant::now();
        if null_message {
            let result = json!({
                "success": false,
                "error": "Invalid message format",
            });
            return result;
        }
        let object_message = message.as_object().cloned().unwrap_or_default();
        let message_value = Value::Object(object_message.clone());
        let state = self.state();
        let policy = self.load_policy(&state);
        let mut result = if !message.is_object() {
            json!({
                "success": false,
                "error": format!("Unknown action: {}", action),
            })
        } else {
            self.dispatch(&message_value, &state, &policy, &action)
        };
        let elapsed_ms = started.elapsed().as_millis() as i64;

        let log_message = result
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        let log_error = result
            .get("error")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string();
        let domains = if action == "check" || action == "update-whitelist" {
            message_domains(&message_value)
        } else if let Some(dependency) = result.get("dependencyHost").and_then(Value::as_str) {
            vec![dependency.to_string()]
        } else if let Some(items) = result.get("results").and_then(Value::as_array) {
            items
                .iter()
                .filter_map(|item| {
                    item.get("dependencyHost")
                        .and_then(Value::as_str)
                        .map(ToString::to_string)
                })
                .collect()
        } else {
            Vec::new()
        };
        if is_chatty_action(&action) {
            // Aggregation happens in the main loop on response send.
        } else {
            let mut extra = Vec::new();
            for key in [
                "queueWriteMs",
                "updateTriggerMs",
                "updateWaitMs",
                "updateElapsedMs",
            ] {
                if let Some(value) = result.get(key).and_then(Value::as_i64) {
                    extra.push((key.to_string(), value));
                }
            }
            let success = result
                .get("success")
                .and_then(Value::as_bool)
                .unwrap_or(false);
            self.logger.log_action(
                &action,
                &domains,
                success,
                &log_message,
                &log_error,
                elapsed_ms,
                &extra,
            );
        }

        if let Some(message_id) = object_message.get("id") {
            if should_echo_id(message_id) {
                if let Some(result_object) = result.as_object_mut() {
                    result_object.insert("id".to_string(), message_id.clone());
                }
            }
        }
        result
    }

    fn dispatch(
        &mut self,
        message: &Value,
        state: &Map<String, Value>,
        policy: &LoadedPolicy,
        action: &str,
    ) -> Value {
        match action {
            "ping" => json!({
                "success": true,
                "action": "ping",
                "message": "pong",
                "version": self.version(state),
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": self.capabilities(),
            }),
            "get-hostname" => json!({
                "success": true,
                "action": "get-hostname",
                "hostname": self.machine_name(state),
            }),
            "get-local-hosts" => {
                let extra = vec![self.machine_name(state)];
                let local = platform::local_hosts(&extra);
                json!({
                    "success": true,
                    "action": "get-local-hosts",
                    "ips": local.ips,
                    "hostnames": local.hostnames,
                })
            }
            "get-machine-token" => {
                let token = self.machine_token(state);
                if token.is_empty() {
                    json!({
                        "success": false,
                        "action": "get-machine-token",
                        "error": "Machine token not available",
                    })
                } else {
                    json!({
                        "success": true,
                        "action": "get-machine-token",
                        "token": token,
                    })
                }
            }
            "get-config" => {
                let api_url = self.api_url(state);
                if api_url.is_empty() {
                    json!({
                        "success": false,
                        "action": "get-config",
                        "error": "API URL is not configured",
                    })
                } else {
                    json!({
                        "success": true,
                        "action": "get-config",
                        "apiUrl": api_url,
                        "requestApiUrl": api_url,
                        "fallbackApiUrls": [],
                        "hostname": self.machine_name(state),
                        "machineToken": self.machine_token(state),
                        "whitelistUrl": self.whitelist_url(state),
                    })
                }
            }
            "get-blocked-paths" => {
                self.paths_response(&policy.sections.blocked_paths, "get-blocked-paths", "paths")
            }
            "get-allowed-paths" => {
                self.paths_response(&policy.sections.allowed_paths, "get-allowed-paths", "paths")
            }
            "get-blocked-subdomains" => self.paths_response(
                &policy.sections.blocked_subdomains,
                "get-blocked-subdomains",
                "subdomains",
            ),
            "check" => self.check_action(message, state, policy),
            "get-navigation-policy" => self.navigation_policy_action(message, state, policy),
            "get-policy-version" => {
                if !policy.known || policy.version.is_empty() {
                    json!({
                        "success": false,
                        "action": "get-policy-version",
                        "error": "policy-unavailable",
                    })
                } else {
                    json!({
                        "success": true,
                        "action": "get-policy-version",
                        "version": policy.version,
                    })
                }
            }
            "get-local-content-policy" => {
                if !policy.known || policy.version.is_empty() {
                    json!({
                        "success": false,
                        "action": "get-local-content-policy",
                        "error": "policy-unavailable",
                    })
                } else {
                    let (decision, reason) = local_content_verdict(&policy.snapshot);
                    json!({
                        "success": true,
                        "action": "get-local-content-policy",
                        "policy_decision": decision,
                        "policy_reason": reason,
                        "policy_version": policy.version,
                    })
                }
            }
            "get-signed-policy" => {
                match crate::paths::read_json_object(&self.paths.signed_policy_path) {
                    Some(envelope) => json!({
                        "success": true,
                        "action": "get-signed-policy",
                        "envelope": Value::Object(envelope),
                    }),
                    None => json!({
                        "success": false,
                        "action": "get-signed-policy",
                        "error": "signed-policy-unavailable",
                    }),
                }
            }
            "update-whitelist" => {
                let domains = message_domains(message);
                let (value, _) = self.update_whitelist_action(&domains);
                value
            }
            ACTION_ALLOW_LOCAL => self.allow_local_dependency_action(message, state, policy),
            ACTION_ALLOW_LOCAL_BATCH => {
                self.allow_local_dependency_batch_action(message, state, policy)
            }
            ACTION_CHECK_LOCAL => self.check_local_dependency_action(message),
            "report-extension-diagnostics" => self.report_diagnostics_action(message),
            "record-browser-activity" => self.record_browser_activity_action(),
            "recover-captive-portal-navigation" => {
                self.recover_captive_portal_action_with_timeout(message, state, 90)
            }
            _ => json!({
                "success": false,
                "error": format!("Unknown action: {}", action),
            }),
        }
    }

    fn paths_response(&self, items: &[String], action: &str, field: &str) -> Value {
        let digest = section_hash(items);
        let mtime = file_mtime_seconds(&self.paths.whitelist_path);
        let mut object = Map::new();
        object.insert("success".to_string(), Value::Bool(true));
        object.insert("action".to_string(), Value::String(action.to_string()));
        object.insert(
            field.to_string(),
            Value::Array(items.iter().cloned().map(Value::String).collect()),
        );
        object.insert("count".to_string(), json!(items.len()));
        object.insert("hash".to_string(), Value::String(digest));
        object.insert("mtime".to_string(), json!(mtime));
        object.insert(
            "source".to_string(),
            Value::String(self.paths.whitelist_path.to_string_lossy().to_string()),
        );
        Value::Object(object)
    }

    fn portal_probe_state(&mut self) -> platform::PortalProbeState {
        #[cfg(test)]
        if let Some(state) = self.portal_probe_override.as_deref() {
            self.portal_probe_calls += 1;
            return match state {
                "Portal" => platform::PortalProbeState::Portal,
                "Authenticated" => platform::PortalProbeState::Authenticated,
                _ => platform::PortalProbeState::NoNetwork,
            };
        }
        platform::probe_portal_state(Duration::from_secs(2))
    }

    fn invoke_authenticated_captive_portal_restore_if_needed(&mut self) {
        let Some(raw) = read_text_shared(&self.paths.captive_marker_path).into_nonempty() else {
            return;
        };
        let modified = file_modified_seconds(&self.paths.captive_marker_path).unwrap_or(0);
        if parse_active_marker(&raw, modified, current_unix_seconds()).is_none() {
            return;
        }
        let cache_key = "authenticated-marker-restore";
        let now = Instant::now();
        if cached_portal_signal(&self.portal_probe_cache, cache_key, 15, now).is_some() {
            return;
        }
        self.portal_probe_cache
            .insert(cache_key.to_string(), (now, "restore-probe".to_string()));
        if self.portal_probe_state() != platform::PortalProbeState::Authenticated {
            return;
        }
        let message = json!({
            "operation": "reconcile",
            "portalState": "authenticated",
            "source": "native-host-check",
        });
        let _ = self.recover_captive_portal_action_with_timeout(&message, &Map::new(), 8);
    }

    fn portal_recovery_base_signal(&self, message: &Value) -> String {
        let now = current_unix_seconds();
        if let Some(raw) = read_text_shared(&self.paths.captive_marker_path).into_nonempty() {
            let modified = file_modified_seconds(&self.paths.captive_marker_path).unwrap_or(0);
            if parse_active_marker(&raw, modified, now).is_some() {
                return "marker".to_string();
            }
        }
        if let Some(observation) =
            crate::paths::read_json_object(&self.paths.captive_observation_path)
        {
            if observation.get("detectedState").and_then(Value::as_str) == Some("Portal") {
                for key in ["updatedAt", "observedAt", "detectedAt"] {
                    if let Some(timestamp) = observation
                        .get(key)
                        .and_then(Value::as_str)
                        .and_then(parse_iso8601_utc)
                    {
                        if now - timestamp <= 120 {
                            return "observation".to_string();
                        }
                        break;
                    }
                }
            }
        }
        if message.get("portalState").and_then(Value::as_str) == Some("locked_portal") {
            return "firefox-locked".to_string();
        }
        String::new()
    }

    fn portal_sync_probe(&mut self, domain: &str) -> String {
        let cache_key = format!("sync-probe:{}", domain.trim().to_ascii_lowercase());
        let probe_now = Instant::now();
        if let Some(signal) =
            cached_portal_signal(&self.portal_probe_cache, &cache_key, 15, probe_now)
        {
            return signal;
        }
        let signal = if self.portal_probe_state() == platform::PortalProbeState::Portal {
            "sync-probe"
        } else {
            "none"
        }
        .to_string();
        self.portal_probe_cache
            .insert(cache_key, (probe_now, signal.clone()));
        signal
    }

    fn check_action(
        &mut self,
        message: &Value,
        _state: &Map<String, Value>,
        policy: &LoadedPolicy,
    ) -> Value {
        self.invoke_authenticated_captive_portal_restore_if_needed();
        let prepared_policy =
            PreparedPolicy::new_for_platform(&policy.snapshot, self.is_windows_policy_layout());
        let base_signal = self.portal_recovery_base_signal(message);
        let probe_requested = portal_recovery_probe_requested(message);
        let domains = message_domains(message);
        let mut results = Vec::new();
        let mut success = true;
        for domain in domains {
            let decision = prepared_policy.decide(&domain);
            let in_whitelist = decision.in_whitelist;
            let signal = if !base_signal.is_empty() {
                base_signal.clone()
            } else if probe_requested {
                self.portal_sync_probe(&domain)
            } else {
                "none".to_string()
            };
            let loopback = is_loopback_host(&domain);
            let (resolved_ip, resolves) = if self.is_windows_policy_layout() {
                let resolved_ip = if in_whitelist && !loopback && decision.reason != "loopback" {
                    platform::resolve_domain_ip(&domain)
                        .map(Value::String)
                        .unwrap_or(Value::Null)
                } else {
                    Value::Null
                };
                (resolved_ip, None)
            } else {
                let resolution = if loopback {
                    platform::DomainResolution::unresolved()
                } else {
                    platform::resolve_domain(&domain)
                };
                (
                    resolution
                        .resolved_ip
                        .map(Value::String)
                        .unwrap_or(Value::Null),
                    Some(resolution.resolves),
                )
            };
            if decision.decision == DecisionKind::Unknown {
                success = false;
            }
            let mut result = json!({
                "domain": domain,
                "in_whitelist": in_whitelist,
                "resolved_ip": resolved_ip,
                "policy_active": decision.active,
                "policy_decision": decision.decision.as_str(),
                "policy_reason": decision.reason,
                "policy_version": decision.version,
                "portal_recovery_eligible": decision.decision == DecisionKind::Blocked && signal != "none",
                "portal_recovery_signal": signal,
            });
            if let Some(resolves) = resolves {
                if let Some(object) = result.as_object_mut() {
                    object.insert("resolves".to_string(), Value::Bool(resolves));
                }
            }
            results.push(result);
        }
        json!({
            "success": success,
            "action": "check",
            "results": results,
        })
    }

    // -----------------------------------------------------------------------
    // Runtime dependency actions
    // -----------------------------------------------------------------------

    fn is_windows_policy_layout(&self) -> bool {
        cfg!(windows) || self.paths.state_path.is_file()
    }

    fn candidate_inputs<'a>(
        &'a self,
        policy: &'a LoadedPolicy,
        overlay: &'a OverlayDocument,
        skip_overlay_check: bool,
    ) -> CandidateInputs<'a> {
        let explicit_whitelist_domains = policy
            .sections
            .effective_explicit_whitelist(!self.is_windows_policy_layout());
        CandidateInputs {
            whitelist_domains: &policy.sections.whitelist,
            explicit_whitelist_domains,
            blocked_subdomains: &policy.sections.blocked_subdomains,
            protected_hosts: &policy.snapshot.protected_hosts,
            overlay,
            skip_overlay_check,
        }
    }

    fn allow_local_dependency_action(
        &self,
        message: &Value,
        _state: &Map<String, Value>,
        policy: &LoadedPolicy,
    ) -> Value {
        let mode = parse_mode(message);
        if mode == RuntimeDependencyMode::Invalid {
            return json!({
                "success": false,
                "action": ACTION_ALLOW_LOCAL,
                "error": "Unsupported runtime dependency mode",
            });
        }
        let overlay = self.overlay_document();
        let linux_blocking =
            mode == RuntimeDependencyMode::Blocking && !cfg!(windows) && !self.paths.windows_layout;
        let skip_overlay = mode == RuntimeDependencyMode::Enqueue || linux_blocking;
        let inputs = self.candidate_inputs(policy, &overlay, skip_overlay);
        let resolution = resolve_candidate(message, &inputs);
        let (anchor_host, dependency_host, request_type) = match resolution {
            CandidateResolution::Rejected { result } => return result,
            CandidateResolution::Skipped { result } => return result,
            CandidateResolution::Valid {
                anchor_host,
                dependency_host,
                request_type,
            } => (anchor_host, dependency_host, request_type),
        };
        if mode == RuntimeDependencyMode::Enqueue {
            let state = overlay_entry_state(&overlay, &anchor_host, &dependency_host);
            if state.ready {
                return json!({
                    "success": true,
                    "action": ACTION_ALLOW_LOCAL,
                    "anchorHost": anchor_host,
                    "dependencyHost": dependency_host,
                    "requestType": request_type,
                    "queued": false,
                    "ready": true,
                    "runtimeDependencyState": "ready",
                    "mode": "enqueue",
                    "source": RUNTIME_DEPENDENCY_SOURCE,
                });
            }
            let queue_started = Instant::now();
            let request_path =
                match self.write_queue_request(&anchor_host, &dependency_host, &request_type) {
                    Ok(path) => path,
                    Err(error) => {
                        return json!({
                            "success": false,
                            "action": ACTION_ALLOW_LOCAL,
                            "anchorHost": anchor_host,
                            "dependencyHost": dependency_host,
                            "requestType": request_type,
                            "error": error,
                        });
                    }
                };
            let queue_write_ms = queue_started.elapsed().as_millis() as i64;
            let worker_triggered = self.send_enqueue_trigger();
            self.logger.log_stage(
                "queue-written",
                std::slice::from_ref(&dependency_host),
                queue_write_ms,
                &[
                    ("anchorHost".to_string(), anchor_host.clone()),
                    ("requestType".to_string(), request_type.clone()),
                    ("request".to_string(), request_path.clone()),
                    ("mode".to_string(), "enqueue".to_string()),
                    ("workerTriggered".to_string(), worker_triggered.to_string()),
                ],
            );
            return json!({
                "success": true,
                "action": ACTION_ALLOW_LOCAL,
                "anchorHost": anchor_host,
                "dependencyHost": dependency_host,
                "requestType": request_type,
                "queued": true,
                "ready": false,
                "runtimeDependencyState": "pending",
                "mode": "enqueue",
                "requestPath": request_path,
                "queueWriteMs": queue_write_ms,
                "workerTriggered": worker_triggered,
                "source": RUNTIME_DEPENDENCY_SOURCE,
            });
        }

        // Blocking mode.
        if !cfg!(windows) {
            let queue_started = Instant::now();
            let request_path =
                match self.write_queue_request(&anchor_host, &dependency_host, &request_type) {
                    Ok(path) => path,
                    Err(error) => {
                        return json!({
                            "success": false,
                            "action": ACTION_ALLOW_LOCAL,
                            "anchorHost": anchor_host,
                            "dependencyHost": dependency_host,
                            "requestType": request_type,
                            "error": error,
                        });
                    }
                };
            let queue_write_ms = queue_started.elapsed().as_millis() as i64;
            self.logger.log_stage(
                "queue-written",
                std::slice::from_ref(&dependency_host),
                queue_write_ms,
                &[
                    ("anchorHost".to_string(), anchor_host.clone()),
                    ("requestType".to_string(), request_type.clone()),
                    ("request".to_string(), request_path),
                ],
            );
            let (ready, _) =
                self.wait_for_overlay_entries(&[(anchor_host.clone(), dependency_host.clone())]);
            return json!({
                "success": true,
                "action": ACTION_ALLOW_LOCAL,
                "anchorHost": anchor_host,
                "dependencyHost": dependency_host,
                "requestType": request_type,
                "queued": true,
                "ready": ready,
                "runtimeDependencyState": if ready { "ready" } else { "pending" },
                "source": RUNTIME_DEPENDENCY_SOURCE,
            });
        }
        let queue_started = Instant::now();
        let request_path =
            match self.write_queue_request(&anchor_host, &dependency_host, &request_type) {
                Ok(path) => path,
                Err(error) => {
                    return json!({
                        "success": false,
                        "action": ACTION_ALLOW_LOCAL,
                        "anchorHost": anchor_host,
                        "dependencyHost": dependency_host,
                        "requestType": request_type,
                        "error": error,
                    });
                }
            };
        let queue_write_ms = queue_started.elapsed().as_millis() as i64;
        self.logger.log_stage(
            "queue-written",
            std::slice::from_ref(&dependency_host),
            queue_write_ms,
            &[
                ("anchorHost".to_string(), anchor_host.clone()),
                ("requestType".to_string(), request_type.clone()),
                ("request".to_string(), request_path.clone()),
            ],
        );
        let outcome = self.update_task(
            &[],
            std::slice::from_ref(&dependency_host),
            &request_path,
            14,
        );
        self.logger.log_stage(
            "readiness-observed",
            std::slice::from_ref(&dependency_host),
            0,
            &[
                ("ready".to_string(), outcome.success.to_string()),
                ("worker".to_string(), outcome.worker.to_string()),
                (
                    "updateTriggerMs".to_string(),
                    outcome.update_trigger_ms.to_string(),
                ),
                (
                    "updateWaitMs".to_string(),
                    outcome.update_wait_ms.to_string(),
                ),
                ("updateTaskName".to_string(), outcome.task_name.clone()),
            ],
        );
        let mut result = Map::new();
        if !outcome.success {
            result.insert("success".to_string(), Value::Bool(false));
            result.insert("action".to_string(), json!(ACTION_ALLOW_LOCAL));
            result.insert("anchorHost".to_string(), json!(anchor_host));
            result.insert("dependencyHost".to_string(), json!(dependency_host));
            result.insert("requestType".to_string(), json!(request_type));
            result.insert("queued".to_string(), Value::Bool(true));
            result.insert("runtimeDependencyState".to_string(), json!("error"));
            result.insert("requestPath".to_string(), json!(request_path));
            result.insert("queueWriteMs".to_string(), json!(queue_write_ms));
            result.insert(
                "error".to_string(),
                outcome.result.get("error").cloned().unwrap_or(Value::Null),
            );
        } else {
            result.insert("success".to_string(), Value::Bool(true));
            result.insert("action".to_string(), json!(ACTION_ALLOW_LOCAL));
            result.insert("anchorHost".to_string(), json!(anchor_host));
            result.insert("dependencyHost".to_string(), json!(dependency_host));
            result.insert("requestType".to_string(), json!(request_type));
            result.insert("queued".to_string(), Value::Bool(true));
            result.insert("ready".to_string(), Value::Bool(true));
            result.insert("runtimeDependencyState".to_string(), json!("ready"));
            result.insert("requestPath".to_string(), json!(request_path));
            result.insert("queueWriteMs".to_string(), json!(queue_write_ms));
            result.insert("source".to_string(), json!(RUNTIME_DEPENDENCY_SOURCE));
        }
        insert_update_timings(&mut result, &outcome);
        Value::Object(result)
    }

    fn batch_entries(message: &Value) -> Vec<Value> {
        message
            .get("entries")
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .filter(|item| item.is_object())
                    .cloned()
                    .collect()
            })
            .unwrap_or_default()
    }

    fn allow_local_dependency_batch_action(
        &self,
        message: &Value,
        _state: &Map<String, Value>,
        policy: &LoadedPolicy,
    ) -> Value {
        let mode = parse_mode(message);
        if mode == RuntimeDependencyMode::Invalid {
            return json!({
                "success": false,
                "action": ACTION_ALLOW_LOCAL_BATCH,
                "error": "Unsupported runtime dependency mode",
            });
        }
        let entries = Self::batch_entries(message);
        if entries.is_empty() {
            return json!({
                "success": false,
                "action": ACTION_ALLOW_LOCAL_BATCH,
                "error": "Invalid runtime dependency batch payload",
                "results": [],
            });
        }
        if mode == RuntimeDependencyMode::Enqueue {
            return self.allow_local_batch_enqueue(&entries, policy);
        }
        self.allow_local_batch_blocking(&entries, policy)
    }

    fn allow_local_batch_enqueue(&self, entries: &[Value], policy: &LoadedPolicy) -> Value {
        let overlay = self.overlay_document();
        let mut results: Vec<Value> = Vec::new();
        let mut queued_hosts: Vec<String> = Vec::new();
        let mut queued_indices: Vec<usize> = Vec::new();
        let mut pair_cache: HashMap<String, (bool, Option<String>)> = HashMap::new();
        for entry in entries.iter().take(RUNTIME_DEPENDENCY_BATCH_LIMIT) {
            let inputs = self.candidate_inputs(policy, &overlay, true);
            let (anchor_host, dependency_host, request_type) =
                match resolve_candidate(entry, &inputs) {
                    CandidateResolution::Rejected { result } => {
                        results.push(result);
                        continue;
                    }
                    CandidateResolution::Skipped { result } => {
                        results.push(result);
                        continue;
                    }
                    CandidateResolution::Valid {
                        anchor_host,
                        dependency_host,
                        request_type,
                    } => (anchor_host, dependency_host, request_type),
                };
            let key = format!("{}|{}", anchor_host, dependency_host);
            let (ready, _) = *pair_cache.entry(key).or_insert_with(|| {
                let state = overlay_entry_state(&overlay, &anchor_host, &dependency_host);
                (state.ready, state.expires_at)
            });
            if ready {
                results.push(json!({
                    "success": true,
                    "action": ACTION_ALLOW_LOCAL,
                    "anchorHost": anchor_host,
                    "dependencyHost": dependency_host,
                    "requestType": request_type,
                    "queued": false,
                    "ready": true,
                    "runtimeDependencyState": "ready",
                    "source": RUNTIME_DEPENDENCY_SOURCE,
                }));
                continue;
            }
            let queue_started = Instant::now();
            let request_path =
                match self.write_queue_request(&anchor_host, &dependency_host, &request_type) {
                    Ok(path) => path,
                    Err(error) => {
                        results.push(json!({
                            "success": false,
                            "action": ACTION_ALLOW_LOCAL,
                            "anchorHost": anchor_host,
                            "dependencyHost": dependency_host,
                            "requestType": request_type,
                            "error": error,
                        }));
                        continue;
                    }
                };
            let queue_write_ms = queue_started.elapsed().as_millis() as i64;
            queued_hosts.push(dependency_host.clone());
            queued_indices.push(results.len());
            results.push(json!({
                "success": true,
                "action": ACTION_ALLOW_LOCAL,
                "anchorHost": anchor_host,
                "dependencyHost": dependency_host,
                "requestType": request_type,
                "queued": true,
                "ready": false,
                "runtimeDependencyState": "pending",
                "requestPath": request_path,
                "queueWriteMs": queue_write_ms,
                "source": RUNTIME_DEPENDENCY_SOURCE,
            }));
        }
        if entries.len() > RUNTIME_DEPENDENCY_BATCH_LIMIT {
            results.push(json!({
                "success": false,
                "action": ACTION_ALLOW_LOCAL,
                "error": "Runtime dependency batch limit exceeded",
            }));
        }
        let mut worker_triggered = false;
        if !queued_indices.is_empty() {
            worker_triggered = self.send_enqueue_trigger();
            let total_queue_ms: i64 = queued_indices
                .iter()
                .filter_map(|index| results.get(*index))
                .filter_map(|result| result.get("queueWriteMs").and_then(Value::as_i64))
                .sum();
            for index in &queued_indices {
                if let Some(result) = results.get_mut(*index).and_then(Value::as_object_mut) {
                    result.insert("workerTriggered".to_string(), Value::Bool(worker_triggered));
                }
            }
            self.logger.log_stage(
                "queue-written",
                &queued_hosts,
                total_queue_ms,
                &[
                    ("count".to_string(), queued_indices.len().to_string()),
                    ("mode".to_string(), "enqueue".to_string()),
                    ("workerTriggered".to_string(), worker_triggered.to_string()),
                ],
            );
        }
        let any_failed = results.iter().any(|result| {
            !result
                .get("success")
                .and_then(Value::as_bool)
                .unwrap_or(false)
        });
        json!({
            "success": !any_failed,
            "action": ACTION_ALLOW_LOCAL_BATCH,
            "mode": "enqueue",
            "count": results.len(),
            "queuedCount": queued_indices.len(),
            "workerTriggered": worker_triggered,
            "results": results,
        })
    }

    fn allow_local_batch_blocking(&self, entries: &[Value], policy: &LoadedPolicy) -> Value {
        if !cfg!(windows) {
            return self.allow_local_batch_blocking_linux(entries, policy);
        }
        let overlay = self.overlay_document();
        let mut results: Vec<Value> = Vec::new();
        let mut queued_indices: Vec<usize> = Vec::new();
        let mut queued_hosts: Vec<String> = Vec::new();
        for entry in entries.iter().take(RUNTIME_DEPENDENCY_BATCH_LIMIT) {
            let inputs = self.candidate_inputs(policy, &overlay, false);
            let (anchor_host, dependency_host, request_type) =
                match resolve_candidate(entry, &inputs) {
                    CandidateResolution::Rejected { result } => {
                        results.push(result);
                        continue;
                    }
                    CandidateResolution::Skipped { result } => {
                        results.push(result);
                        continue;
                    }
                    CandidateResolution::Valid {
                        anchor_host,
                        dependency_host,
                        request_type,
                    } => (anchor_host, dependency_host, request_type),
                };
            let queue_started = Instant::now();
            let request_path =
                match self.write_queue_request(&anchor_host, &dependency_host, &request_type) {
                    Ok(path) => path,
                    Err(error) => {
                        results.push(json!({
                            "success": false,
                            "action": ACTION_ALLOW_LOCAL,
                            "anchorHost": anchor_host,
                            "dependencyHost": dependency_host,
                            "requestType": request_type,
                            "error": error,
                        }));
                        continue;
                    }
                };
            let queue_write_ms = queue_started.elapsed().as_millis() as i64;
            queued_hosts.push(dependency_host.clone());
            queued_indices.push(results.len());
            results.push(json!({
                "success": true,
                "action": ACTION_ALLOW_LOCAL,
                "anchorHost": anchor_host,
                "dependencyHost": dependency_host,
                "requestType": request_type,
                "queued": true,
                "requestPath": request_path,
                "queueWriteMs": queue_write_ms,
                "source": RUNTIME_DEPENDENCY_SOURCE,
            }));
        }
        if entries.len() > RUNTIME_DEPENDENCY_BATCH_LIMIT {
            results.push(json!({
                "success": false,
                "action": ACTION_ALLOW_LOCAL,
                "error": "Runtime dependency batch limit exceeded",
            }));
        }
        let mut unique_hosts: Vec<String> = Vec::new();
        for host in &queued_hosts {
            if !unique_hosts.contains(host) {
                unique_hosts.push(host.clone());
            }
        }
        let mut total_queue_ms: i64 = 0;
        for index in &queued_indices {
            if let Some(result) = results.get(*index) {
                total_queue_ms += result
                    .get("queueWriteMs")
                    .and_then(Value::as_i64)
                    .unwrap_or(0);
            }
        }
        let mut top_trigger_ms = 0i64;
        let mut top_wait_ms = 0i64;
        let mut top_elapsed_ms = 0i64;
        let mut top_fast = false;
        let mut top_fallback = false;
        let mut top_task_name = String::new();
        if !unique_hosts.is_empty() {
            self.logger.log_stage(
                "queue-written",
                &unique_hosts,
                total_queue_ms,
                &[("count".to_string(), queued_indices.len().to_string())],
            );
            let outcome = self.update_task(&[], &unique_hosts, "", 14);
            self.logger.log_stage(
                "readiness-observed",
                &unique_hosts,
                0,
                &[
                    ("ready".to_string(), outcome.success.to_string()),
                    ("worker".to_string(), outcome.worker.to_string()),
                    (
                        "updateTriggerMs".to_string(),
                        outcome.update_trigger_ms.to_string(),
                    ),
                    (
                        "updateWaitMs".to_string(),
                        outcome.update_wait_ms.to_string(),
                    ),
                    ("updateTaskName".to_string(), outcome.task_name.clone()),
                ],
            );
            top_trigger_ms = outcome.update_trigger_ms;
            top_wait_ms = outcome.update_wait_ms;
            top_elapsed_ms = outcome.elapsed_ms;
            top_fast = outcome.fast_path;
            top_fallback = outcome.fallback;
            top_task_name = outcome.task_name.clone();
            for index in &queued_indices {
                if let Some(result) = results.get_mut(*index).and_then(Value::as_object_mut) {
                    if !outcome.success {
                        result.insert("success".to_string(), Value::Bool(false));
                        result.insert(
                            "runtimeDependencyState".to_string(),
                            Value::String("error".to_string()),
                        );
                        if let Some(error) = outcome.result.get("error") {
                            result.insert("error".to_string(), error.clone());
                        }
                    } else {
                        result.insert("ready".to_string(), Value::Bool(true));
                        result.insert(
                            "runtimeDependencyState".to_string(),
                            Value::String("ready".to_string()),
                        );
                    }
                    result.insert(
                        "updateTriggerMs".to_string(),
                        json!(outcome.update_trigger_ms),
                    );
                    result.insert("updateWaitMs".to_string(), json!(outcome.update_wait_ms));
                    result.insert("updateElapsedMs".to_string(), json!(outcome.elapsed_ms));
                    result.insert(
                        "runtimeDependencyFastPath".to_string(),
                        Value::Bool(outcome.fast_path),
                    );
                    result.insert(
                        "runtimeDependencyFallback".to_string(),
                        Value::Bool(outcome.fallback),
                    );
                    result.insert(
                        "runtimeDependencyWorker".to_string(),
                        Value::Bool(outcome.worker),
                    );
                    result.insert(
                        "updateTaskName".to_string(),
                        Value::String(outcome.task_name.clone()),
                    );
                }
            }
        }
        let any_failed = results.iter().any(|result| {
            !result
                .get("success")
                .and_then(Value::as_bool)
                .unwrap_or(false)
        });
        json!({
            "success": !any_failed,
            "action": ACTION_ALLOW_LOCAL_BATCH,
            "count": results.len(),
            "queuedCount": queued_indices.len(),
            "queueWriteMs": total_queue_ms,
            "updateTriggerMs": top_trigger_ms,
            "updateWaitMs": top_wait_ms,
            "updateElapsedMs": top_elapsed_ms,
            "runtimeDependencyFastPath": top_fast,
            "runtimeDependencyFallback": top_fallback,
            "updateTaskName": top_task_name,
            "results": results,
        })
    }

    fn note_dependency_ready_transition(
        &mut self,
        anchor_host: &str,
        dependency_host: &str,
        ready: bool,
    ) {
        let key = format!(
            "{}|{}",
            anchor_host.to_ascii_lowercase(),
            dependency_host.to_ascii_lowercase()
        );
        let previous = self.dependency_ready_state.insert(key, ready);
        if ready && previous != Some(true) {
            self.logger.log_stage(
                "runtime-dependency-ready-transition",
                std::slice::from_ref(&dependency_host.to_string()),
                0,
                &[("anchorHost".to_string(), anchor_host.to_string())],
            );
        }
    }

    fn check_local_dependency_action(&mut self, message: &Value) -> Value {
        if has_sensitive_field(message) {
            return json!({
                "success": false,
                "action": ACTION_CHECK_LOCAL,
                "error": "Sensitive fields are not accepted",
            });
        }
        let entries = Self::batch_entries(message);
        let overlay = self.overlay_document();
        if !entries.is_empty() {
            let mut results: Vec<Value> = Vec::new();
            for entry in entries.iter().take(RUNTIME_DEPENDENCY_BATCH_LIMIT) {
                let anchor_host = normalize_message_host(entry, "anchorHost");
                let dependency_host = normalize_message_host(entry, "dependencyHost");
                let (Some(anchor_host), Some(dependency_host)) = (anchor_host, dependency_host)
                else {
                    results.push(json!({
                        "success": false,
                        "action": ACTION_CHECK_LOCAL,
                        "error": "Invalid runtime dependency payload",
                    }));
                    continue;
                };
                let state = entry_state(&overlay, &anchor_host, &dependency_host);
                let mut result = Map::new();
                result.insert("success".to_string(), Value::Bool(true));
                result.insert("action".to_string(), json!(ACTION_CHECK_LOCAL));
                result.insert("anchorHost".to_string(), json!(anchor_host));
                result.insert("dependencyHost".to_string(), json!(dependency_host));
                result.insert("ready".to_string(), Value::Bool(state.ready));
                result.insert(
                    "runtimeDependencyState".to_string(),
                    json!(state.runtime_dependency_state()),
                );
                if let Some(expires_at) = state.expires_at {
                    result.insert("expiresAt".to_string(), json!(expires_at));
                }
                self.note_dependency_ready_transition(&anchor_host, &dependency_host, state.ready);
                results.push(Value::Object(result));
            }
            if entries.len() > RUNTIME_DEPENDENCY_BATCH_LIMIT {
                results.push(json!({
                    "success": false,
                    "action": ACTION_CHECK_LOCAL,
                    "error": "Runtime dependency batch limit exceeded",
                }));
            }
            let any_failed = results.iter().any(|result| {
                !result
                    .get("success")
                    .and_then(Value::as_bool)
                    .unwrap_or(false)
            });
            return json!({
                "success": !any_failed,
                "action": ACTION_CHECK_LOCAL,
                "count": results.len(),
                "results": results,
            });
        }
        let anchor_host = normalize_message_host(message, "anchorHost");
        let dependency_host = normalize_message_host(message, "dependencyHost");
        let (Some(anchor_host), Some(dependency_host)) = (anchor_host, dependency_host) else {
            return json!({
                "success": false,
                "action": ACTION_CHECK_LOCAL,
                "error": "Invalid runtime dependency payload",
            });
        };
        let state = entry_state(&overlay, &anchor_host, &dependency_host);
        self.note_dependency_ready_transition(&anchor_host, &dependency_host, state.ready);
        let mut result = Map::new();
        result.insert("success".to_string(), Value::Bool(true));
        result.insert("action".to_string(), json!(ACTION_CHECK_LOCAL));
        result.insert("anchorHost".to_string(), json!(anchor_host));
        result.insert("dependencyHost".to_string(), json!(dependency_host));
        result.insert("ready".to_string(), Value::Bool(state.ready));
        result.insert(
            "runtimeDependencyState".to_string(),
            json!(state.runtime_dependency_state()),
        );
        if let Some(expires_at) = state.expires_at {
            result.insert("expiresAt".to_string(), json!(expires_at));
        }
        Value::Object(result)
    }

    fn allow_local_batch_blocking_linux(&self, entries: &[Value], policy: &LoadedPolicy) -> Value {
        let overlay = self.overlay_document();
        let mut results: Vec<Value> = Vec::new();
        let mut queued_indices: Vec<usize> = Vec::new();
        let mut queued_pairs: Vec<(String, String)> = Vec::new();
        for entry in entries.iter().take(RUNTIME_DEPENDENCY_BATCH_LIMIT) {
            let inputs = self.candidate_inputs(policy, &overlay, true);
            let (anchor_host, dependency_host, request_type) =
                match resolve_candidate(entry, &inputs) {
                    CandidateResolution::Rejected { result } => {
                        results.push(result);
                        continue;
                    }
                    CandidateResolution::Skipped { result } => {
                        results.push(result);
                        continue;
                    }
                    CandidateResolution::Valid {
                        anchor_host,
                        dependency_host,
                        request_type,
                    } => (anchor_host, dependency_host, request_type),
                };
            if let Err(error) =
                self.write_queue_request(&anchor_host, &dependency_host, &request_type)
            {
                results.push(json!({
                    "success": false,
                    "action": ACTION_ALLOW_LOCAL,
                    "anchorHost": anchor_host,
                    "dependencyHost": dependency_host,
                    "requestType": request_type,
                    "error": error,
                }));
                continue;
            }
            queued_pairs.push((anchor_host.clone(), dependency_host.clone()));
            queued_indices.push(results.len());
            results.push(json!({
                "success": true,
                "action": ACTION_ALLOW_LOCAL,
                "anchorHost": anchor_host,
                "dependencyHost": dependency_host,
                "requestType": request_type,
                "queued": true,
                "source": RUNTIME_DEPENDENCY_SOURCE,
            }));
        }
        if entries.len() > RUNTIME_DEPENDENCY_BATCH_LIMIT {
            results.push(json!({
                "success": false,
                "action": ACTION_ALLOW_LOCAL,
                "error": "Runtime dependency batch limit exceeded",
            }));
        }
        if !queued_pairs.is_empty() {
            let _ = self.wait_for_overlay_entries(&queued_pairs);
            for index in &queued_indices {
                let pair = results
                    .get(*index)
                    .map(|result| {
                        (
                            result
                                .get("anchorHost")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .to_string(),
                            result
                                .get("dependencyHost")
                                .and_then(Value::as_str)
                                .unwrap_or("")
                                .to_string(),
                        )
                    })
                    .unwrap_or_default();
                let ready = self.overlay_entry_ready(&pair.0, &pair.1);
                if let Some(result) = results.get_mut(*index).and_then(Value::as_object_mut) {
                    result.insert("ready".to_string(), Value::Bool(ready));
                    result.insert(
                        "runtimeDependencyState".to_string(),
                        Value::String(if ready { "ready" } else { "pending" }.to_string()),
                    );
                }
            }
        }
        let any_failed = results.iter().any(|result| {
            !result
                .get("success")
                .and_then(Value::as_bool)
                .unwrap_or(false)
        });
        json!({
            "success": !any_failed,
            "action": ACTION_ALLOW_LOCAL_BATCH,
            "count": results.len(),
            "queuedCount": queued_indices.len(),
            "results": results,
        })
    }

    // -----------------------------------------------------------------------
    // Diagnostics / activity
    // -----------------------------------------------------------------------

    fn report_diagnostics_action(&mut self, message: &Value) -> Value {
        let now = current_unix_seconds();
        if self.diagnostics_limiter.record(now) {
            return json!({
                "success": true,
                "action": "report-extension-diagnostics",
                "written": 0,
                "rateLimited": true,
            });
        }
        let received = message
            .get("events")
            .and_then(Value::as_array)
            .map(|items| items.len())
            .unwrap_or(0);
        let (events, dropped) = sanitize_diagnostic_events(message);
        let written = events.len();
        for event in &events {
            let serialized = serde_json::to_string(event).unwrap_or_else(|_| "{}".to_string());
            self.logger
                .write(&format!("stage=extension-diagnostic {}", serialized));
        }
        if !self.diagnostics_first_logged {
            self.diagnostics_first_logged = true;
            self.logger.write(&format!(
                "stage=extension-diagnostic-batch first=true received={} written={} dropped={} pid={}",
                received,
                written,
                dropped,
                std::process::id()
            ));
        }
        json!({
            "success": true,
            "action": "report-extension-diagnostics",
            "written": written,
            "dropped": dropped,
        })
    }

    fn record_browser_activity_action(&self) -> Value {
        match openpath_core::activity::record_browser_activity(
            &self.paths.activity_path,
            current_unix_seconds(),
        ) {
            Ok(record) => json!({
                "success": true,
                "action": "record-browser-activity",
                "lastActivityAt": record.last_activity_at,
                "activityCount": record.activity_count,
            }),
            Err(error) => json!({
                "success": false,
                "action": "record-browser-activity",
                "error": error,
            }),
        }
    }

    // -----------------------------------------------------------------------
    // Captive portal recovery
    // -----------------------------------------------------------------------

    fn recent_success_marker(
        &self,
        trigger_host: &str,
        configured_domains: &[String],
    ) -> Option<openpath_core::captive_portal::ActiveMarker> {
        let raw = read_text_shared(&self.paths.captive_marker_path);
        if raw.trim().is_empty() {
            return None;
        }
        let now = current_unix_seconds();
        let modified = file_modified_seconds(&self.paths.captive_marker_path).unwrap_or(0);
        let marker = parse_active_marker(&raw, modified, now)?;
        if now - marker.modified_seconds > RECENT_SUCCESS_SECONDS {
            return None;
        }
        let summary = marker_summary(&marker.payload, trigger_host, configured_domains);
        let eligible = summary.recent_success_eligible
            && summary.limited_mode_ready
            && summary.fallback_mode != "passthrough"
            && summary.active_marker_mode != "passthrough"
            && (trigger_host.is_empty()
                || summary.allowed_hosts.contains(&trigger_host.to_string()))
            && summary.configured_captive_portal_domains_applied;
        if eligible {
            Some(marker)
        } else {
            None
        }
    }

    fn recover_captive_portal_action_with_timeout(
        &self,
        message: &Value,
        _state: &Map<String, Value>,
        timeout_seconds: u64,
    ) -> Value {
        let operation = message
            .get("operation")
            .and_then(Value::as_str)
            .map(|value| value.trim().to_ascii_lowercase())
            .filter(|value| value == "open" || value == "reconcile")
            .unwrap_or_else(|| "open".to_string());
        let portal_state = message
            .get("portalState")
            .and_then(Value::as_str)
            .filter(|value| !value.is_empty())
            .unwrap_or("Unknown")
            .to_string();
        let source = message
            .get("source")
            .and_then(Value::as_str)
            .filter(|value| !value.is_empty())
            .unwrap_or("native-host")
            .to_string();
        let trigger_host = normalize_message_host(message, "triggerHost").unwrap_or_default();
        let portal_recovery_hosts = recovery_hosts(
            &trigger_host,
            message.get("portalRecoveryHosts").unwrap_or(&Value::Null),
        );
        if operation == "open" && trigger_host.is_empty() {
            return invalid_host_response();
        }
        let configured = self.configured_portal_domains();
        if operation == "open" {
            if let Some(marker) = self.recent_success_marker(&trigger_host, &configured) {
                return recent_success_response(
                    &marker,
                    &trigger_host,
                    &operation,
                    &portal_recovery_hosts,
                    &configured,
                );
            }
        }
        let request_id = platform::new_request_id_32hex();
        if !is_valid_request_id(&request_id) {
            return json!({
                "success": false,
                "action": ACTION_RECOVER,
                "error": "Failed to allocate recovery request id",
            });
        }
        if let Err(error) = fs::create_dir_all(&self.paths.recovery_queue_dir) {
            return recovery_queue_write_failed_response(
                &operation,
                &trigger_host,
                &request_id,
                &error.to_string(),
            );
        }
        let created_at = platform::current_utc_iso();
        let payload = recovery_request_payload(
            &request_id,
            &operation,
            &trigger_host,
            &portal_recovery_hosts,
            &portal_state,
            &source,
            message.get("tabId"),
            &created_at,
        );
        let serialized = match serde_json::to_string(&payload) {
            Ok(text) => text,
            Err(error) => {
                return recovery_queue_write_failed_response(
                    &operation,
                    &trigger_host,
                    &request_id,
                    &error.to_string(),
                );
            }
        };
        if let Err(error) = atomic_write_queue_file(
            &self.paths.recovery_queue_dir,
            &format!("{}.json", request_id),
            serialized.as_bytes(),
            Some(0o600),
        ) {
            return recovery_queue_write_failed_response(
                &operation,
                &trigger_host,
                &request_id,
                &error,
            );
        }
        platform::notify_daemon(&self.paths, "captive-portal-recovery");

        let bounded_timeout_seconds = timeout_seconds.clamp(1, 90);
        let mut task_result: Option<Value> = None;
        if cfg!(windows) {
            let trigger_started = Instant::now();
            let triggered = platform::run_scheduled_task(RECOVERY_TASK_NAME);
            let trigger_ms = trigger_started.elapsed().as_millis() as i64;
            if !triggered {
                task_result = Some(json!({
                    "success": false,
                    "taskName": RECOVERY_TASK_NAME,
                    "taskState": "",
                    "exitCode": 1,
                    "triggerMs": trigger_ms,
                    "waitMs": 0,
                    "error": "schtasks exit code 1",
                }));
                attach_task_diagnostics(&mut task_result, RECOVERY_TASK_NAME);
            } else {
                let result_path = self
                    .paths
                    .recovery_result_dir
                    .join(format!("{}.json", request_id));
                let (ready, wait_ms) =
                    platform::wait_condition(bounded_timeout_seconds, 250, || {
                        result_path.is_file()
                    });
                let mut value = json!({
                    "success": true,
                    "taskName": RECOVERY_TASK_NAME,
                    "triggerMs": trigger_ms,
                    "waitMs": wait_ms,
                });
                if !ready {
                    if let Some(object) = value.as_object_mut() {
                        object.insert("timedOut".to_string(), Value::Bool(true));
                        object.insert(
                            "error".to_string(),
                            json!("Timed out waiting for task condition"),
                        );
                    }
                } else if let Some(object) = value.as_object_mut() {
                    object.insert("timedOut".to_string(), Value::Bool(false));
                }
                task_result = Some(value);
                if !ready {
                    attach_task_diagnostics(&mut task_result, RECOVERY_TASK_NAME);
                }
            }
        }
        let envelope = self.read_recovery_result_envelope(&request_id);
        if let Some(result) = envelope.result.as_ref() {
            return self.build_recovery_result_response(
                &operation,
                &trigger_host,
                &request_id,
                result,
                &envelope.classification,
                task_result.as_ref(),
                &portal_recovery_hosts,
                &configured,
            );
        }
        let classification = classify_recovery_queue(
            &envelope.classification,
            task_result.as_ref(),
            None,
            &operation,
            false,
        );
        let task_error = task_result
            .as_ref()
            .and_then(|value| value.get("error"))
            .and_then(Value::as_str)
            .unwrap_or("");
        let error = if task_error.is_empty() {
            "Timed out waiting for captive portal recovery result".to_string()
        } else {
            task_error.to_string()
        };
        let task_name = task_result
            .as_ref()
            .and_then(|value| value.get("taskName"))
            .and_then(Value::as_str)
            .filter(|value| !value.is_empty())
            .unwrap_or(RECOVERY_TASK_NAME);
        let trigger_ms = task_result
            .as_ref()
            .and_then(|value| value.get("triggerMs"))
            .and_then(Value::as_i64)
            .unwrap_or(0);
        let wait_ms = task_result
            .as_ref()
            .and_then(|value| value.get("waitMs"))
            .and_then(Value::as_i64)
            .unwrap_or(0);
        let mut response = json!({
            "success": false,
            "action": ACTION_RECOVER,
            "operation": operation,
            "state": "Timeout",
            "portalModeActive": false,
            "triggerHost": trigger_host,
            "requestId": request_id,
            "taskName": task_name,
            "triggerMs": trigger_ms,
            "waitMs": wait_ms,
            "recoveryQueueClassification": classification,
            "error": error,
        });
        self.add_recovery_diagnostics(&mut response, task_result.as_ref());
        response
    }

    fn read_recovery_result_envelope(&self, request_id: &str) -> RecoveryEnvelope {
        let result_root = &self.paths.recovery_result_dir;
        let result_path = result_root.join(format!("{}.json", request_id));
        if !result_path.is_file() {
            let stale = fs::read_dir(result_root)
                .map(|mut entries| entries.next().is_some())
                .unwrap_or(false);
            return RecoveryEnvelope {
                result: None,
                classification: if stale {
                    "stale-result".to_string()
                } else {
                    "missing-result".to_string()
                },
            };
        }
        let Some(object) = crate::paths::read_json_object(&result_path) else {
            return RecoveryEnvelope {
                result: None,
                classification: "stale-result".to_string(),
            };
        };
        let Some(result_request_id) = object.get("requestId").and_then(Value::as_str) else {
            return RecoveryEnvelope {
                result: None,
                classification: "stale-result".to_string(),
            };
        };
        if !result_request_id.eq_ignore_ascii_case(request_id) {
            return RecoveryEnvelope {
                result: None,
                classification: "stale-result".to_string(),
            };
        }
        RecoveryEnvelope {
            result: Some(Value::Object(object)),
            classification: "success".to_string(),
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn build_recovery_result_response(
        &self,
        operation: &str,
        trigger_host: &str,
        request_id: &str,
        result: &Value,
        read_classification: &str,
        task_result: Option<&Value>,
        portal_recovery_hosts: &[String],
        configured: &[String],
    ) -> Value {
        let state = result
            .get("state")
            .and_then(Value::as_str)
            .filter(|value| !value.is_empty())
            .unwrap_or("Unknown");
        let portal_mode_active = result
            .get("portalModeActive")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let result_success = result
            .get("success")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let protected_mode_restored = result
            .get("protectedModeRestored")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let allowed_hosts = string_list_value(result.get("allowedHosts"));
        let result_recovery_hosts = if result.get("portalRecoveryHosts").is_some() {
            string_list_value(result.get("portalRecoveryHosts"))
        } else {
            portal_recovery_hosts.to_vec()
        };
        let configured_final = if result.get("configuredCaptivePortalDomains").is_some() {
            string_list_value(result.get("configuredCaptivePortalDomains"))
        } else {
            configured.to_vec()
        };
        let effective_exact_hosts = if result.get("effectiveExactHosts").is_some() {
            string_list_value(result.get("effectiveExactHosts"))
        } else {
            let mut combined = allowed_hosts.clone();
            combined.extend(configured_final.clone());
            combined
                .iter()
                .map(|value| value.trim().trim_end_matches('.').to_ascii_lowercase())
                .filter(|value| !value.is_empty())
                .fold(Vec::new(), |mut acc, item| {
                    if !acc.contains(&item) {
                        acc.push(item);
                    }
                    acc
                })
        };
        let configured_applied = if result
            .get("configuredCaptivePortalDomainsApplied")
            .is_some()
        {
            result
                .get("configuredCaptivePortalDomainsApplied")
                .and_then(Value::as_bool)
                .unwrap_or(false)
        } else {
            configured_final
                .iter()
                .all(|domain| allowed_hosts.contains(domain))
        };
        let recovery_hosts_applied = result
            .get("recoveryHostsApplied")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let limited_mode_ready = result
            .get("limitedModeReady")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let mut exact_recovery_host_applied = recovery_hosts_applied;
        if !trigger_host.is_empty() {
            exact_recovery_host_applied &= allowed_hosts.contains(&trigger_host.to_string());
        }
        let local_dns_loopback_restored = result
            .get("localDnsLoopbackRestored")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let acrylic_normal_restored = result
            .get("acrylicNormalRestored")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let dns_resolution_healthy = result
            .get("dnsResolutionHealthy")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let sinkhole_healthy = result
            .get("sinkholeHealthy")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let firewall_expected_active = result
            .get("firewallExpectedActive")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let firewall_healthy = result
            .get("firewallHealthy")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let marker_cleared = result
            .get("markerCleared")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let post_auth_restored = protected_mode_restored
            && local_dns_loopback_restored
            && acrylic_normal_restored
            && dns_resolution_healthy
            && sinkhole_healthy
            && (!firewall_expected_active || firewall_healthy)
            && marker_cleared;
        let operation_succeeded = if operation == "reconcile" {
            result_success && state == "Authenticated" && !portal_mode_active && post_auth_restored
        } else {
            result_success
                && ((state == "Portal"
                    && portal_mode_active
                    && exact_recovery_host_applied
                    && limited_mode_ready
                    && configured_applied)
                    || (state == "Authenticated" && !portal_mode_active && post_auth_restored))
        };
        let classification = classify_recovery_queue(
            read_classification,
            task_result,
            Some(result),
            operation,
            operation_succeeded,
        );
        let task_name = task_result
            .and_then(|value| value.get("taskName"))
            .and_then(Value::as_str)
            .filter(|value| !value.is_empty())
            .unwrap_or(RECOVERY_TASK_NAME);
        let trigger_ms = task_result
            .and_then(|value| value.get("triggerMs"))
            .and_then(Value::as_i64)
            .unwrap_or(0);
        let wait_ms = task_result
            .and_then(|value| value.get("waitMs"))
            .and_then(Value::as_i64)
            .unwrap_or(0);
        json!({
            "success": operation_succeeded,
            "action": ACTION_RECOVER,
            "operation": operation,
            "state": state,
            "portalModeActive": portal_mode_active,
            "triggerHost": trigger_host,
            "requestId": request_id,
            "taskName": task_name,
            "triggerMs": trigger_ms,
            "waitMs": wait_ms,
            "recoveryQueueClassification": classification,
            "portalExitRoute": result.get("portalExitRoute").and_then(Value::as_str).unwrap_or(""),
            "localDnsLoopbackRestored": local_dns_loopback_restored,
            "acrylicNormalRestored": acrylic_normal_restored,
            "dnsResolutionHealthy": dns_resolution_healthy,
            "sinkholeHealthy": sinkhole_healthy,
            "firewallExpectedActive": firewall_expected_active,
            "firewallHealthy": firewall_healthy,
            "markerCleared": marker_cleared,
            "protectedModeRestored": protected_mode_restored,
            "activeMarkerMode": result.get("activeMarkerMode").and_then(Value::as_str).unwrap_or(""),
            "allowedHosts": allowed_hosts,
            "effectiveExactHosts": effective_exact_hosts,
            "configuredCaptivePortalDomains": configured_final,
            "configuredCaptivePortalDomainsApplied": configured_applied,
            "portalRecoveryHosts": result_recovery_hosts,
            "bootstrapHosts": string_list_value(result.get("bootstrapHosts")),
            "redirectHosts": string_list_value(result.get("redirectHosts")),
            "resourceHosts": string_list_value(result.get("resourceHosts")),
            "observedRuntimeHosts": string_list_value(result.get("observedRuntimeHosts")),
            "pendingRuntimeHosts": string_list_value(result.get("pendingRuntimeHosts")),
            "discoveryTruncated": result.get("discoveryTruncated").and_then(Value::as_bool).unwrap_or(false),
            "fallbackMode": result.get("fallbackMode").and_then(Value::as_str).filter(|value| !value.is_empty()).unwrap_or("none"),
            "limitedModeReady": limited_mode_ready,
            "recoveryHostsApplied": recovery_hosts_applied,
            "recentSuccessEligible": result.get("recentSuccessEligible").and_then(Value::as_bool).unwrap_or(false),
        })
    }

    fn add_recovery_diagnostics(&self, response: &mut Value, task_result: Option<&Value>) {
        let Some(object) = response.as_object_mut() else {
            return;
        };
        if let Some(task) = task_result.and_then(Value::as_object) {
            for key in [
                "taskState",
                "taskLastResult",
                "taskLastResultHex",
                "taskLastRunTime",
                "taskNextRunTime",
                "taskNumberOfMissedRuns",
                "taskDiagnosticsError",
            ] {
                if let Some(value) = task.get(key) {
                    object.insert(key.to_string(), value.clone());
                }
            }
        }
        let queue = snapshot_directory(&self.paths.recovery_queue_dir, None);
        let results = snapshot_directory(&self.paths.recovery_result_dir, None);
        let progress = snapshot_directory(&self.paths.recovery_progress_dir, Some("phase"));
        object.insert(
            "queuePath".to_string(),
            json!(self.paths.recovery_queue_dir.to_string_lossy()),
        );
        object.insert(
            "resultPath".to_string(),
            json!(self.paths.recovery_result_dir.to_string_lossy()),
        );
        object.insert(
            "progressPath".to_string(),
            json!(self.paths.recovery_progress_dir.to_string_lossy()),
        );
        object.insert("queueFileCount".to_string(), json!(queue.count));
        object.insert("resultFileCount".to_string(), json!(results.count));
        object.insert("progressFileCount".to_string(), json!(progress.count));
        object.insert("pendingRequestIds".to_string(), json!(queue.request_ids));
        object.insert("resultRequestIds".to_string(), json!(results.request_ids));
        object.insert(
            "progressRequestIds".to_string(),
            json!(progress.request_ids),
        );
        object.insert(
            "latestProgressPhase".to_string(),
            json!(progress.latest_phase),
        );
    }
}

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

trait IntoNonempty {
    fn into_nonempty(self) -> Option<String>;
}

impl IntoNonempty for String {
    fn into_nonempty(self) -> Option<String> {
        if self.trim().is_empty() {
            None
        } else {
            Some(self)
        }
    }
}

fn should_echo_id(value: &Value) -> bool {
    match value {
        Value::Null => false,
        Value::String(text) => !text.trim().is_empty(),
        _ => true,
    }
}

fn portal_recovery_probe_requested(message: &Value) -> bool {
    let error_name = message.get("error").and_then(Value::as_str).unwrap_or("");
    let source = message.get("source").and_then(Value::as_str).unwrap_or("");
    source == "blocked-screen-navigation"
        && matches!(
            error_name,
            "NS_ERROR_UNKNOWN_HOST" | "NS_ERROR_CONNECTION_REFUSED" | "NS_ERROR_NET_TIMEOUT"
        )
}

fn state_dependency_domains(state: &Map<String, Value>) -> Vec<String> {
    let mut domains: Vec<String> = Vec::new();
    if let Some(items) = state
        .get("runtimeDependencyDomains")
        .and_then(Value::as_array)
    {
        for item in items {
            if let Some(value) = item.as_str() {
                if let Some(normalized) = normalize_host(value) {
                    if !domains.contains(&normalized) {
                        domains.push(normalized);
                    }
                }
            }
        }
    }
    domains
}

/// Applied and unexpired overlay dependencies.
fn overlay_dependency_domains(overlay: &OverlayDocument) -> Vec<String> {
    let mut domains: Vec<String> = Vec::new();
    let now = current_unix_seconds();
    for entry in &overlay.entries {
        if !entry_is_ready(entry, overlay.generation, overlay.applied_generation) {
            continue;
        }
        if let Some(expires_at) = entry.get("expiresAt") {
            if !expires_at.is_null() {
                let Some(parsed) = expires_at.as_str().and_then(parse_iso8601_utc) else {
                    continue;
                };
                if parsed <= now {
                    continue;
                }
            }
        }
        if let Some(normalized) = entry
            .get("dependencyHost")
            .and_then(Value::as_str)
            .and_then(normalize_host)
        {
            if !domains.contains(&normalized) {
                domains.push(normalized);
            }
        }
    }
    domains
}

fn message_domains(message: &Value) -> Vec<String> {
    let raw = message
        .get("domains")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    valid_check_domains(&raw, MAX_DOMAINS)
}

fn join_domains(first: &[String], second: &[String]) -> String {
    let mut all: Vec<String> = first.to_vec();
    all.extend(second.iter().cloned());
    all.join(", ")
}

fn insert_update_timings(result: &mut Map<String, Value>, outcome: &TaskOutcome) {
    result.insert(
        "updateTriggerMs".to_string(),
        json!(outcome.update_trigger_ms),
    );
    result.insert("updateWaitMs".to_string(), json!(outcome.update_wait_ms));
    result.insert("updateElapsedMs".to_string(), json!(outcome.elapsed_ms));
    result.insert(
        "runtimeDependencyFastPath".to_string(),
        Value::Bool(outcome.fast_path),
    );
    result.insert(
        "runtimeDependencyFallback".to_string(),
        Value::Bool(outcome.fallback),
    );
    result.insert(
        "runtimeDependencyWorker".to_string(),
        Value::Bool(outcome.worker),
    );
    result.insert(
        "updateTaskName".to_string(),
        Value::String(outcome.task_name.clone()),
    );
}

fn string_list_value(value: Option<&Value>) -> Vec<String> {
    match value {
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(Value::as_str)
            .map(str::trim)
            .filter(|text| !text.is_empty())
            .map(ToString::to_string)
            .collect(),
        Some(Value::String(text)) if !text.trim().is_empty() => vec![text.trim().to_string()],
        _ => Vec::new(),
    }
}

struct RecoveryEnvelope {
    result: Option<Value>,
    classification: String,
}

fn cached_portal_signal(
    cache: &HashMap<String, (Instant, String)>,
    cache_key: &str,
    cooldown_seconds: u64,
    now: Instant,
) -> Option<String> {
    cache.get(cache_key).and_then(|(probed_at, signal)| {
        if now.duration_since(*probed_at) < Duration::from_secs(cooldown_seconds.max(1)) {
            Some(signal.clone())
        } else {
            None
        }
    })
}

fn acquire_update_trigger_lock(paths: &HostPaths) -> Option<std::fs::File> {
    let lock_dir = paths
        .log_path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or(&paths.data_dir);
    let lock_path = lock_dir.join("update-trigger.lock");
    if let Some(parent) = lock_path.parent() {
        let _ = fs::create_dir_all(parent);
    }
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(&lock_path)
        .ok()?;
    file.lock().ok()?;
    Some(file)
}

fn atomic_write_queue_file(
    directory: &Path,
    filename: &str,
    bytes: &[u8],
    unix_mode: Option<u32>,
) -> Result<PathBuf, String> {
    #[cfg(not(unix))]
    let _ = unix_mode;
    let target_path = directory.join(filename);
    let temp_stem = filename.trim_end_matches(".json");
    let temp_path = directory.join(format!(".tmp-{}-{}", std::process::id(), temp_stem));
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    if let Some(mode) = unix_mode {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(mode);
    }
    let write_result = (|| -> io::Result<()> {
        let mut file = options.open(&temp_path)?;
        file.write_all(bytes)?;
        file.flush()?;
        drop(file);
        fs::rename(&temp_path, &target_path)
    })();
    if let Err(error) = write_result {
        let _ = fs::remove_file(&temp_path);
        return Err(error.to_string());
    }
    Ok(target_path)
}

fn recovery_queue_write_failed_response(
    operation: &str,
    trigger_host: &str,
    request_id: &str,
    error: &str,
) -> Value {
    json!({
        "success": false,
        "action": ACTION_RECOVER,
        "operation": operation,
        "state": "TriggerFailed",
        "portalModeActive": false,
        "triggerHost": trigger_host,
        "requestId": request_id,
        "taskName": RECOVERY_TASK_NAME,
        "triggerMs": 0,
        "waitMs": 0,
        "error": format!("Failed to write captive portal recovery request: {}", error),
    })
}

fn attach_task_diagnostics(task_result: &mut Option<Value>, task_name: &str) {
    #[cfg(windows)]
    {
        let diagnostics = platform::query_scheduled_task_diagnostics(task_name);
        if let Some(Value::Object(object)) = task_result.as_mut() {
            if let Some(diagnostics_object) = diagnostics.as_object() {
                for (key, value) in diagnostics_object {
                    object.insert(key.clone(), value.clone());
                }
            }
        }
    }
    #[cfg(not(windows))]
    {
        let _ = (task_result, task_name);
    }
}

fn classify_recovery_queue(
    read_classification: &str,
    task_result: Option<&Value>,
    result: Option<&Value>,
    operation: &str,
    operation_succeeded: bool,
) -> String {
    if let Some(result) = result {
        let state = result.get("state").and_then(Value::as_str).unwrap_or("");
        let portal_exit_route = result
            .get("portalExitRoute")
            .and_then(Value::as_str)
            .unwrap_or("");
        if state == "Authenticated"
            && !operation_succeeded
            && (portal_exit_route.contains("authenticated-restore-failed")
                || operation == "reconcile")
        {
            return "authenticated-restore-failed".to_string();
        }
        return "success".to_string();
    }
    if let Some(task) = task_result {
        let task_state = task.get("taskState").and_then(Value::as_str).unwrap_or("");
        let task_error = task.get("error").and_then(Value::as_str).unwrap_or("");
        let state_lower = task_state.to_ascii_lowercase();
        let error_lower = task_error.to_ascii_lowercase();
        if state_lower.contains("disabled")
            || state_lower.contains("deshabilitad")
            || error_lower.contains("disabled")
            || error_lower.contains("deshabilitad")
        {
            return "task-disabled".to_string();
        }
        let timed_out = task
            .get("timedOut")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        if timed_out || error_lower.contains("timed out") || error_lower.contains("timeout") {
            return "task-timeout".to_string();
        }
    }
    if read_classification == "stale-result" {
        return "stale-result".to_string();
    }
    "missing-result".to_string()
}

struct DirectorySnapshot {
    count: usize,
    request_ids: Vec<String>,
    latest_phase: String,
}

fn snapshot_directory(path: &Path, phase_property: Option<&str>) -> DirectorySnapshot {
    let mut files: Vec<PathBuf> = fs::read_dir(path)
        .map(|entries| {
            entries
                .filter_map(|entry| entry.ok().map(|item| item.path()))
                .filter(|item| item.extension().and_then(|ext| ext.to_str()) == Some("json"))
                .collect()
        })
        .unwrap_or_default();
    files.sort();
    let count = files.len();
    let mut request_ids: Vec<String> = Vec::new();
    let mut latest_phase = String::new();
    for (index, file) in files.iter().enumerate() {
        let mut request_id = file
            .file_stem()
            .and_then(|stem| stem.to_str())
            .unwrap_or("")
            .to_string();
        let payload = crate::paths::read_json_object(file);
        if let Some(object) = payload.as_ref() {
            if let Some(value) = object.get("requestId").and_then(Value::as_str) {
                if !value.is_empty() {
                    request_id = value.to_string();
                }
            }
        }
        if !request_id.trim().is_empty() && !request_ids.contains(&request_id) {
            request_ids.push(request_id);
        }
        if let (Some(property), Some(object)) = (phase_property, payload.as_ref()) {
            if index + 1 == count {
                if let Some(phase) = object.get(property).and_then(Value::as_str) {
                    latest_phase = phase.to_string();
                }
            }
        }
    }
    DirectorySnapshot {
        count,
        request_ids,
        latest_phase,
    }
}

/// Re-exported for integration tests that need to build exact framing bytes.
pub fn encode_frame(value: &Value) -> io::Result<Vec<u8>> {
    let bytes = serde_json::to_vec(value)
        .map_err(|error| io::Error::new(io::ErrorKind::InvalidData, error))?;
    let length = u32::try_from(bytes.len())
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "frame too large"))?;
    let mut frame = Vec::with_capacity(4 + bytes.len());
    frame.extend_from_slice(&length.to_le_bytes());
    frame.extend_from_slice(&bytes);
    Ok(frame)
}

/// Parses the frame reader logic against an in-memory stream (tests).
pub fn parse_frames_for_test(bytes: &[u8]) -> Vec<Value> {
    let mut reader = FrameReader::new(std::io::Cursor::new(bytes));
    let mut messages = Vec::new();
    loop {
        match reader.next_frame() {
            FrameOutcome::Message(value) => {
                if let Some(object) = value.as_object() {
                    if object.contains_key("_stop") {
                        break;
                    }
                }
                messages.push(value);
            }
            FrameOutcome::Malformed(_) => {}
            FrameOutcome::Closed(_) => break,
        }
    }
    messages
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_bom_and_stops_on_invalid_length() {
        let mut bytes = vec![0xEF, 0xBB, 0xBF];
        bytes.extend_from_slice(&encode_frame(&json!({"action":"ping"})).unwrap());
        let messages = parse_frames_for_test(&bytes);
        assert_eq!(messages.len(), 1);
        assert_eq!(messages[0]["action"], "ping");

        let mut bad = bytes.clone();
        bad.extend_from_slice(&[0xFF, 0xFF, 0xFF, 0xFF]);
        let messages = parse_frames_for_test(&bad);
        assert_eq!(messages.len(), 1);
    }

    #[test]
    fn rejects_oversized_frames_before_allocating() {
        let mut bytes = Vec::new();
        bytes.extend_from_slice(&(2_000_000i32).to_le_bytes());
        bytes.extend_from_slice(b"{}");
        let mapper = FrameReader::new(std::io::Cursor::new(bytes));
        let mut reader = mapper;
        match reader.next_frame() {
            FrameOutcome::Closed(StopReason::InvalidLength(header)) => {
                assert_eq!(header, 2_000_000i32.to_le_bytes());
            }
            _ => panic!("expected invalid length"),
        }
    }

    #[test]
    fn classifies_disabled_recovery_task_as_task_disabled() {
        let task = json!({
            "taskState": "Disabled",
            "taskLastResult": 267011,
            "taskLastResultHex": "0x00041303",
            "error": "schtasks exit code 1"
        });
        assert_eq!(
            classify_recovery_queue("missing-result", Some(&task), None, "open", false),
            "task-disabled"
        );
        let running = json!({"taskState": "Running", "taskLastResult": 0});
        assert_eq!(
            classify_recovery_queue("missing-result", Some(&running), None, "open", false),
            "missing-result"
        );
    }

    #[test]
    fn a_torn_second_read_cannot_empty_the_learned_list() {
        let dir = std::env::temp_dir().join(format!("openpath-overlay-{}", std::process::id()));
        let host = test_host(&dir);
        let complete = json!({
            "generation": 1,
            "appliedGeneration": 1,
            "entries": [{"dependencyHost": "dep-7a1c.example"}],
        })
        .to_string();
        // The writer is not atomic: any read after the first may find it half done.
        let mut reads = 0;
        let learned = host.learned_dependency_domains_with(&Map::new(), |_| {
            reads += 1;
            if reads == 1 {
                complete.clone()
            } else {
                complete[..complete.len() / 2].to_string()
            }
        });
        assert_eq!(learned, vec!["dep-7a1c.example".to_string()]);
    }

    #[test]
    fn portal_probe_cache_honours_the_fifteen_second_cooldown() {
        let mut cache = HashMap::new();
        let now = Instant::now();
        cache.insert("k".to_string(), (now, "sync-probe".to_string()));
        assert_eq!(
            cached_portal_signal(&cache, "k", 15, now + Duration::from_secs(5)),
            Some("sync-probe".to_string())
        );
        assert_eq!(
            cached_portal_signal(&cache, "k", 15, now + Duration::from_secs(15)),
            None
        );
        assert_eq!(cached_portal_signal(&cache, "other", 15, now), None);
    }

    fn test_host(root: &Path) -> Host {
        let paths = HostPaths {
            native_root: root.join("native"),
            openpath_root: root.to_path_buf(),
            windows_layout: true,
            state_path: root.join("native-state.json"),
            whitelist_path: root.join("whitelist.txt"),
            config_path: root.join("config.json"),
            overlay_path: root.join("overlay.json"),
            signed_policy_path: root.join("signed-policy.json"),
            queue_dir: root.join("queue"),
            worker_state_path: root.join("worker-state.json"),
            captive_marker_path: root.join("captive-portal-active.json"),
            captive_observation_path: root.join("captive-portal-observation.json"),
            recovery_queue_dir: root.join("recovery-queue"),
            recovery_result_dir: root.join("recovery-result"),
            recovery_progress_dir: root.join("recovery-progress"),
            log_path: root.join("native-host.log"),
            activity_path: root.join("browser-activity.json"),
            system_disabled_flag: root.join("disabled.flag"),
            transport_conf: root.join("transport.conf"),
            diagnostics_conf: root.join("diagnostics.conf"),
            navigation_guard_conf: root.join("embedded-only-navigation-guard.conf"),
            captive_public_path: root.join("captive-portal-public.json"),
            captive_state_path: root.join("captive-portal-active.state"),
            portal_domains_conf: root.join("captive-portal-domains.conf"),
            failure_mode_public_path: root.join("dns-failure-mode-public.json"),
            health_status_path: root.join("health-status"),
            update_script: root.join("update.sh"),
            update_timeout_ms: 1000,
            update_lock_path: root.join("update.lock"),
            control_endpoint: root.join("control.sock"),
            etc_dir: root.join("etc"),
            data_dir: root.to_path_buf(),
        };
        Host {
            paths,
            logger: Logger::new(root.join("native-host.log")),
            diagnostics_limiter: DiagnosticsRateLimiter::new(current_unix_seconds()),
            chatty: ChattyAggregator::new(),
            diagnostics_first_logged: false,
            dependency_ready_state: HashMap::new(),
            stdin_stop_logged: false,
            message_count: 0,
            process_started: Instant::now(),
            startup_ping_ms: None,
            startup_first_enqueue_ms: None,
            startup_first_enqueue_at_ms: None,
            startup_profile_written: false,
            portal_probe_cache: HashMap::new(),
            portal_probe_override: None,
            portal_probe_calls: 0,
        }
    }

    fn unique_test_root(label: &str) -> PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|duration| duration.as_nanos())
            .unwrap_or(0);
        std::env::temp_dir().join(format!(
            "openpath-native-host-{}-{}-{}",
            label,
            std::process::id(),
            nanos
        ))
    }

    #[test]
    fn windows_dns_failure_mode_needs_an_unexpired_projection() {
        let root = unique_test_root("failure-mode");
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join("native-state.json"), "{}").unwrap();
        let host = test_host(&root);
        let path = root.join("dns-failure-mode-public.json");
        let future = "2099-01-01T00:00:00.0000000Z";

        fs::write(
            &path,
            format!(r#"{{"mode":"open","expiresAt":"{future}"}}"#),
        )
        .unwrap();
        assert!(host.dns_failure_mode_open());
        for closed in [
            r#"{"mode":"open","expiresAt":"2001-01-01T00:00:00.0000000Z"}"#.to_string(),
            r#"{"mode":"open"}"#.to_string(),
            r#"{"mode":"open","expiresAt":"soon"}"#.to_string(),
            r#"{"mode":"open","expiresAt":"2099-01-01T00:00:00"}"#.to_string(),
            r#"{"mode":"open","expiresAt":null}"#.to_string(),
            format!(r#"{{"mode":"protected","expiresAt":"{future}"}}"#),
        ] {
            fs::write(&path, &closed).unwrap();
            assert!(!host.dns_failure_mode_open(), "{closed}");
        }
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn sync_probe_signal_is_cached_per_domain() {
        let root = unique_test_root("sync-probe");
        fs::create_dir_all(&root).unwrap();
        let mut host = test_host(&root);
        host.portal_probe_override = Some("Portal".to_string());
        let message = json!({
            "error": "NS_ERROR_UNKNOWN_HOST",
            "source": "blocked-screen-navigation"
        });
        assert_eq!(host.portal_recovery_base_signal(&message), "");
        assert!(portal_recovery_probe_requested(&message));
        assert_eq!(host.portal_sync_probe("portal.example"), "sync-probe");
        assert_eq!(host.portal_sync_probe("portal.example"), "sync-probe");
        assert_eq!(host.portal_probe_calls, 1);
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn authenticated_marker_triggers_one_bounded_reconcile_per_cooldown() {
        let root = unique_test_root("authenticated-restore");
        fs::create_dir_all(&root).unwrap();
        write_test_file(
            &root.join("captive-portal-active.json"),
            &json!({
                "active": true,
                "mode": "limited",
                "limitedModeReady": true,
                "allowedHosts": ["portal.example"],
                "expiresAt": "2099-01-01T00:00:00.0000000Z",
                "state": "Portal"
            })
            .to_string(),
        );
        let mut host = test_host(&root);
        host.portal_probe_override = Some("Authenticated".to_string());
        let sections = WhitelistSections::default();
        let snapshot = PolicySnapshot {
            known: true,
            active: true,
            version: "test-version".to_string(),
            error: None,
            sections: sections.clone(),
            runtime_dependencies: Vec::new(),
            protected_hosts: Vec::new(),
            captive_hosts: Vec::new(),
        };
        let policy = LoadedPolicy {
            snapshot,
            known: true,
            version: "test-version".to_string(),
            sections,
        };
        let message = json!({"action": "check", "domains": ["blocked.example"]});
        host.check_action(&message, &Map::new(), &policy);
        host.check_action(&message, &Map::new(), &policy);
        assert_eq!(host.portal_probe_calls, 1);
        let queued = fs::read_dir(root.join("recovery-queue"))
            .unwrap()
            .filter_map(Result::ok)
            .filter(|entry| entry.path().extension().and_then(|ext| ext.to_str()) == Some("json"))
            .count();
        assert_eq!(queued, 1);
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn classifies_spanish_disabled_recovery_task_as_task_disabled() {
        let task = json!({
            "taskState": "Deshabilitado",
            "error": "schtasks exit code 1"
        });
        assert_eq!(
            classify_recovery_queue("missing-result", Some(&task), None, "open", false),
            "task-disabled"
        );
    }

    #[cfg(unix)]
    #[test]
    fn queue_write_skips_deduplication_when_directory_is_not_listable() {
        use std::os::unix::fs::PermissionsExt;
        if current_euid() == 0 {
            eprintln!("skipping: permission test must run as a non-root user");
            return;
        }
        let root = unique_test_root("queue-unlistable");
        let queue_dir = root.join("queue");
        fs::create_dir_all(&queue_dir).unwrap();
        write_test_file(
            &root.join("whitelist.txt"),
            "## WHITELIST\nanchor.example\n",
        );
        fs::set_permissions(&queue_dir, fs::Permissions::from_mode(0o333)).unwrap();
        let host = test_host(&root);
        let message = json!({
            "action": ACTION_ALLOW_LOCAL,
            "anchorHost": "anchor.example",
            "dependencyHost": "cdn.example",
            "requestType": "script",
            "mode": "enqueue",
        });
        let state = Map::new();
        let sections = WhitelistSections {
            whitelist: vec!["anchor.example".to_string()],
            ..WhitelistSections::default()
        };
        let policy = LoadedPolicy {
            snapshot: PolicySnapshot {
                known: true,
                active: true,
                version: "test-version".to_string(),
                error: None,
                sections: sections.clone(),
                runtime_dependencies: Vec::new(),
                protected_hosts: Vec::new(),
                captive_hosts: Vec::new(),
            },
            known: true,
            version: "test-version".to_string(),
            sections,
        };
        let response = host.allow_local_dependency_action(&message, &state, &policy);
        assert_eq!(response["success"], true, "{response}");
        assert_eq!(response["queued"], true, "{response}");
        let request_path = response["requestPath"].as_str().unwrap_or_default();
        assert!(
            Path::new(request_path).is_file(),
            "queue request file missing: {response}"
        );
        fs::set_permissions(&queue_dir, fs::Permissions::from_mode(0o700)).unwrap();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn update_trigger_lock_uses_writable_log_directory() {
        let root = unique_test_root("update-lock-dir");
        let log_dir = root.join("localappdata");
        let mut paths = HostPaths::discover();
        paths.log_path = log_dir.join("native-host.log");
        paths.data_dir = root.join("readonly-data");
        let lock = acquire_update_trigger_lock(&paths);
        assert!(lock.is_some());
        assert!(log_dir.join("update-trigger.lock").is_file());
        drop(lock);
        let _ = fs::remove_dir_all(&root);
    }

    #[cfg(unix)]
    fn current_euid() -> u32 {
        if let Ok(status) = fs::read_to_string("/proc/self/status") {
            for line in status.lines() {
                if let Some(rest) = line.strip_prefix("Uid:") {
                    if let Some(euid) = rest
                        .split_whitespace()
                        .nth(1)
                        .and_then(|value| value.parse::<u32>().ok())
                    {
                        return euid;
                    }
                }
            }
        }
        u32::MAX
    }

    fn write_test_file(path: &Path, text: &str) {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).unwrap();
        }
        fs::write(path, text.as_bytes()).unwrap();
    }
}
