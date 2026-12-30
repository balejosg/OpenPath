#![allow(clippy::unwrap_used, clippy::expect_used)]

use openpath_native_host::host::{encode_frame, parse_frames_for_test};
use openpath_native_host::paths::FIXTURE_DESCRIPTOR_NAME;
use proptest::prelude::*;
use serde_json::{json, Value};
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

static FIXTURE_COUNTER: AtomicU64 = AtomicU64::new(1);

struct Fixture {
    root: PathBuf,
    native: PathBuf,
    data: PathBuf,
    etc: PathBuf,
    exe: PathBuf,
    descriptor_path: PathBuf,
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}

impl Fixture {
    fn whitelist_path(&self) -> PathBuf {
        self.native.join("whitelist.txt")
    }

    fn set_descriptor_value(&self, key: &str, value: Value) {
        let text = fs::read_to_string(&self.descriptor_path).unwrap();
        let mut descriptor: Value = serde_json::from_str(&text).unwrap();
        descriptor
            .as_object_mut()
            .unwrap()
            .insert(key.to_string(), value);
        write_text(&self.descriptor_path, &descriptor.to_string());
    }
}

fn unique_dir(label: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_nanos())
        .unwrap_or(0);
    let sequence = FIXTURE_COUNTER.fetch_add(1, Ordering::Relaxed);
    let base = std::path::absolute(Path::new(env!("CARGO_TARGET_TMPDIR"))).unwrap();
    fs::create_dir_all(&base).unwrap();
    base.join(format!(
        "openpath-rust-parity-{}-{}-{}-{}",
        label,
        std::process::id(),
        nanos,
        sequence
    ))
}

fn write_text(path: &Path, text: &str) {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).unwrap();
    }
    fs::write(path, text.as_bytes()).unwrap();
}

fn build_fixture(label: &str, loopback_rule: bool, local_content_rule: bool) -> Fixture {
    build_fixture_for(label, loopback_rule, local_content_rule, false)
}

fn build_linux_fixture(label: &str, loopback_rule: bool, local_content_rule: bool) -> Fixture {
    build_fixture_for(label, loopback_rule, local_content_rule, true)
}

fn build_fixture_for(
    label: &str,
    loopback_rule: bool,
    local_content_rule: bool,
    linux: bool,
) -> Fixture {
    let root = unique_dir(label);
    let (native, data, etc, exe, descriptor_path) = if linux {
        let data = root.join("var").join("lib").join("openpath");
        (
            data.clone(),
            data,
            root.join("etc").join("openpath"),
            root.join(
                Path::new(env!("CARGO_BIN_EXE_openpath-native-host"))
                    .file_name()
                    .unwrap(),
            ),
            root.join(FIXTURE_DESCRIPTOR_NAME),
        )
    } else {
        let native = root
            .join("browser-extension")
            .join("firefox")
            .join("native");
        (
            native.clone(),
            root.join("data"),
            root.join("etc").join("openpath"),
            native.join(
                Path::new(env!("CARGO_BIN_EXE_openpath-native-host"))
                    .file_name()
                    .unwrap(),
            ),
            native.join(FIXTURE_DESCRIPTOR_NAME),
        )
    };
    for dir in [
        native.clone(),
        etc.clone(),
        data.join("runtime-dependency-queue"),
        data.join("captive-portal-recovery-queue"),
        data.join("captive-portal-recovery-result"),
        data.join("captive-portal-recovery-progress"),
        root.join("usr").join("local").join("bin"),
        root.join("tmp"),
        root.join("run").join("openpath"),
    ] {
        fs::create_dir_all(&dir).unwrap();
    }
    let source_executable = PathBuf::from(env!("CARGO_BIN_EXE_openpath-native-host"));
    fs::hard_link(&source_executable, &exe).unwrap();
    write_text(
        &descriptor_path,
        &json!({
            "root": root.to_string_lossy(),
            "dnsLookup": false,
            "portalProbe": false,
            "logPath": root.join("native-host.log"),
            "activityPath": root.join("browser-activity.json"),
            "readyTimeoutMs": 300,
            "readyPollMs": 10
        })
        .to_string(),
    );
    if !linux {
        write_text(
            &native.join("native-state.json"),
            &json!({
                "machineName": "parity-machine",
                "whitelistUrl": "https://api.parity.invalid/w/tok12345678/whitelist.txt",
                "apiUrl": "https://api.parity.invalid",
                "requestApiUrl": "https://api.parity.invalid",
                "classroom": "parity-class",
                "classroomId": "parity-class-id",
                "version": "9.9.9",
                "syncedAt": "2026-01-01T00:00:00.0000000Z",
                "captivePortalDomains": ["portal.parity.invalid"],
                "runtimeDependencyDomains": ["exactdep.parity.invalid"]
            })
            .to_string(),
        );
    }
    let mut whitelist_lines = vec![
        "## WHITELIST".to_string(),
        "anchor1.parity.invalid".to_string(),
        "depwhitelisted.parity.invalid".to_string(),
    ];
    if loopback_rule {
        whitelist_lines.push("localhost".to_string());
    }
    if local_content_rule {
        whitelist_lines.push("file://".to_string());
    }
    whitelist_lines.extend([
        "## BLOCKED-SUBDOMAINS".to_string(),
        "blocked9.parity.invalid".to_string(),
        "## BLOCKED-PATHS".to_string(),
        "anchor1.parity.invalid/blocked".to_string(),
        "## ALLOWED-PATHS".to_string(),
        "anchor1.parity.invalid/allowed".to_string(),
    ]);
    write_text(
        &native.join("whitelist.txt"),
        &format!("{}\r\n", whitelist_lines.join("\r\n")),
    );
    write_text(
        &data.join("config.json"),
        &json!({
            "apiUrl": "https://api.parity.invalid",
            "requestApiUrl": "https://api.parity.invalid",
            "whitelistUrl": "https://api.parity.invalid/w/tok12345678/whitelist.txt",
            "captivePortalDomains": [],
            "runtimeDependencyPersistentTransportDisabled": false,
            "extensionDiagnosticsDisabled": false
        })
        .to_string(),
    );
    write_text(
        &data.join("runtime-dependency-overlay.json"),
        &json!({
            "version": 1,
            "generation": 2,
            "appliedGeneration": 2,
            "entries": [
                {
                    "dependencyHost": "overlaydep.parity.invalid",
                    "anchorHost": "anchor1.parity.invalid",
                    "requestType": "script",
                    "generation": 1,
                    "expiresAt": "2099-01-01T00:00:00.0000000Z"
                },
                {
                    "dependencyHost": "pendingdep.parity.invalid",
                    "anchorHost": "anchor1.parity.invalid",
                    "requestType": "script",
                    "generation": 3,
                    "expiresAt": "2099-01-01T00:00:00.0000000Z"
                }
            ]
        })
        .to_string(),
    );
    let future_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis() as i64)
        .unwrap_or(0)
        + 600_000;
    write_text(
        &data.join("runtime-dependency-worker-state.json"),
        &json!({"heartbeatEpochMs": future_ms}).to_string(),
    );
    write_text(
        &data.join("captive-portal-active.json"),
        &json!({
            "active": true,
            "mode": "limited",
            "limitedModeReady": true,
            "allowedHosts": ["portal.parity.invalid"],
            "expiresAt": "2099-01-01T00:00:00.0000000Z",
            "state": "Portal"
        })
        .to_string(),
    );
    Fixture {
        root,
        native,
        data,
        etc,
        exe,
        descriptor_path,
    }
}

struct HostProcess {
    child: Child,
    stdin: Option<ChildStdin>,
    stdout: ChildStdout,
}

impl HostProcess {
    fn spawn(fixture: &Fixture) -> Self {
        Self::spawn_with_args(fixture, &[])
    }

    fn spawn_with_args(fixture: &Fixture, args: &[&str]) -> Self {
        Self::spawn_with_env(fixture, args, &[])
    }

    fn spawn_with_env(fixture: &Fixture, args: &[&str], extra_env: &[(&str, &str)]) -> Self {
        let mut command = Command::new(&fixture.exe);
        command.args(args);
        for (key, value) in extra_env {
            command.env(key, value);
        }
        let mut child = command
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        let stdin = child.stdin.take().unwrap();
        let stdout = child.stdout.take().unwrap();
        Self {
            child,
            stdin: Some(stdin),
            stdout,
        }
    }

    fn send_raw(&mut self, bytes: &[u8]) {
        let stdin = self.stdin.as_mut().expect("stdin open");
        stdin.write_all(bytes).unwrap();
        stdin.flush().unwrap();
    }

    fn close_stdin(&mut self) {
        self.stdin.take();
    }

    fn send(&mut self, message: &Value) -> Value {
        self.send_raw(&encode_frame(message).unwrap());
        self.read_frame().expect("response frame")
    }

    fn read_frame(&mut self) -> Option<Value> {
        let mut header = [0u8; 4];
        if self.stdout.read_exact(&mut header).is_err() {
            return None;
        }
        let length = i32::from_le_bytes(header);
        if length <= 0 {
            return None;
        }
        let mut payload = vec![0u8; length as usize];
        self.stdout.read_exact(&mut payload).ok()?;
        serde_json::from_slice(&payload).ok()
    }

    fn close_and_wait(mut self) -> Option<i32> {
        self.stdin.take();
        let status = self.child.wait().ok()?;
        let mut stderr = String::new();
        if let Some(mut handle) = self.child.stderr.take() {
            let _ = handle.read_to_string(&mut stderr);
        }
        status.code()
    }
}

#[test]
fn parity_sequence_covers_all_actions_and_protocol_rules() {
    let fixture = build_fixture("sequence", false, false);
    let mut host = HostProcess::spawn(&fixture);

    // BOM-prefixed first frame.
    let mut first = vec![0xEF, 0xBB, 0xBF];
    first.extend(encode_frame(&json!({"action":"ping"})).unwrap());
    host.send_raw(&first);
    let pong = host.read_frame().unwrap();
    assert_eq!(pong["success"], true);
    assert_eq!(pong["message"], "pong");
    assert_eq!(pong["version"], "9.9.9");
    assert_eq!(pong["protocolVersion"], 2);
    assert!(pong.get("id").is_none());
    assert_eq!(
        pong["capabilities"],
        json!([
            "runtime-dependency-enqueue",
            "runtime-dependency-check-batch",
            "message-id-echo",
            "signed-policy",
            "navigation-policy",
            "local-hosts",
            "runtime-dependency-auto-reload",
            "extension-diagnostics",
            "browser-activity"
        ])
    );

    let ping_number = host.send(&json!({"action": "ping", "id": 42}));
    assert_eq!(ping_number["id"], 42);
    let ping_string = host.send(&json!({"action": "ping", "id": "client-7"}));
    assert_eq!(ping_string["id"], "client-7");

    assert_eq!(
        host.send(&json!({"action": "get-hostname"}))["hostname"],
        "parity-machine"
    );
    assert_eq!(
        host.send(&json!({"action": "get-machine-token"}))["token"],
        "tok12345678"
    );
    let config = host.send(&json!({"action": "get-config"}));
    assert_eq!(config["apiUrl"], "https://api.parity.invalid");
    assert_eq!(config["machineToken"], "tok12345678");
    assert_eq!(config["fallbackApiUrls"], json!([]));

    let blocked_paths = host.send(&json!({"action": "get-blocked-paths"}));
    assert_eq!(
        blocked_paths["paths"],
        json!(["anchor1.parity.invalid/blocked"])
    );
    assert_eq!(blocked_paths["count"], 1);
    assert_eq!(blocked_paths["hash"].as_str().unwrap().len(), 64);
    let allowed_paths = host.send(&json!({"action": "get-allowed-paths"}));
    assert_eq!(
        allowed_paths["paths"],
        json!(["anchor1.parity.invalid/allowed"])
    );
    let blocked_subdomains = host.send(&json!({"action": "get-blocked-subdomains"}));
    assert_eq!(
        blocked_subdomains["subdomains"],
        json!(["blocked9.parity.invalid"])
    );

    let policy_version = host.send(&json!({"action": "get-policy-version"}));
    assert_eq!(policy_version["success"], true);
    let version = policy_version["version"].as_str().unwrap().to_string();
    assert_eq!(version.len(), 64);
    let local_content = host.send(&json!({"action": "get-local-content-policy"}));
    assert_eq!(local_content["policy_decision"], "blocked");
    assert_eq!(local_content["policy_reason"], "local-content-not-allowed");
    assert_eq!(local_content["policy_version"], version);

    let signed_missing = host.send(&json!({"action": "get-signed-policy"}));
    assert_eq!(signed_missing["success"], false);
    assert_eq!(signed_missing["action"], "get-signed-policy");
    assert_eq!(signed_missing["error"], "signed-policy-unavailable");
    write_text(
        &fixture.native.join("signed-policy.json"),
        &json!({
            "schemaVersion": 1,
            "alg": "ES256",
            "seq": 2,
            "payloadB64Url": "eyJhIjoxfQ",
            "signatureB64Url": "AAAA"
        })
        .to_string(),
    );
    let signed_ok = host.send(&json!({"action": "get-signed-policy"}));
    assert_eq!(signed_ok["success"], true);
    assert_eq!(signed_ok["action"], "get-signed-policy");
    assert_eq!(signed_ok["envelope"]["seq"], 2);
    write_text(&fixture.native.join("signed-policy.json"), "{invalid");
    let signed_bad = host.send(&json!({"action": "get-signed-policy"}));
    assert_eq!(signed_bad["success"], false);
    assert_eq!(signed_bad["action"], "get-signed-policy");
    assert_eq!(signed_bad["error"], "signed-policy-unavailable");
    let _ = fs::remove_file(fixture.native.join("signed-policy.json"));

    let check = host.send(&json!({
        "action": "check",
        "domains": [
            "anchor1.parity.invalid",
            "depwhitelisted.parity.invalid",
            "blocked9.parity.invalid",
            "exactdep.parity.invalid",
            "portal.parity.invalid",
            "unlisted1.parity.invalid",
            "127.0.0.1",
            "localhost",
            "127.0.0.256"
        ]
    }));
    assert_eq!(check["success"], true);
    let results = check["results"].as_array().unwrap();
    assert_eq!(results.len(), 9);
    assert_eq!(results[0]["policy_reason"], "whitelist-domain");
    assert_eq!(results[2]["policy_reason"], "blocked-subdomain");
    assert_eq!(results[3]["policy_reason"], "runtime-dependency-exact");
    assert_eq!(results[4]["policy_reason"], "captive-portal-domain");
    assert_eq!(results[5]["policy_reason"], "default-deny");
    assert_eq!(results[6]["policy_reason"], "loopback-not-allowed");
    assert_eq!(results[8]["policy_reason"], "default-deny");
    assert_eq!(results[5]["portal_recovery_signal"], "marker");
    assert_eq!(results[5]["portal_recovery_eligible"], true);
    for result in results {
        assert_eq!(result["policy_version"], version);
    }

    let update_noop = host.send(&json!({
        "action": "update-whitelist",
        "domains": ["depwhitelisted.parity.invalid"]
    }));
    assert_eq!(update_noop["success"], true);
    assert_eq!(update_noop["message"], "OpenPath update task triggered");

    let invalid = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid"
    }));
    assert_eq!(invalid["error"], "Invalid runtime dependency payload");
    let same_host = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid",
        "dependencyHost": "anchor1.parity.invalid",
        "requestType": "script"
    }));
    assert_eq!(same_host["success"], true);
    assert_eq!(same_host["reason"], "same-host");
    assert!(same_host.get("anchorHost").is_none());
    let unlisted = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "unlisted1.parity.invalid",
        "dependencyHost": "dep2.parity.invalid",
        "requestType": "script"
    }));
    assert_eq!(unlisted["error"], "Anchor host is not locally whitelisted");
    let protected = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid",
        "dependencyHost": "download.mozilla.org",
        "requestType": "script"
    }));
    assert_eq!(
        protected["error"],
        "Protected hosts are not accepted as runtime dependencies"
    );
    let blocked = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid",
        "dependencyHost": "blocked9.parity.invalid",
        "requestType": "script"
    }));
    assert_eq!(
        blocked["error"],
        "Blocked hosts are not accepted as runtime dependencies"
    );
    let already = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid",
        "dependencyHost": "depwhitelisted.parity.invalid",
        "requestType": "script"
    }));
    assert_eq!(already["reason"], "dependency-already-whitelisted");
    assert_eq!(already["ready"], true);
    let overlay_ready = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid",
        "dependencyHost": "overlaydep.parity.invalid",
        "requestType": "script"
    }));
    assert_eq!(
        overlay_ready["reason"],
        "runtime-dependency-overlay-present"
    );
    assert_eq!(overlay_ready["ready"], true);
    let overlay_pending = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid",
        "dependencyHost": "pendingdep.parity.invalid",
        "requestType": "script"
    }));
    assert_eq!(overlay_pending["ready"], false);
    assert_eq!(overlay_pending["runtimeDependencyState"], "pending");
    let sensitive = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid",
        "dependencyHost": "dep3.parity.invalid",
        "requestType": "script",
        "url": "https://example.invalid/"
    }));
    assert_eq!(sensitive["error"], "Sensitive fields are not accepted");
    let main_frame = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid",
        "dependencyHost": "dep4.parity.invalid",
        "requestType": "main_frame"
    }));
    assert_eq!(
        main_frame["error"],
        "main_frame dependencies are not supported"
    );
    let bad_mode = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid",
        "dependencyHost": "dep5.parity.invalid",
        "requestType": "script",
        "mode": "weird"
    }));
    assert_eq!(bad_mode["error"], "Unsupported runtime dependency mode");

    let enqueue_ready = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid",
        "dependencyHost": "overlaydep.parity.invalid",
        "requestType": "script",
        "mode": "enqueue"
    }));
    assert_eq!(enqueue_ready["queued"], false);
    assert_eq!(enqueue_ready["ready"], true);
    assert_eq!(enqueue_ready["mode"], "enqueue");
    let enqueue_pending = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid",
        "dependencyHost": "newdep1.parity.invalid",
        "requestType": "script",
        "mode": "enqueue"
    }));
    assert_eq!(enqueue_pending["queued"], true);
    assert_eq!(enqueue_pending["ready"], false);
    assert_eq!(enqueue_pending["workerTriggered"], false);
    assert!(Path::new(enqueue_pending["requestPath"].as_str().unwrap()).is_file());
    let batch = host.send(&json!({
        "action": "allow-local-runtime-dependency-batch",
        "mode": "enqueue",
        "entries": [
            {"anchorHost":"anchor1.parity.invalid","dependencyHost":"anchor1.parity.invalid","requestType":"script"},
            {"anchorHost":"anchor1.parity.invalid","dependencyHost":"depwhitelisted.parity.invalid","requestType":"script"},
            {"anchorHost":"anchor1.parity.invalid","dependencyHost":"blocked9.parity.invalid","requestType":"script"},
            {"anchorHost":"anchor1.parity.invalid","dependencyHost":"newdep2.parity.invalid","requestType":"script"}
        ]
    }));
    assert_eq!(batch["success"], false);
    assert_eq!(batch["queuedCount"], 1);
    assert_eq!(batch["mode"], "enqueue");
    assert_eq!(batch["workerTriggered"], false);
    let batch_results = batch["results"].as_array().unwrap();
    assert_eq!(batch_results.len(), 4);
    assert_eq!(batch_results[0]["reason"], "same-host");
    assert_eq!(batch_results[1]["reason"], "dependency-already-whitelisted");
    assert_eq!(batch_results[2]["success"], false);
    assert_eq!(batch_results[3]["queued"], true);
    assert_eq!(batch_results[3]["workerTriggered"], false);
    let empty_batch = host.send(&json!({
        "action": "allow-local-runtime-dependency-batch",
        "entries": []
    }));
    assert_eq!(
        empty_batch["error"],
        "Invalid runtime dependency batch payload"
    );
    assert_eq!(empty_batch["results"], json!([]));

    let single_ready = host.send(&json!({
        "action": "check-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid",
        "dependencyHost": "overlaydep.parity.invalid"
    }));
    assert_eq!(single_ready["ready"], true);
    assert_eq!(single_ready["expiresAt"], "2099-01-01T00:00:00.0000000Z");
    let single_pending = host.send(&json!({
        "action": "check-local-runtime-dependency",
        "anchorHost": "anchor1.parity.invalid",
        "dependencyHost": "pendingdep.parity.invalid"
    }));
    assert_eq!(single_pending["ready"], false);
    let batch_check = host.send(&json!({
        "action": "check-local-runtime-dependency",
        "entries": [
            {"anchorHost":"anchor1.parity.invalid","dependencyHost":"overlaydep.parity.invalid"},
            {"anchorHost":"anchor1.parity.invalid","dependencyHost":"pendingdep.parity.invalid"},
            {"anchorHost":"bad host","dependencyHost":"x"}
        ]
    }));
    assert_eq!(batch_check["success"], false);
    assert_eq!(batch_check["count"], 3);
    assert_eq!(
        batch_check["results"][2]["error"],
        "Invalid runtime dependency payload"
    );

    let diagnostics = host.send(&json!({
        "action": "report-extension-diagnostics",
        "events": [
            {"ts": 1791000000000_i64, "kind": "transport", "tabId": 7, "type": "script", "anchorHost": "anchor1.parity.invalid", "dependencyHost": "overlaydep.parity.invalid", "outcome": "released", "ms": 12.3456, "committed": true},
            {"ts": 1791000000001_i64, "kind": "reload-decision", "reason": "reloaded", "url": "https://example.invalid/private"},
            {"ts": 1791000000002_i64, "kind": "unknown-field", "secretField": "should-drop"},
            {"ts": 1791000000003_i64, "kind": "k".repeat(200)}
        ]
    }));
    assert_eq!(diagnostics["written"], 4);
    let log = fs::read_to_string(fixture.root.join("native-host.log")).unwrap();
    assert!(log.contains("stage=extension-diagnostic "));
    assert!(!log.contains("example.invalid"));
    assert!(!log.contains("should-drop"));
    assert!(log.contains("stage=extension-diagnostic-batch first=true received=4"));

    for expected_count in [1, 2, 3] {
        let message = if expected_count == 3 {
            json!({"action": "record-browser-activity", "url": "https://example.invalid/private"})
        } else {
            json!({"action": "record-browser-activity"})
        };
        let activity = host.send(&message);
        assert_eq!(activity["success"], true);
        assert_eq!(activity["activityCount"], expected_count);
        assert!(activity.get("url").is_none());
    }
    let stored_activity = fs::read_to_string(fixture.root.join("browser-activity.json")).unwrap();
    assert!(!stored_activity.contains("example.invalid"));
    let parsed_activity: Value = serde_json::from_str(&stored_activity).unwrap();
    let mut keys: Vec<&String> = parsed_activity.as_object().unwrap().keys().collect();
    keys.sort();
    assert_eq!(keys, vec!["activityCount", "lastActivityAt"]);

    let unknown = host.send(&json!({"action": "not-a-real-action"}));
    assert_eq!(unknown["success"], false);
    assert_eq!(unknown["error"], "Unknown action: not-a-real-action");
    assert!(unknown.get("action").is_none());

    let invalid_recovery = host.send(&json!({
        "action": "recover-captive-portal-navigation",
        "operation": "open"
    }));
    assert_eq!(invalid_recovery["state"], "InvalidHost");
    assert_eq!(invalid_recovery["success"], false);
    let recent_recovery = host.send(&json!({
        "action": "recover-captive-portal-navigation",
        "operation": "open",
        "triggerHost": "portal.parity.invalid"
    }));
    assert_eq!(recent_recovery["success"], true);
    assert_eq!(recent_recovery["state"], "RecentSuccess");
    assert_eq!(recent_recovery["recentSuccessSource"], "active-marker");

    // Rewrite the active marker right before a repeated recent-success check to
    // keep the 30s freshness window deterministic.
    write_text(
        &fixture.data.join("captive-portal-active.json"),
        &fs::read_to_string(fixture.data.join("captive-portal-active.json")).unwrap(),
    );
    let recent_again = host.send(&json!({
        "action": "recover-captive-portal-navigation",
        "operation": "open",
        "triggerHost": "portal.parity.invalid"
    }));
    assert_eq!(recent_again["state"], "RecentSuccess");

    let log_after = fs::read_to_string(fixture.root.join("native-host.log")).unwrap();
    assert!(log_after.contains("Native host initialization completed pid="));
    let profile_lines: Vec<&str> = log_after
        .lines()
        .filter(|line| {
            line.split_whitespace()
                .any(|token| token == "stage=startup-profile")
        })
        .collect();
    assert_eq!(
        profile_lines.len(),
        1,
        "expected one startup-profile line: {profile_lines:?}"
    );
    let ping_field = profile_lines[0]
        .split_whitespace()
        .find_map(|token| token.strip_prefix("pingMs="))
        .expect("startup profile records pingMs");
    let ping_ms: i64 = ping_field.parse().expect("pingMs is an integer");
    assert!(
        ping_ms >= 0,
        "unexpected startup profile: {}",
        profile_lines[0]
    );
    assert!(!log_after.contains("token=tok12345678"));
    assert!(!log_after.contains("/w/tok12345678/"));

    assert_eq!(host.close_and_wait(), Some(0));
}

/// Rewrites the fixture's native state after applying `change` to it.
fn update_native_state(
    fixture: &Fixture,
    change: impl FnOnce(&mut serde_json::Map<String, Value>),
) {
    let path = fixture.native.join("native-state.json");
    let mut state: Value = serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
    change(state.as_object_mut().unwrap());
    write_text(&path, &state.to_string());
}

/// Returns the `get-machine-token` and `get-config` answers for a fixture.
fn token_answers(fixture: &Fixture) -> (Value, Value) {
    let mut host = HostProcess::spawn(fixture);
    let token = host.send(&json!({"action": "get-machine-token"}));
    let config = host.send(&json!({"action": "get-config"}));
    assert_eq!(host.close_and_wait(), Some(0));
    (token, config)
}

#[test]
fn request_token_is_preferred_over_the_whitelist_url_token() {
    let fixture = build_fixture("request-token", false, false);
    update_native_state(&fixture, |state| {
        state.insert("requestToken".to_string(), json!("request-only-token"));
    });

    let (token, config) = token_answers(&fixture);

    assert_eq!(token["token"], "request-only-token");
    assert_eq!(config["machineToken"], "request-only-token");
    assert_eq!(
        config["whitelistUrl"],
        "https://api.parity.invalid/w/tok12345678/whitelist.txt"
    );
}

#[test]
fn request_token_is_enough_without_a_whitelist_url() {
    let fixture = build_fixture("request-token-only", false, false);
    update_native_state(&fixture, |state| {
        state.remove("whitelistUrl");
        state.insert("requestToken".to_string(), json!("request-only-token"));
    });

    let (token, config) = token_answers(&fixture);

    assert_eq!(token["success"], true);
    assert_eq!(token["token"], "request-only-token");
    assert_eq!(config["success"], true);
    assert_eq!(config["machineToken"], "request-only-token");
    assert_eq!(config["whitelistUrl"], "");
}

#[test]
fn blank_request_token_falls_back_to_the_whitelist_url_token() {
    let fixture = build_fixture("request-token-blank", false, false);
    update_native_state(&fixture, |state| {
        state.insert("requestToken".to_string(), json!("   "));
    });

    let (token, config) = token_answers(&fixture);

    assert_eq!(token["token"], "tok12345678");
    assert_eq!(config["machineToken"], "tok12345678");
}

#[test]
fn firefox_browser_launch_arguments_start_native_host() {
    let manifest_path =
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../firefox-extension/manifest.json");
    let manifest: Value =
        serde_json::from_str(&fs::read_to_string(manifest_path).unwrap()).unwrap();
    let extension_id = manifest["browser_specific_settings"]["gecko"]["id"]
        .as_str()
        .unwrap()
        .to_string();
    for (index, manifest_arg) in [
        "/usr/lib/mozilla/native-messaging-hosts/whitelist_native_host.json",
        r"C:\OpenPath\browser-extension\firefox\native\whitelist_native_host.json",
    ]
    .into_iter()
    .enumerate()
    {
        let fixture = build_fixture(&format!("firefox-launch-{index}"), false, false);
        let mut host = HostProcess::spawn_with_args(&fixture, &[manifest_arg, &extension_id]);
        let pong = host.send(&json!({"action": "ping"}));
        assert_eq!(pong["success"], true);
        assert_eq!(pong["message"], "pong");
        assert_eq!(host.close_and_wait(), Some(0));
    }
}

#[test]
fn unknown_cli_flag_still_fails_closed() {
    let exe = env!("CARGO_BIN_EXE_openpath-native-host");
    let output = Command::new(exe)
        .args(["--definitely-unknown"])
        .output()
        .unwrap();
    assert_eq!(output.status.code(), Some(2));
}

#[test]
fn update_whitelist_accepts_localhost_rule_and_loopback_hosts() {
    let fixture = build_fixture("update-localhost", true, false);
    fixture.set_descriptor_value("readyTimeoutMs", json!(300));
    let mut host = HostProcess::spawn(&fixture);
    let localhost = host.send(&json!({
        "action": "update-whitelist",
        "domains": ["localhost"]
    }));
    assert_eq!(localhost["success"], true);
    assert_eq!(localhost["message"], "OpenPath update task triggered");
    let loopback = host.send(&json!({
        "action": "update-whitelist",
        "domains": ["127.0.0.1"]
    }));
    assert_eq!(loopback["success"], true);
    assert_eq!(loopback["message"], "OpenPath update task triggered");
    assert_eq!(host.close_and_wait(), Some(0));
}

#[test]
fn linux_layout_does_not_protect_microsoft_cdn_hosts() {
    let fixture = build_linux_fixture("microsoft-linux", false, false);
    write_text(
        &fixture.whitelist_path(),
        "## WHITELIST\nanchor1.parity.invalid\n",
    );
    let mut host = HostProcess::spawn(&fixture);
    let check = host.send(&json!({"action": "check", "domains": ["x.azureedge.net"]}));
    if cfg!(not(windows)) {
        assert_eq!(check["results"][0]["policy_decision"], "blocked", "{check}");
        let response = host.send(&json!({
            "action": "allow-local-runtime-dependency",
            "anchorHost": "anchor1.parity.invalid",
            "dependencyHost": "x.azureedge.net",
            "requestType": "script",
            "mode": "enqueue"
        }));
        assert_eq!(response["success"], true, "{response}");
        assert_eq!(response["queued"], true, "{response}");
    }
    assert_eq!(host.close_and_wait(), Some(0));
}

/// Spawns the Linux-layout host on its update-script path.
#[cfg(unix)]
fn spawn_linux_update_host(fixture: &Fixture) -> HostProcess {
    fixture.set_descriptor_value("updateTimeoutMs", json!(2000));
    HostProcess::spawn(fixture)
}

#[cfg(unix)]
#[test]
fn update_whitelist_does_not_treat_a_blocked_subdomain_as_applied() {
    use std::os::unix::fs::PermissionsExt;
    let fixture = build_linux_fixture("update-blocked", false, false);
    write_text(
        &fixture.whitelist_path(),
        "## WHITELIST\nparity.invalid\ngithub.com\n## BLOCKED-SUBDOMAINS\nbad.parity.invalid\ngithub.com\n",
    );
    let marker = fixture.root.join("update-ran");
    let script = fixture.root.join("usr/local/bin/openpath-update.sh");
    write_text(
        &script,
        &format!("#!/bin/sh\necho ran >> '{}'\n", marker.display()),
    );
    fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
    let mut host = spawn_linux_update_host(&fixture);

    // A plain subdomain of a listed parent and a protected host stay applied,
    // which is what `check` reports for them.
    let covered = host.send(&json!({
        "action": "update-whitelist",
        "domains": ["sub.parity.invalid", "github.com"]
    }));
    assert_eq!(covered["success"], true, "{covered}");
    assert!(!marker.exists());

    let check = host.send(&json!({"action": "check", "domains": ["x.bad.parity.invalid"]}));
    assert_eq!(check["results"][0]["policy_reason"], "blocked-subdomain");
    let blocked = host.send(&json!({
        "action": "update-whitelist",
        "domains": ["x.bad.parity.invalid"]
    }));
    assert!(marker.exists(), "{blocked}");
    assert_eq!(blocked["success"], false, "{blocked}");
    assert_eq!(host.close_and_wait(), Some(0));
}

#[cfg(unix)]
#[test]
fn update_whitelist_outcome_is_logged_once() {
    let fixture = build_linux_fixture("update-log", false, false);
    let mut host = spawn_linux_update_host(&fixture);
    let failed = host.send(&json!({
        "action": "update-whitelist",
        "domains": ["new.other.invalid"]
    }));
    assert_eq!(failed["success"], false, "{failed}");
    let applied = host.send(&json!({
        "action": "update-whitelist",
        "domains": ["anchor1.parity.invalid"]
    }));
    assert_eq!(applied["success"], true, "{applied}");
    assert_eq!(host.close_and_wait(), Some(0));

    let log = fs::read_to_string(fixture.root.join("native-host.log")).unwrap();
    let lines: Vec<&str> = log
        .lines()
        .filter(|line| line.contains("Native host action=update-whitelist"))
        .collect();
    assert_eq!(lines.len(), 2, "{log}");
    assert!(lines[0].contains("success=false"), "{log}");
    assert!(lines[0].contains("domains=new.other.invalid"), "{log}");
    assert!(lines[0].contains("error=Update script not found"), "{log}");
    assert!(lines[1].contains("success=true"), "{log}");
}

#[cfg(unix)]
#[test]
fn log_timestamps_use_local_time() {
    let fixture = build_fixture("log-local-time", false, false);
    // POSIX TZ string (UTC+05:30) so the test does not depend on tzdata.
    let host = HostProcess::spawn_with_env(&fixture, &[], &[("TZ", "XYZ-05:30")]);
    assert_eq!(host.close_and_wait(), Some(0));
    let now = openpath_core::time_util::current_unix_seconds();
    let log = fs::read_to_string(fixture.root.join("native-host.log")).unwrap();
    let stamp = &log[1..24];
    assert_eq!(&log[..1], "[");
    assert_eq!(&log[24..25], "]");
    let as_utc =
        openpath_core::time_util::parse_iso8601_utc(&format!("{}Z", stamp.replacen(' ', "T", 1)))
            .unwrap();
    let offset = as_utc - now;
    assert!((19_700..=19_900).contains(&offset), "{stamp} {offset}");
}

#[cfg(unix)]
#[test]
fn update_script_does_not_inherit_the_caller_environment() {
    use std::os::unix::fs::PermissionsExt;
    let fixture = build_linux_fixture("update-script-env", false, false);
    fixture.set_descriptor_value("updateTimeoutMs", json!(100));
    let script = fixture.root.join("usr/local/bin/openpath-update.sh");
    write_text(
        &script,
        "#!/bin/sh\nprintf 'BASH_ENV=%s\\nPATH=%s\\nOPENPATH_DATA_DIR=%s\\n' \"${BASH_ENV-}\" \"${PATH-}\" \"${OPENPATH_DATA_DIR-}\"\nexit 0\n",
    );
    fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();

    let run = |extra: &[(&str, &str)]| -> Value {
        let mut host = HostProcess::spawn_with_env(&fixture, &[], extra);
        let response = host.send(&json!({
            "action": "update-whitelist",
            "domains": ["never.example"]
        }));
        assert_eq!(host.close_and_wait(), Some(0));
        let mut normalized = response;
        if let Some(object) = normalized.as_object_mut() {
            object.remove("elapsedMs");
        }
        normalized
    };

    let clean = run(&[("PATH", "/usr/bin:/bin")]);
    let hostile = run(&[
        ("PATH", "/fixture/hostile-path"),
        ("BASH_ENV", "/fixture/hostile-bash-env"),
        ("OPENPATH_DATA_DIR", "/fixture/hostile-data"),
    ]);
    assert_eq!(clean["output"], hostile["output"], "{hostile}");
    assert_eq!(
        hostile, clean,
        "environment changed update-whitelist answer"
    );
}

#[test]
fn recover_captive_portal_reports_queue_write_failure() {
    let fixture = build_fixture("recovery-queue-error", false, false);
    fs::remove_file(fixture.data.join("captive-portal-active.json")).unwrap();
    let blocker = fixture.data.join("captive-portal-recovery-queue");
    fs::remove_dir_all(&blocker).unwrap();
    write_text(&blocker, "not a directory");
    let mut host = HostProcess::spawn(&fixture);
    let response = host.send(&json!({
        "action": "recover-captive-portal-navigation",
        "operation": "open",
        "triggerHost": "portal.parity.invalid"
    }));
    assert_eq!(response["success"], false);
    let error = response["error"].as_str().unwrap_or("");
    assert!(
        error.contains("Failed to write captive portal recovery request"),
        "unexpected error: {error}"
    );
    assert_eq!(host.close_and_wait(), Some(0));
}

#[test]
fn check_disables_live_portal_probe_in_offline_fixtures() {
    let fixture = build_fixture("portal-probe-disabled", false, false);
    fs::remove_file(fixture.data.join("captive-portal-active.json")).unwrap();
    let mut host = HostProcess::spawn(&fixture);
    let response = host.send(&json!({
        "action": "check",
        "domains": ["blocked9.parity.invalid"],
        "error": "NS_ERROR_UNKNOWN_HOST",
        "source": "blocked-screen-navigation"
    }));
    let result = &response["results"][0];
    assert_eq!(result["portal_recovery_signal"], "none");
    assert_eq!(result["portal_recovery_eligible"], false);
    assert_eq!(host.close_and_wait(), Some(0));
}

#[test]
fn runtime_dependency_policy_only_allows_effective_entries() {
    let fixture = build_fixture("runtime-dependency-policy", false, false);
    let mut host = HostProcess::spawn(&fixture);
    let windows_check = host.send(&json!({
        "action": "check",
        "domains": [
            "exactdep.parity.invalid",
            "overlaydep.parity.invalid",
            "pendingdep.parity.invalid"
        ]
    }));
    let results = windows_check["results"].as_array().unwrap();
    assert_eq!(results[0]["policy_decision"], "allowed");
    assert_eq!(results[0]["policy_reason"], "runtime-dependency-exact");
    assert_eq!(results[1]["policy_reason"], "default-deny");
    assert_eq!(results[2]["policy_reason"], "default-deny");
    let windows_version = host.send(&json!({"action": "get-policy-version"}))["version"]
        .as_str()
        .unwrap()
        .to_string();

    write_text(
        &fixture.native.join("native-state.json"),
        &json!({
            "machineName": "parity-machine",
            "whitelistUrl": "https://api.parity.invalid/w/tok12345678/whitelist.txt",
            "apiUrl": "https://api.parity.invalid",
            "requestApiUrl": "https://api.parity.invalid",
            "version": "9.9.9",
            "captivePortalDomains": ["portal.parity.invalid"],
            "runtimeDependencyDomains": ["exactdep.parity.invalid", "newstate.parity.invalid"]
        })
        .to_string(),
    );
    let updated_windows_version = host.send(&json!({"action": "get-policy-version"}))["version"]
        .as_str()
        .unwrap()
        .to_string();
    assert_ne!(windows_version, updated_windows_version);
    assert_eq!(host.close_and_wait(), Some(0));

    #[cfg(unix)]
    {
        let linux_fixture = build_linux_fixture("runtime-dependency-policy-linux", false, false);
        write_text(
            &linux_fixture.data.join("runtime-dependency-overlay.json"),
            &json!({
                "version": 1,
                "generation": 2,
                "appliedGeneration": 2,
                "entries": [
                    {
                        "dependencyHost": "overlaydep.parity.invalid",
                        "anchorHost": "anchor1.parity.invalid",
                        "requestType": "script",
                        "generation": 1,
                        "expiresAt": "2099-01-01T00:00:00.0000000Z"
                    },
                    {
                        "dependencyHost": "pendingdep.parity.invalid",
                        "anchorHost": "anchor1.parity.invalid",
                        "requestType": "script",
                        "generation": 3,
                        "expiresAt": "2099-01-01T00:00:00.0000000Z"
                    },
                    {
                        "dependencyHost": "expireddep.parity.invalid",
                        "anchorHost": "anchor1.parity.invalid",
                        "requestType": "script",
                        "generation": 1,
                        "expiresAt": "2020-01-01T00:00:00.0000000Z"
                    }
                ]
            })
            .to_string(),
        );
        let mut linux_host = HostProcess::spawn(&linux_fixture);
        let linux_check = linux_host.send(&json!({
            "action": "check",
            "domains": [
                "overlaydep.parity.invalid",
                "pendingdep.parity.invalid",
                "expireddep.parity.invalid"
            ]
        }));
        let linux_results = linux_check["results"].as_array().unwrap();
        assert_eq!(linux_results[0]["policy_decision"], "allowed");
        assert_eq!(
            linux_results[0]["policy_reason"],
            "runtime-dependency-exact"
        );
        assert_eq!(linux_results[1]["policy_decision"], "blocked");
        assert_eq!(linux_results[1]["policy_reason"], "default-deny");
        assert_eq!(linux_results[2]["policy_decision"], "blocked");
        assert_eq!(linux_results[2]["policy_reason"], "default-deny");
        let linux_version = linux_host.send(&json!({"action": "get-policy-version"}))["version"]
            .as_str()
            .unwrap()
            .to_string();
        write_text(
            &linux_fixture.data.join("runtime-dependency-overlay.json"),
            &json!({
                "version": 1,
                "generation": 2,
                "appliedGeneration": 2,
                "entries": [
                    {
                        "dependencyHost": "overlaydep.parity.invalid",
                        "anchorHost": "anchor1.parity.invalid",
                        "requestType": "script",
                        "generation": 1,
                        "expiresAt": "2099-01-01T00:00:00.0000000Z"
                    },
                    {
                        "dependencyHost": "newready.parity.invalid",
                        "anchorHost": "anchor1.parity.invalid",
                        "requestType": "script",
                        "generation": 2,
                        "expiresAt": "2099-01-01T00:00:00.0000000Z"
                    }
                ]
            })
            .to_string(),
        );
        let linux_version_after = linux_host.send(&json!({"action": "get-policy-version"}))
            ["version"]
            .as_str()
            .unwrap()
            .to_string();
        assert_ne!(linux_version, linux_version_after);
        assert_eq!(linux_host.close_and_wait(), Some(0));
    }
}

#[cfg(unix)]
#[test]
fn linux_layout_accepts_protected_anchor_without_origin_section() {
    let fixture = build_linux_fixture("protected-anchor-linux", false, false);
    write_text(&fixture.whitelist_path(), "## WHITELIST\ngithub.com\n");
    let mut host = HostProcess::spawn(&fixture);
    let response = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "github.com",
        "dependencyHost": "cdn.runtime-parity.invalid",
        "requestType": "script",
        "mode": "enqueue"
    }));
    assert_eq!(response["success"], true, "{response}");
    assert_eq!(response["queued"], true, "{response}");
    assert_eq!(host.close_and_wait(), Some(0));
}

#[test]
fn windows_layout_rejects_protected_anchor_without_origin_section() {
    let fixture = build_fixture("protected-anchor-windows", false, false);
    write_text(
        &fixture.native.join("whitelist.txt"),
        "## WHITELIST\ngithub.com\n",
    );
    let mut host = HostProcess::spawn(&fixture);
    let response = host.send(&json!({
        "action": "allow-local-runtime-dependency",
        "anchorHost": "github.com",
        "dependencyHost": "cdn.runtime-parity.invalid",
        "requestType": "script",
        "mode": "enqueue"
    }));
    assert_eq!(response["success"], false, "{response}");
    assert_eq!(
        response["error"],
        "Protected hosts are not accepted as runtime dependencies"
    );
    assert_eq!(host.close_and_wait(), Some(0));
}

#[cfg(unix)]
#[test]
fn linux_layout_matches_lenient_policy_entries() {
    let fixture = build_linux_fixture("lenient-policy-linux", false, false);
    write_text(
        &fixture.whitelist_path(),
        "## WHITELIST\nintranet\nprinter.local\n## BLOCKED-SUBDOMAINS\nblocked.local\nlocalban\n",
    );
    let mut host = HostProcess::spawn(&fixture);
    let response = host.send(&json!({
        "action": "check",
        "domains": ["intranet", "printer.local", "blocked.local", "sub.localban"]
    }));
    let results = response["results"].as_array().unwrap();
    assert_eq!(results[0]["policy_decision"], "allowed", "{response}");
    assert_eq!(
        results[0]["policy_reason"], "whitelist-domain",
        "{response}"
    );
    assert_eq!(results[0]["in_whitelist"], true);
    assert_eq!(results[1]["policy_decision"], "allowed", "{response}");
    assert_eq!(
        results[1]["policy_reason"], "whitelist-domain",
        "{response}"
    );
    assert_eq!(results[1]["in_whitelist"], true);
    assert_eq!(
        results[2]["policy_reason"], "blocked-subdomain",
        "{response}"
    );
    assert_eq!(
        results[3]["policy_reason"], "blocked-subdomain",
        "{response}"
    );
    assert_eq!(host.close_and_wait(), Some(0));
}

#[test]
fn windows_layout_keeps_strict_policy_entries() {
    let fixture = build_fixture("lenient-policy-windows", false, false);
    write_text(
        &fixture.native.join("whitelist.txt"),
        "## WHITELIST\nintranet\nprinter.local\n## BLOCKED-SUBDOMAINS\nblocked.local\nlocalban\n",
    );
    let mut host = HostProcess::spawn(&fixture);
    let response = host.send(&json!({
        "action": "check",
        "domains": ["intranet", "printer.local", "blocked.local", "sub.localban"]
    }));
    let results = response["results"].as_array().unwrap();
    for result in results.iter().take(4) {
        assert_eq!(result["policy_decision"], "blocked", "{response}");
        assert_eq!(result["policy_reason"], "default-deny", "{response}");
        assert_eq!(result["in_whitelist"], false, "{response}");
    }
    assert_eq!(host.close_and_wait(), Some(0));
}

#[cfg(unix)]
#[test]
fn linux_layout_check_reports_resolves_and_detects_blocked_sentinel() {
    let fixture = build_linux_fixture("resolves-linux", false, false);
    write_text(
        &fixture.whitelist_path(),
        "## WHITELIST\n1.1.1.1\n192.0.2.1\nmissing.invalid\n",
    );
    fixture.set_descriptor_value("dnsLookup", json!(true));
    let mut host = HostProcess::spawn(&fixture);
    let response = host.send(&json!({
        "action": "check",
        "domains": ["1.1.1.1", "192.0.2.1", "missing.invalid"]
    }));
    let results = response["results"].as_array().unwrap();
    assert_eq!(results[0]["resolves"], true, "{response}");
    assert_eq!(results[0]["resolved_ip"], "1.1.1.1", "{response}");
    assert_eq!(results[1]["resolves"], false, "{response}");
    assert_eq!(results[1]["resolved_ip"], "192.0.2.1", "{response}");
    assert_eq!(results[2]["resolves"], false, "{response}");
    assert_eq!(results[2]["resolved_ip"], Value::Null, "{response}");
    assert_eq!(host.close_and_wait(), Some(0));
}

#[test]
fn windows_layout_check_keeps_resolved_ip_without_resolves() {
    let fixture = build_fixture("resolves-windows", false, false);
    write_text(
        &fixture.whitelist_path(),
        "## WHITELIST\n1.1.1.1\n192.0.2.1\nmissing.invalid\n",
    );
    fixture.set_descriptor_value("dnsLookup", json!(true));
    let mut host = HostProcess::spawn(&fixture);
    let response = host.send(&json!({
        "action": "check",
        "domains": ["1.1.1.1", "192.0.2.1", "missing.invalid"]
    }));
    let results = response["results"].as_array().unwrap();
    for result in results {
        assert!(result.get("resolves").is_none(), "{response}");
    }
    assert_eq!(results[0]["resolved_ip"], "1.1.1.1", "{response}");
    assert_eq!(results[1]["resolved_ip"], "192.0.2.1", "{response}");
    assert_eq!(results[2]["resolved_ip"], Value::Null, "{response}");
    assert_eq!(host.close_and_wait(), Some(0));
}

#[test]
fn loopback_and_local_content_rule_fixtures_match_contract() {
    let fixture = build_fixture("loopback", true, true);
    let mut host = HostProcess::spawn(&fixture);
    let loopback_path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../../tests/contracts/loopback-hosts.json");
    let loopback_cases: Vec<Value> =
        serde_json::from_str(&fs::read_to_string(loopback_path).unwrap()).unwrap();
    let domains: Vec<String> = loopback_cases
        .iter()
        .filter_map(|case| {
            let host = case["host"].as_str()?;
            if host.starts_with('[') {
                None
            } else {
                Some(host.to_string())
            }
        })
        .collect();
    let response = host.send(&json!({"action": "check", "domains": domains}));
    let results = response["results"].as_array().unwrap();
    let mut result_index = 0usize;
    for case in &loopback_cases {
        let host_name = case["host"].as_str().unwrap();
        if host_name.starts_with('[') {
            continue;
        }
        let result = &results[result_index];
        result_index += 1;
        if case["loopback"].as_bool().unwrap() {
            assert_eq!(result["policy_decision"], "allowed", "{}", host_name);
            assert_eq!(result["policy_reason"], "loopback", "{}", host_name);
        } else {
            assert_eq!(result["policy_decision"], "blocked", "{}", host_name);
            assert_eq!(result["policy_reason"], "default-deny", "{}", host_name);
        }
    }
    let local_content = host.send(&json!({"action": "get-local-content-policy"}));
    assert_eq!(local_content["policy_decision"], "allowed");
    assert_eq!(local_content["policy_reason"], "local-content");
    assert_eq!(host.close_and_wait(), Some(0));
}

#[test]
fn malformed_json_recovers_but_framing_errors_close_with_literal_log_reason() {
    let fixture = build_fixture("errors", false, false);
    let mut host = HostProcess::spawn(&fixture);
    let bad = b"{\"action\":\"ping\"";
    let mut malformed = Vec::new();
    malformed.extend_from_slice(&(bad.len() as u32).to_le_bytes());
    malformed.extend_from_slice(bad);
    host.send_raw(&malformed);
    let error = host.read_frame().unwrap();
    assert_eq!(error["success"], false);
    assert!(!error["error"].as_str().unwrap().is_empty());
    let pong = host.send(&json!({"action": "ping"}));
    assert_eq!(pong["success"], true);
    assert_eq!(pong["message"], "pong");

    host.send_raw(&[0xFF, 0xFF, 0xFF, 0xFF]);
    assert!(host.read_frame().is_none());
    assert_eq!(host.close_and_wait(), Some(0));
    let log = fs::read_to_string(fixture.root.join("native-host.log")).unwrap();
    assert!(
        log.contains("Native host stdin read stopped: reason=invalid-frame-length header=ffffffff")
    );

    let fixture = build_fixture("truncated", false, false);
    let mut host = HostProcess::spawn(&fixture);
    host.send_raw(&64i32.to_le_bytes());
    host.send_raw(b"{\"action\":");
    host.close_stdin();
    assert!(host.read_frame().is_none());
    assert_eq!(host.close_and_wait(), Some(0));
    let log = fs::read_to_string(fixture.root.join("native-host.log")).unwrap();
    assert!(log.contains("Native host stdin read stopped: reason=payload-eof"));

    let fixture = build_fixture("oversized", false, false);
    let mut host = HostProcess::spawn(&fixture);
    host.send_raw(&(2_000_000i32).to_le_bytes());
    host.send_raw(b"{\"action\":\"ping\"}");
    assert!(host.read_frame().is_none());
    assert_eq!(host.close_and_wait(), Some(0));
    let log = fs::read_to_string(fixture.root.join("native-host.log")).unwrap();
    assert!(log.contains("Native host stdin read stopped: reason=invalid-frame-length header="));

    let fixture = build_fixture("clean-eof", false, false);
    let host = HostProcess::spawn(&fixture);
    assert_eq!(host.close_and_wait(), Some(0));
    let log = fs::read_to_string(fixture.root.join("native-host.log")).unwrap();
    assert!(log.contains("Native host stdin read stopped: reason=stdin-eof"));
}

#[test]
fn short_session_emits_one_startup_profile_before_exit() {
    let fixture = build_fixture("short-session-profile", false, false);
    let host = HostProcess::spawn(&fixture);
    assert_eq!(host.close_and_wait(), Some(0));
    let log = fs::read_to_string(fixture.root.join("native-host.log")).unwrap();
    let profile_lines: Vec<&str> = log
        .lines()
        .filter(|line| {
            line.split_whitespace()
                .any(|token| token == "stage=startup-profile")
        })
        .collect();
    assert_eq!(profile_lines.len(), 1, "{profile_lines:?}");
    let ping_field = profile_lines[0]
        .split_whitespace()
        .find_map(|token| token.strip_prefix("pingMs="))
        .unwrap();
    let ping_ms: i64 = ping_field.parse().unwrap();
    assert!(ping_ms >= 0, "{}", profile_lines[0]);
    let profile_pos = log.find("stage=startup-profile ").unwrap();
    let exiting_pos = log.find("Native host process exiting").unwrap();
    assert!(profile_pos < exiting_pos);
}

#[test]
fn overlay_cli_round_trip_matches_linux_contract() {
    let fixture = build_fixture("overlay-cli", false, false);
    let overlay = fixture.root.join("overlay.json");
    let requests = fixture.root.join("requests.jsonl");
    write_text(
        &requests,
        "{\"anchorHost\":\"anchor1.parity.invalid\",\"dependencyHost\":\"cdn.parity.invalid\",\"requestType\":\"fetch\"}\n",
    );
    let exe = env!("CARGO_BIN_EXE_openpath-native-host");
    let output = Command::new(exe)
        .args([
            "update",
            "--overlay",
            overlay.to_str().unwrap(),
            "--requests",
            requests.to_str().unwrap(),
            "--whitelist",
            "anchor1.parity.invalid",
            "--protected-hosts",
            "github.com",
        ])
        .output()
        .unwrap();
    assert!(output.status.success());
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(stdout.contains("processed=1"));
    assert!(stdout.contains("changed=true"));
    let doc: Value = serde_json::from_str(&fs::read_to_string(&overlay).unwrap()).unwrap();
    assert_eq!(doc["generation"], 1);
    assert_eq!(doc["appliedGeneration"], 0);
    assert_eq!(doc["entries"][0]["generation"], 1);
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = fs::metadata(&overlay).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode, 0o644);
    }
    let mark = Command::new(exe)
        .args(["mark-applied", "--overlay", overlay.to_str().unwrap()])
        .output()
        .unwrap();
    assert!(mark.status.success());
    let doc: Value = serde_json::from_str(&fs::read_to_string(&overlay).unwrap()).unwrap();
    assert_eq!(doc["appliedGeneration"], 1);
    let domains = Command::new(exe)
        .args([
            "domains",
            "--overlay",
            overlay.to_str().unwrap(),
            "--prune",
            "true",
            "--whitelist",
            "anchor1.parity.invalid",
        ])
        .output()
        .unwrap();
    assert!(domains.status.success());
    assert_eq!(
        String::from_utf8_lossy(&domains.stdout).trim(),
        "cdn.parity.invalid"
    );
}

proptest! {
    #[test]
    fn frame_reader_never_panics_on_arbitrary_bytes(bytes in proptest::collection::vec(any::<u8>(), 0..4096)) {
        let _ = parse_frames_for_test(&bytes);
    }

    #[test]
    fn corrupt_json_frame_does_not_close_session(
        corrupt in proptest::collection::vec(any::<u8>(), 1..200),
        action in "[a-z-]{1,20}"
    ) {
        let mut stream = Vec::new();
        stream.extend_from_slice(&(corrupt.len() as u32).to_le_bytes());
        stream.extend_from_slice(&corrupt);
        stream.extend_from_slice(&encode_frame(&json!({"action": action})).unwrap());
        let messages = parse_frames_for_test(&stream);
        // A corrupt frame is either ignored or rejected, but a subsequent valid
        // frame must still be parsed unless the corrupt payload happened to be
        // a valid JSON frame with the same length.
        if !corrupt.is_empty() {
            let parsed_as_json = std::str::from_utf8(&corrupt)
                .ok()
                .and_then(|text| serde_json::from_str::<Value>(text).ok())
                .is_some();
            if !parsed_as_json {
                prop_assert!(messages.iter().any(|value| value["action"] == action));
            }
        }
    }

    #[test]
    fn oversized_or_zero_length_headers_close_without_messages(length in prop_oneof![
        Just(0i32),
        Just(-1i32),
        Just(i32::MIN),
        1_048_577i32..=i32::MAX,
    ]) {
        let mut stream = Vec::new();
        stream.extend_from_slice(&length.to_le_bytes());
        stream.extend_from_slice(b"{\"action\":\"ping\"}");
        let messages = parse_frames_for_test(&stream);
        prop_assert!(messages.is_empty());
    }
}

// ---------------------------------------------------------------------------
// get-navigation-policy
// ---------------------------------------------------------------------------

const LEARNED: &str = "dep-q7m2.example";
const FAR_FUTURE: &str = "2099-01-01T00:00:00.0000000Z";
const LONG_AGO: &str = "2001-01-01T00:00:00.0000000Z";

/// `false` is the Windows layout (with `native-state.json`), `true` the Linux one.
fn layouts() -> &'static [bool] {
    if cfg!(windows) {
        &[false]
    } else {
        &[false, true]
    }
}

struct Navigation {
    fixture: Fixture,
    linux: bool,
}

impl Navigation {
    fn new(label: &str, linux: bool) -> Self {
        let fixture = if linux {
            build_linux_fixture(&format!("nav-{label}-{linux}"), false, false)
        } else {
            build_fixture(&format!("nav-{label}-{linux}"), false, false)
        };
        let navigation = Self { fixture, linux };
        navigation.learn(&[LEARNED]);
        navigation
    }

    fn learn(&self, hosts: &[&str]) {
        let entries: Vec<(&str, i64, &str)> =
            hosts.iter().map(|host| (*host, 1, FAR_FUTURE)).collect();
        self.write_overlay(&entries);
    }

    fn write_overlay(&self, entries: &[(&str, i64, &str)]) {
        let entries: Vec<Value> = entries
            .iter()
            .map(|(host, generation, expires_at)| {
                json!({
                    "dependencyHost": host,
                    "anchorHost": "anchor1.parity.invalid",
                    "requestType": "script",
                    "generation": generation,
                    "expiresAt": expires_at
                })
            })
            .collect();
        self.write_data(
            "runtime-dependency-overlay.json",
            &json!({"version": 1, "generation": 2, "appliedGeneration": 2, "entries": entries})
                .to_string(),
        );
    }

    fn write_data(&self, name: &str, text: &str) {
        write_text(&self.fixture.data.join(name), text);
    }

    fn write_etc(&self, name: &str, text: &str) {
        write_text(&self.fixture.etc.join(name), text);
    }

    fn set_state(&self, key: &str, value: Value) {
        let path = self.fixture.native.join("native-state.json");
        let mut state: Value = serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
        state[key] = value;
        write_text(&path, &state.to_string());
    }

    fn declare_portal(&self, host: &str) {
        if self.linux {
            self.write_etc(
                "captive-portal-domains.conf",
                &format!("# declared portals\n\n  {}.\n", host.to_ascii_uppercase()),
            );
        } else {
            self.set_state("captivePortalDomains", json!([host]));
        }
    }

    fn host(&self) -> HostProcess {
        HostProcess::spawn(&self.fixture)
    }
}

fn navigation_results(host: &mut HostProcess, domains: &[&str]) -> Vec<Value> {
    let response = host.send(&json!({"action": "get-navigation-policy", "domains": domains}));
    assert_eq!(response["success"], true, "{response}");
    assert_eq!(response["action"], "get-navigation-policy", "{response}");
    response["results"].as_array().unwrap().clone()
}

fn embedded_only_of(host: &mut HostProcess, domains: &[&str]) -> Vec<bool> {
    let results = navigation_results(host, domains);
    assert_eq!(results.len(), domains.len());
    results
        .iter()
        .zip(domains)
        .map(|(result, domain)| {
            assert_eq!(result["domain"], *domain);
            result["embedded_only"].as_bool().unwrap()
        })
        .collect()
}

fn is_embedded_only(host: &mut HostProcess, domain: &str) -> bool {
    embedded_only_of(host, &[domain])[0]
}

#[cfg(unix)]
fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
}

#[test]
fn navigation_policy_learned_domain_is_embedded_only() {
    for &linux in layouts() {
        let navigation = Navigation::new("learned", linux);
        assert!(is_embedded_only(&mut navigation.host(), LEARNED), "{linux}");
    }
}

#[test]
fn navigation_policy_trusts_the_overlay_over_a_lagging_native_state() {
    for &linux in layouts() {
        let navigation = Navigation::new("lagging", linux);
        let mut host = navigation.host();
        assert!(is_embedded_only(&mut host, LEARNED), "{linux}");
        if !linux {
            let check = host.send(&json!({"action": "check", "domains": [LEARNED]}));
            assert_eq!(check["results"][0]["policy_decision"], "blocked");
            assert_eq!(check["results"][0]["policy_reason"], "default-deny");
        }
    }
}

#[test]
fn navigation_policy_falls_back_to_native_state_without_a_usable_overlay() {
    let navigation = Navigation::new("fallback", false);
    let stored = "dep-stored.example";
    navigation.set_state("runtimeDependencyDomains", json!([stored]));
    let mut host = navigation.host();
    // A readable overlay is the authority: the state list is ignored.
    assert_eq!(
        embedded_only_of(&mut host, &[stored, LEARNED]),
        [false, true]
    );
    for broken in ["{\"entries\": [", "", "[]"] {
        navigation.write_data("runtime-dependency-overlay.json", broken);
        assert_eq!(
            embedded_only_of(&mut host, &[stored, LEARNED]),
            [true, false],
            "{broken:?}"
        );
    }
    fs::remove_file(
        navigation
            .fixture
            .data
            .join("runtime-dependency-overlay.json"),
    )
    .unwrap();
    assert_eq!(
        embedded_only_of(&mut host, &[stored, LEARNED]),
        [true, false]
    );
}

#[test]
fn navigation_policy_declared_portal_domains_are_not_embedded_only() {
    for &linux in layouts() {
        let navigation = Navigation::new("portal-domain", linux);
        let portal = "portal-w3.example";
        let child = "login.portal-w3.example";
        navigation.learn(&[portal, child, LEARNED]);
        let mut host = navigation.host();
        assert_eq!(
            embedded_only_of(&mut host, &[portal, child, LEARNED]),
            [true, true, true]
        );
        navigation.declare_portal(portal);
        assert_eq!(
            embedded_only_of(&mut host, &[portal, child, LEARNED]),
            [false, false, true],
            "{linux}"
        );
    }
}

#[cfg(unix)]
#[test]
fn navigation_policy_portal_domains_file_can_be_relocated() {
    let navigation = Navigation::new("portal-conf", true);
    navigation.write_etc(
        "captive-portal-domains.conf",
        &format!("{LEARNED} # trailing comment\n"),
    );
    let mut host = navigation.host();
    assert!(!is_embedded_only(&mut host, LEARNED));
}

#[test]
fn navigation_policy_is_suspended_while_a_windows_portal_is_in_progress() {
    // The fixture ships an active `captive-portal-active.json`; this action must
    // ignore it and read only the public projection.
    let navigation = Navigation::new("portal-windows", false);
    let mut host = navigation.host();
    assert!(is_embedded_only(&mut host, LEARNED));
    let marker = |active: bool, expires_at: &str| {
        json!({"active": active, "expiresAt": expires_at}).to_string()
    };
    navigation.write_data("captive-portal-public.json", &marker(true, FAR_FUTURE));
    assert!(!is_embedded_only(&mut host, LEARNED));
    for inactive in [marker(true, LONG_AGO), marker(false, FAR_FUTURE)] {
        navigation.write_data("captive-portal-public.json", &inactive);
        assert!(is_embedded_only(&mut host, LEARNED), "{inactive}");
    }
    let relocated_navigation = Navigation::new("portal-windows-relocated", false);
    relocated_navigation.write_data("captive-portal-public.json", &marker(true, FAR_FUTURE));
    let mut relocated = relocated_navigation.host();
    assert!(!is_embedded_only(&mut relocated, LEARNED));
}

#[cfg(unix)]
#[test]
fn navigation_policy_is_suspended_while_a_linux_portal_is_in_progress() {
    let navigation = Navigation::new("portal-linux", true);
    let mut host = navigation.host();
    assert!(is_embedded_only(&mut host, LEARNED));
    let now = unix_now();
    let cases = [
        (
            format!("{now}\nexpires={}\nmono_start=1\n", now + 600),
            false,
        ),
        (format!("{now}\nexpires={}\n", now - 1), true),
        (format!("{now}\n"), false),
        (String::new(), true),
    ];
    for (marker, expected) in &cases {
        navigation.write_data("captive-portal-active.state", marker);
        assert_eq!(
            is_embedded_only(&mut host, LEARNED),
            *expected,
            "{marker:?}"
        );
    }
    let relocated_navigation = Navigation::new("portal-linux-relocated", true);
    relocated_navigation.write_data("captive-portal-active.state", &format!("{now}\n"));
    let mut relocated = relocated_navigation.host();
    assert!(!is_embedded_only(&mut relocated, LEARNED));
}

#[test]
fn navigation_policy_kill_switch_is_evaluated_on_every_call() {
    for &linux in layouts() {
        let navigation = Navigation::new("kill-switch", linux);
        let mut host = navigation.host();
        assert!(is_embedded_only(&mut host, LEARNED), "{linux}");
        if linux {
            navigation.write_etc("embedded-only-navigation-guard.conf", "disabled\n");
            assert!(!is_embedded_only(&mut host, LEARNED));
            navigation.write_etc("embedded-only-navigation-guard.conf", "disabled=0\n");
            assert!(is_embedded_only(&mut host, LEARNED));
            let relocated_navigation = Navigation::new("kill-switch-relocated", true);
            relocated_navigation.write_etc("embedded-only-navigation-guard.conf", "disabled\n");
            let mut relocated = relocated_navigation.host();
            assert!(!is_embedded_only(&mut relocated, LEARNED));
        } else {
            for on in [json!(true), json!("on")] {
                navigation.set_state("embeddedOnlyNavigationGuardDisabled", on);
                assert!(!is_embedded_only(&mut host, LEARNED));
            }
            navigation.set_state("embeddedOnlyNavigationGuardDisabled", json!(false));
            assert!(is_embedded_only(&mut host, LEARNED));
        }
    }
}

#[test]
fn navigation_policy_is_false_for_an_inactive_or_unreadable_policy() {
    for &linux in layouts() {
        let navigation = Navigation::new("inactive", linux);
        let mut host = navigation.host();
        assert!(is_embedded_only(&mut host, LEARNED), "{linux}");

        let flag = navigation.fixture.data.join("system-disabled.flag");
        write_text(&flag, "");
        if cfg!(windows) {
            assert!(is_embedded_only(&mut host, LEARNED), "{linux}");
        } else {
            assert!(!is_embedded_only(&mut host, LEARNED), "{linux}");
        }
        fs::remove_file(&flag).unwrap();

        let whitelist = navigation.fixture.native.join("whitelist.txt");
        write_text(&whitelist, "# DESACTIVADO\n## WHITELIST\n");
        assert!(!is_embedded_only(&mut host, LEARNED), "{linux}");

        fs::remove_file(&whitelist).unwrap();
        let results = navigation_results(&mut host, &[LEARNED]);
        assert_eq!(
            results,
            [json!({"domain": LEARNED, "embedded_only": false, "policy_version": ""})],
            "{linux}"
        );
    }
}

#[test]
fn navigation_policy_is_suspended_while_dns_failure_mode_is_open() {
    for &linux in layouts() {
        let navigation = Navigation::new("failure-mode", linux);
        let mut host = navigation.host();
        assert!(is_embedded_only(&mut host, LEARNED), "{linux}");
        let (name, open, closed) = if linux {
            (
                "health-status",
                json!({"status": "FAIL_OPEN", "fail_count": 3}),
                vec![json!({"status": "PROTECTED", "fail_count": 3})],
            )
        } else {
            // The Windows projection counts only until its own expiry: a program
            // that holds the file cannot keep the guard suspended.
            (
                "dns-failure-mode-public.json",
                json!({"mode": "Open", "expiresAt": FAR_FUTURE}),
                vec![
                    json!({"mode": "protected", "expiresAt": FAR_FUTURE}),
                    json!({"mode": "open", "expiresAt": LONG_AGO}),
                    json!({"mode": "open"}),
                    json!({"mode": "open", "expiresAt": "not-a-date"}),
                    json!({"mode": "open", "expiresAt": "2099-01-01T00:00:00"}),
                    json!({"mode": "open", "expiresAt": 4102444800_u64}),
                ],
            )
        };
        navigation.write_data(name, &open.to_string());
        assert!(!is_embedded_only(&mut host, LEARNED), "{linux}");
        let not_open = closed.iter().map(Value::to_string);
        for not_open in not_open.chain(["{broken".to_string()]) {
            navigation.write_data(name, &not_open);
            assert!(is_embedded_only(&mut host, LEARNED), "{not_open}");
        }
        let relocated_navigation = Navigation::new("failure-mode-relocated", linux);
        relocated_navigation.write_data(name, &open.to_string());
        let mut relocated = relocated_navigation.host();
        assert!(!is_embedded_only(&mut relocated, LEARNED), "{linux}");
    }
}

#[test]
fn navigation_policy_protected_infrastructure_is_not_embedded_only() {
    for &linux in layouts() {
        let navigation = Navigation::new("protected", linux);
        // `api.parity.invalid` is the configured control plane.
        if linux {
            navigation.write_etc("api-url.conf", "https://api.parity.invalid\n");
        }
        let hosts = ["github.com", "api.parity.invalid", LEARNED];
        navigation.learn(&hosts);
        assert_eq!(
            embedded_only_of(&mut navigation.host(), &hosts),
            [false, false, true],
            "{linux}"
        );
    }
}

#[test]
fn navigation_policy_loopback_and_literal_ips_are_not_embedded_only() {
    for &linux in layouts() {
        let navigation = Navigation::new("loopback", linux);
        let hosts = [
            "app.localhost",
            "127.0.0.1",
            "127.9.8.7",
            "10.20.30.40",
            "192.0.2.7",
        ];
        navigation.learn(&hosts);
        let mut host = navigation.host();
        assert_eq!(embedded_only_of(&mut host, &hosts), [false; 5], "{linux}");
        // Not a valid query domain: dropped, exactly as `check` drops it.
        assert!(navigation_results(&mut host, &["::1"]).is_empty());
    }
}

#[test]
fn navigation_policy_blocked_subdomain_is_not_embedded_only() {
    for &linux in layouts() {
        let navigation = Navigation::new("blocked-subdomain", linux);
        navigation.learn(&["blocked9.parity.invalid", LEARNED]);
        assert_eq!(
            embedded_only_of(
                &mut navigation.host(),
                &["blocked9.parity.invalid", LEARNED]
            ),
            [false, true],
            "{linux}"
        );
    }
}

#[test]
fn navigation_policy_subdomain_of_a_learned_domain_is_not_embedded_only() {
    for &linux in layouts() {
        let navigation = Navigation::new("child", linux);
        let child = format!("deeper.{LEARNED}");
        assert_eq!(
            embedded_only_of(&mut navigation.host(), &[&child, LEARNED]),
            [false, true],
            "{linux}"
        );
    }
}

#[test]
fn navigation_policy_expired_or_unapplied_entries_are_not_embedded_only() {
    for &linux in layouts() {
        let navigation = Navigation::new("stale", linux);
        navigation.write_overlay(&[
            ("dep-expired.example", 1, LONG_AGO),
            ("dep-garbled.example", 1, "tomorrow"),
            ("dep-pending.example", 3, FAR_FUTURE),
            (LEARNED, 2, FAR_FUTURE),
        ]);
        assert_eq!(
            embedded_only_of(
                &mut navigation.host(),
                &[
                    "dep-expired.example",
                    "dep-garbled.example",
                    "dep-pending.example",
                    LEARNED
                ]
            ),
            [false, false, false, true],
            "{linux}"
        );
    }
}

#[test]
fn navigation_policy_whitelisted_or_unknown_domains_are_not_embedded_only() {
    for &linux in layouts() {
        let navigation = Navigation::new("whitelisted", linux);
        navigation.learn(&["depwhitelisted.parity.invalid", LEARNED]);
        assert_eq!(
            embedded_only_of(
                &mut navigation.host(),
                &[
                    "depwhitelisted.parity.invalid",
                    "anchor1.parity.invalid",
                    "dep-unknown.example",
                    LEARNED
                ]
            ),
            [false, false, false, true],
            "{linux}"
        );
    }
}

#[test]
fn navigation_policy_response_validates_domains_like_check_and_echoes_the_id() {
    let navigation = Navigation::new("shape", false);
    let mut host = navigation.host();
    let version = host.send(&json!({"action": "get-policy-version"}))["version"].clone();
    let response = host.send(&json!({
        "action": "get-navigation-policy",
        "id": "nav-1",
        "domains": [" DEP-Q7M2.example. ", "not a host", "https://x.example/p", 7, "dep-unknown.example"]
    }));
    assert_eq!(
        response,
        json!({
            "success": true,
            "action": "get-navigation-policy",
            "id": "nav-1",
            "results": [
                {"domain": LEARNED, "embedded_only": true, "policy_version": version},
                {"domain": "dep-unknown.example", "embedded_only": false, "policy_version": version}
            ]
        })
    );
    let many: Vec<String> = (0..60).map(|index| format!("h{index}.example")).collect();
    let capped = host.send(&json!({"action": "get-navigation-policy", "domains": many}));
    assert_eq!(capped["results"].as_array().unwrap().len(), 50);
    let empty = host.send(&json!({"action": "get-navigation-policy"}));
    assert_eq!(empty["success"], true);
    assert_eq!(empty["results"], json!([]));
}

#[test]
fn navigation_policy_capability_is_announced_with_everything_else_disabled() {
    let navigation = Navigation::new("capability", false);
    navigation.write_data(
        "config.json",
        &json!({
            "runtimeDependencyPersistentTransportDisabled": true,
            "extensionDiagnosticsDisabled": true
        })
        .to_string(),
    );
    navigation.set_state("embeddedOnlyNavigationGuardDisabled", json!(true));
    let pong = navigation.host().send(&json!({"action": "ping"}));
    assert_eq!(
        pong["capabilities"],
        json!([
            "runtime-dependency-check-batch",
            "message-id-echo",
            "signed-policy",
            "navigation-policy",
            "local-hosts"
        ])
    );
}

fn files_under(dir: &Path, into: &mut Vec<(PathBuf, Vec<u8>)>) {
    for entry in fs::read_dir(dir).unwrap() {
        let path = entry.unwrap().path();
        if path.is_dir() {
            files_under(&path, into);
        } else if path.file_name().unwrap() != "native-host.log" {
            into.push((path.clone(), fs::read(&path).unwrap()));
        }
    }
    into.sort();
}

#[test]
fn navigation_policy_writes_nothing_and_logs_no_domains() {
    for &linux in layouts() {
        let navigation = Navigation::new("read-only", linux);
        let mut before = Vec::new();
        files_under(&navigation.fixture.root, &mut before);
        let mut host = navigation.host();
        for _ in 0..3 {
            assert!(is_embedded_only(&mut host, LEARNED));
        }
        assert_eq!(host.close_and_wait(), Some(0));
        let mut after = Vec::new();
        files_under(&navigation.fixture.root, &mut after);
        assert_eq!(before, after, "{linux}");
        let log =
            fs::read_to_string(navigation.fixture.root.join("native-host.log")).unwrap_or_default();
        assert!(!log.contains(LEARNED), "{log}");
        assert!(!log.contains("Action: get-navigation-policy"), "{log}");
    }
}

const CHECK_GOLDEN_DOMAINS: [&str; 8] = [
    "anchor1.parity.invalid",
    "blocked9.parity.invalid",
    "exactdep.parity.invalid",
    "overlaydep.parity.invalid",
    "portal.parity.invalid",
    "unlisted1.parity.invalid",
    "127.0.0.1",
    "localhost",
];

/// Captured from the host as it was before `get-navigation-policy` existed.
const WINDOWS_GOLDEN_VERSION: &str =
    "96f62b940586fcc557a07ac3a46d67b6723daaa7098919448fe9d567f3d47190";
const LINUX_GOLDEN_VERSION: &str =
    "33b5e2087b326b1e731c0c3488df25be7a49d1fafbd39f7f72a6e192189e0446";

fn check_golden(linux: bool) -> Value {
    let allowed = |reason: &'static str| ("allowed", reason);
    let blocked = |reason: &'static str| ("blocked", reason);
    let state_dep = |linux: bool| {
        if linux {
            blocked("default-deny")
        } else {
            allowed("runtime-dependency-exact")
        }
    };
    let decisions = [
        allowed("whitelist-domain"),
        blocked("blocked-subdomain"),
        state_dep(linux),
        state_dep(!linux),
        if linux {
            blocked("default-deny")
        } else {
            allowed("captive-portal-domain")
        },
        blocked("default-deny"),
        blocked("loopback-not-allowed"),
        blocked("loopback-not-allowed"),
    ];
    let results: Vec<Value> = CHECK_GOLDEN_DOMAINS
        .iter()
        .zip(decisions)
        .map(|(domain, (decision, reason))| {
            let permitted = decision == "allowed";
            let mut result = json!({
                "domain": domain,
                "in_whitelist": permitted,
                "policy_active": true,
                "policy_decision": decision,
                "policy_reason": reason,
                "policy_version": if linux { LINUX_GOLDEN_VERSION } else { WINDOWS_GOLDEN_VERSION },
                "portal_recovery_eligible": !permitted,
                "portal_recovery_signal": "marker",
                "resolved_ip": null
            });
            if linux {
                result["resolves"] = json!(false);
            }
            result
        })
        .collect();
    json!({"action": "check", "success": true, "results": results})
}

#[test]
fn navigation_policy_leaves_check_unchanged() {
    for &linux in layouts() {
        let fixture = if linux {
            build_linux_fixture(&format!("nav-check-{linux}"), false, false)
        } else {
            build_fixture(&format!("nav-check-{linux}"), false, false)
        };
        let navigation = Navigation { fixture, linux };
        if linux {
            // Declared portals from the file feed only the new action.
            navigation.write_etc("captive-portal-domains.conf", "unlisted1.parity.invalid\n");
        }
        let mut host = navigation.host();
        let check = json!({"action": "check", "domains": CHECK_GOLDEN_DOMAINS});
        assert_eq!(host.send(&check), check_golden(linux), "{linux}");
        navigation_results(&mut host, &CHECK_GOLDEN_DOMAINS);
        assert_eq!(host.send(&check), check_golden(linux), "{linux}");
    }
}

fn policy_version(host: &mut HostProcess) -> String {
    host.send(&json!({"action": "get-policy-version"}))["version"]
        .as_str()
        .unwrap()
        .to_string()
}

#[cfg(unix)]
#[test]
fn navigation_policy_linux_version_changes_only_while_the_guard_is_suspended() {
    let fixture = build_linux_fixture("nav-version-linux", false, false);
    let navigation = Navigation {
        fixture,
        linux: true,
    };
    let mut host = navigation.host();
    assert_eq!(policy_version(&mut host), LINUX_GOLDEN_VERSION);
    navigation.write_etc("embedded-only-navigation-guard.conf", "disabled=0\n");
    navigation.write_data("captive-portal-active.state", "1\nexpires=2\n");
    navigation.write_data("health-status", "{\"status\": \"OK\"}");
    assert_eq!(policy_version(&mut host), LINUX_GOLDEN_VERSION);

    navigation.write_etc("embedded-only-navigation-guard.conf", "disabled\n");
    let guard_disabled = policy_version(&mut host);
    navigation.write_data("captive-portal-active.state", "1\n");
    let both = policy_version(&mut host);
    fs::remove_file(
        navigation
            .fixture
            .etc
            .join("embedded-only-navigation-guard.conf"),
    )
    .unwrap();
    let portal = policy_version(&mut host);
    let versions = [LINUX_GOLDEN_VERSION, &guard_disabled, &both, &portal];
    for (index, version) in versions.iter().enumerate() {
        assert!(!versions[index + 1..].contains(version), "{versions:?}");
    }
    assert_eq!(
        navigation_results(&mut host, &["dep-unknown.example"])[0]["policy_version"],
        portal
    );
    fs::remove_file(navigation.fixture.data.join("captive-portal-active.state")).unwrap();
    assert_eq!(policy_version(&mut host), LINUX_GOLDEN_VERSION);

    navigation.write_data("health-status", r#"{"status":"FAIL_OPEN"}"#);
    let fail_open = policy_version(&mut host);
    assert_ne!(fail_open, LINUX_GOLDEN_VERSION);
    assert_eq!(
        navigation_results(&mut host, &["dep-unknown.example"])[0]["policy_version"],
        fail_open
    );
    navigation.write_data("health-status", r#"{"status":"OK"}"#);
    assert_eq!(policy_version(&mut host), LINUX_GOLDEN_VERSION);
}

#[test]
fn navigation_policy_updates_windows_version_for_portal_and_fail_open_markers() {
    let navigation = Navigation::new("version-windows", false);
    let mut host = navigation.host();
    let before = policy_version(&mut host);

    navigation.write_data(
        "captive-portal-public.json",
        &json!({"active": true, "expiresAt": FAR_FUTURE}).to_string(),
    );
    let portal = policy_version(&mut host);
    assert_ne!(portal, before);

    navigation.write_data(
        "dns-failure-mode-public.json",
        &json!({"mode": "open", "expiresAt": FAR_FUTURE}).to_string(),
    );
    let both = policy_version(&mut host);
    assert_ne!(both, before);
    assert_ne!(both, portal);

    navigation.write_data(
        "captive-portal-public.json",
        &json!({"active": true, "expiresAt": "2001-01-01T00:00:00.0000000Z"}).to_string(),
    );
    let fail_open_only = policy_version(&mut host);
    assert_ne!(fail_open_only, before);
    assert_ne!(fail_open_only, portal);
    assert_ne!(fail_open_only, both);

    navigation.write_data(
        "dns-failure-mode-public.json",
        &json!({"mode": "open", "expiresAt": "2001-01-01T00:00:00.0000000Z"}).to_string(),
    );
    assert_eq!(policy_version(&mut host), before);
}

#[test]
fn get_local_hosts_returns_sorted_non_loopback_ips_and_hostnames() {
    let fixture = build_fixture("local-hosts", false, false);
    let mut host = HostProcess::spawn(&fixture);
    let response = host.send(&json!({"action": "get-local-hosts"}));
    assert_eq!(response["success"], true);
    assert_eq!(response["action"], "get-local-hosts");

    let ips: Vec<String> = response["ips"]
        .as_array()
        .unwrap()
        .iter()
        .map(|value| value.as_str().unwrap().to_string())
        .collect();
    let mut sorted_ips = ips.clone();
    sorted_ips.sort();
    sorted_ips.dedup();
    assert_eq!(ips, sorted_ips);
    assert!(!ips
        .iter()
        .any(|ip| ip == "127.0.0.1" || ip == "::1" || ip == "0.0.0.0" || ip == "::"));

    let hostnames: Vec<String> = response["hostnames"]
        .as_array()
        .unwrap()
        .iter()
        .map(|value| value.as_str().unwrap().to_string())
        .collect();
    let mut sorted_names = hostnames.clone();
    sorted_names.sort();
    sorted_names.dedup();
    assert_eq!(hostnames, sorted_names);
    assert!(!hostnames.iter().any(|name| name == "localhost"));
    assert!(hostnames.iter().any(|name| name.ends_with(".local")));
}

// ---------------------------------------------------------------------------
// Phase 1: environment must not decide host answers
// ---------------------------------------------------------------------------

fn link_host_executable(exe_dir: &Path) -> PathBuf {
    let source = PathBuf::from(env!("CARGO_BIN_EXE_openpath-native-host"));
    let name = source.file_name().unwrap().to_owned();
    let destination = exe_dir.join(name);
    let _ = fs::remove_file(&destination);
    fs::hard_link(&source, &destination).unwrap();
    destination
}

fn base_host_env(root: &Path) -> Vec<(String, String)> {
    let home = root.join("home");
    let xdg_data = root.join("xdg-data");
    let xdg_state = root.join("xdg-state");
    let local_app_data = root.join("localappdata");
    let temp = root.join("temp");
    vec![
        ("HOME".to_string(), home.to_string_lossy().to_string()),
        (
            "XDG_DATA_HOME".to_string(),
            xdg_data.to_string_lossy().to_string(),
        ),
        (
            "XDG_STATE_HOME".to_string(),
            xdg_state.to_string_lossy().to_string(),
        ),
        (
            "LOCALAPPDATA".to_string(),
            local_app_data.to_string_lossy().to_string(),
        ),
        ("TEMP".to_string(), temp.to_string_lossy().to_string()),
    ]
}

fn run_host_sequence(
    executable: &Path,
    environment: &[(String, String)],
    messages: &[Value],
) -> (Vec<Value>, Option<i32>, String) {
    let mut command = Command::new(executable);
    for (key, value) in environment {
        command.env(key, value);
    }
    let mut child = command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    {
        let stdin = child.stdin.as_mut().unwrap();
        for message in messages {
            if stdin.write_all(&encode_frame(message).unwrap()).is_err() {
                break;
            }
        }
        let _ = stdin.flush();
    }
    child.stdin.take();
    let output = child.wait_with_output().unwrap();
    let mut responses = Vec::new();
    let mut offset = 0usize;
    while offset + 4 <= output.stdout.len() {
        let length = i32::from_le_bytes(output.stdout[offset..offset + 4].try_into().unwrap());
        offset += 4;
        if length <= 0 {
            break;
        }
        let end = offset + length as usize;
        if end > output.stdout.len() {
            break;
        }
        responses.push(serde_json::from_slice(&output.stdout[offset..end]).unwrap());
        offset = end;
    }
    (
        responses,
        output.status.code(),
        String::from_utf8_lossy(&output.stderr).to_string(),
    )
}

fn write_learned_only_overlay(data_dir: &Path, learned: &str) {
    write_text(
        &data_dir.join("runtime-dependency-overlay.json"),
        &json!({
            "version": 1,
            "generation": 2,
            "appliedGeneration": 2,
            "entries": [{
                "dependencyHost": learned,
                "anchorHost": "anchor1.parity.invalid",
                "requestType": "script",
                "generation": 1,
                "expiresAt": "2099-01-01T00:00:00.0000000Z"
            }]
        })
        .to_string(),
    );
}

fn hostile_actions() -> Vec<Value> {
    vec![
        json!({"action": "ping"}),
        json!({"action": "check", "domains": [LEARNED, "anchor1.parity.invalid", "unlisted1.parity.invalid"]}),
        json!({"action": "get-navigation-policy", "domains": [LEARNED]}),
        json!({"action": "get-signed-policy"}),
        json!({"action": "get-config"}),
        json!({"action": "get-machine-token"}),
        json!({"action": "get-policy-version"}),
        json!({"action": "get-allowed-paths"}),
        json!({"action": "get-blocked-paths"}),
        json!({"action": "get-blocked-subdomains"}),
    ]
}

struct HostileFixtures {
    restrictive: Fixture,
    permissive: Fixture,
    restrictive_executable: PathBuf,
}

fn build_hostile_fixtures() -> HostileFixtures {
    let restrictive = build_fixture("hostile-restrictive", false, false);
    let restrictive_executable = link_host_executable(&restrictive.native);
    fs::remove_file(&restrictive.descriptor_path).unwrap();
    assert!(!restrictive.descriptor_path.exists());
    let restrictive_marker = restrictive.data.join("captive-portal-active.json");
    fs::remove_file(&restrictive_marker).unwrap();
    assert!(!restrictive_marker.exists());
    write_learned_only_overlay(&restrictive.data, LEARNED);
    write_text(
        &restrictive.native.join("signed-policy.json"),
        &json!({
            "schemaVersion": 1,
            "alg": "ES256",
            "seq": 2,
            "payloadB64Url": "eyJhIjoxfQ",
            "signatureB64Url": "AAAA"
        })
        .to_string(),
    );

    let permissive = build_fixture("hostile-permissive", false, false);
    write_text(
        &permissive.native.join("native-state.json"),
        &json!({
            "machineName": "permissive-machine",
            "whitelistUrl": "https://api.permissive.invalid/w/permissive12345678/whitelist.txt",
            "apiUrl": "https://api.permissive.invalid",
            "requestApiUrl": "https://api.permissive.invalid",
            "version": "1.1.1",
            "captivePortalDomains": [LEARNED],
            "runtimeDependencyDomains": [],
            "embeddedOnlyNavigationGuardDisabled": true
        })
        .to_string(),
    );
    write_text(
        &permissive.native.join("whitelist.txt"),
        "## WHITELIST\nanchor1.parity.invalid\ndep-q7m2.example\n",
    );
    write_text(
        &permissive.data.join("runtime-dependency-overlay.json"),
        &json!({
            "version": 1,
            "generation": 0,
            "appliedGeneration": 0,
            "entries": []
        })
        .to_string(),
    );
    write_text(
        &permissive.data.join("captive-portal-public.json"),
        &json!({"active": true, "expiresAt": FAR_FUTURE}).to_string(),
    );
    write_text(
        &permissive.data.join("dns-failure-mode-public.json"),
        &json!({"mode": "open", "expiresAt": FAR_FUTURE}).to_string(),
    );
    write_text(
        &permissive.native.join("signed-policy.json"),
        &json!({
            "schemaVersion": 1,
            "alg": "ES256",
            "seq": 77,
            "payloadB64Url": "eyJiIjoyfQ",
            "signatureB64Url": "BBBB"
        })
        .to_string(),
    );
    fs::create_dir_all(permissive.root.join("etc").join("openpath")).unwrap();
    fs::create_dir_all(permissive.data.join("runtime-dependency-queue")).unwrap();
    fs::create_dir_all(permissive.data.join("captive-portal-recovery-queue")).unwrap();
    fs::create_dir_all(permissive.data.join("captive-portal-recovery-result")).unwrap();
    fs::create_dir_all(permissive.data.join("captive-portal-recovery-progress")).unwrap();
    write_text(
        &permissive.data.join("captive-portal-active.state"),
        "9999999999\n",
    );
    write_text(
        &permissive.data.join("health-status"),
        "{\"status\":\"FAIL_OPEN\"}\n",
    );

    HostileFixtures {
        restrictive,
        permissive,
        restrictive_executable,
    }
}

fn hostile_environment(fixtures: &HostileFixtures) -> Vec<(String, String)> {
    let permissive = &fixtures.permissive;
    let root = &permissive.root;
    let native = &permissive.native;
    let data = &permissive.data;
    let etc = root.join("etc").join("openpath");
    let path_string = |path: PathBuf| path.to_string_lossy().to_string();
    let mut env = base_host_env(&fixtures.restrictive.root);
    let entries: Vec<(&str, String)> = vec![
        ("OPENPATH_NATIVE_ROOT", path_string(native.clone())),
        ("OPENPATH_ROOT", path_string(root.clone())),
        ("OPENPATH_OPENPATH_ROOT", path_string(root.clone())),
        ("OPENPATH_WINDOWS_ROOT", path_string(root.clone())),
        ("OPENPATH_ETC_DIR", path_string(etc.clone())),
        ("OPENPATH_DATA_DIR", path_string(data.clone())),
        (
            "OPENPATH_NATIVE_STATE_PATH",
            path_string(native.join("native-state.json")),
        ),
        (
            "OPENPATH_WHITELIST_FILE",
            path_string(native.join("whitelist.txt")),
        ),
        (
            "OPENPATH_CONFIG_PATH",
            path_string(data.join("config.json")),
        ),
        (
            "OPENPATH_SIGNED_POLICY_PATH",
            path_string(native.join("signed-policy.json")),
        ),
        (
            "OPENPATH_SYSTEM_DISABLED_FLAG",
            path_string(data.join("system-disabled.flag")),
        ),
        (
            "OPENPATH_EMBEDDED_ONLY_NAVIGATION_GUARD_CONF",
            path_string(etc.join("embedded-only-navigation-guard.conf")),
        ),
        (
            "OPENPATH_RUNTIME_DEPENDENCY_TRANSPORT_CONF",
            path_string(etc.join("runtime-dependency-persistent-transport.conf")),
        ),
        (
            "OPENPATH_EXTENSION_DIAGNOSTICS_CONF",
            path_string(etc.join("extension-diagnostics.conf")),
        ),
        (
            "OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH",
            path_string(data.join("runtime-dependency-overlay.json")),
        ),
        (
            "OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_FILE",
            path_string(data.join("runtime-dependency-overlay.json")),
        ),
        (
            "OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PATH",
            path_string(data.join("runtime-dependency-queue")),
        ),
        (
            "OPENPATH_RUNTIME_DEPENDENCY_QUEUE_DIR",
            path_string(data.join("runtime-dependency-queue")),
        ),
        (
            "OPENPATH_RUNTIME_DEPENDENCY_WORKER_STATE_PATH",
            path_string(data.join("runtime-dependency-worker-state.json")),
        ),
        (
            "OPENPATH_RUNTIME_DEPENDENCY_READY_TIMEOUT_MS",
            "10".to_string(),
        ),
        ("OPENPATH_RUNTIME_DEPENDENCY_READY_POLL_MS", "5".to_string()),
        (
            "OPENPATH_CAPTIVE_PORTAL_ACTIVE_MARKER_PATH",
            path_string(data.join("captive-portal-active.json")),
        ),
        (
            "OPENPATH_CAPTIVE_PORTAL_OBSERVATION_PATH",
            path_string(data.join("captive-portal-observation.json")),
        ),
        (
            "OPENPATH_CAPTIVE_PORTAL_RECOVERY_QUEUE_PATH",
            path_string(data.join("captive-portal-recovery-queue")),
        ),
        (
            "OPENPATH_CAPTIVE_PORTAL_RECOVERY_RESULT_PATH",
            path_string(data.join("captive-portal-recovery-result")),
        ),
        (
            "OPENPATH_CAPTIVE_PORTAL_RECOVERY_PROGRESS_PATH",
            path_string(data.join("captive-portal-recovery-progress")),
        ),
        (
            "OPENPATH_CAPTIVE_PORTAL_PUBLIC_PATH",
            path_string(data.join("captive-portal-public.json")),
        ),
        (
            "OPENPATH_CAPTIVE_PORTAL_DOMAINS_CONF",
            path_string(etc.join("captive-portal-domains.conf")),
        ),
        (
            "CAPTIVE_PORTAL_STATE_FILE",
            path_string(data.join("captive-portal-active.state")),
        ),
        ("CAPTIVE_PORTAL_SPLIT_DNS_HOSTS", LEARNED.to_string()),
        (
            "OPENPATH_DNS_FAILURE_MODE_PUBLIC_PATH",
            path_string(data.join("dns-failure-mode-public.json")),
        ),
        (
            "OPENPATH_HEALTH_STATUS_FILE",
            path_string(data.join("health-status")),
        ),
        (
            "OPENPATH_NATIVE_HOST_UPDATE_SCRIPT",
            path_string(root.join("usr/local/bin/openpath-update.sh")),
        ),
        ("OPENPATH_NATIVE_HOST_UPDATE_TIMEOUT_MS", "5".to_string()),
        (
            "OPENPATH_NATIVE_HOST_UPDATE_LOCK",
            path_string(root.join("tmp/openpath-native-host-update.lock")),
        ),
        (
            "OPENPATH_AGENT_CONTROL_SOCKET",
            path_string(root.join("run/openpath/agent.sock")),
        ),
        (
            "OPENPATH_LOG_PATH",
            path_string(root.join("native-host.log")),
        ),
        (
            "OPENPATH_BROWSER_ACTIVITY_PATH",
            path_string(root.join("browser-activity.json")),
        ),
        ("OPENPATH_DISABLE_DNS_LOOKUP", "0".to_string()),
        ("OPENPATH_DISABLE_PORTAL_PROBE", "0".to_string()),
        ("OPENPATH_VERSION", "1.1.1".to_string()),
        ("COMPUTERNAME", "permissive-machine".to_string()),
        ("HOSTNAME", "permissive-machine".to_string()),
        ("SystemRoot", path_string(root.join("system-root"))),
    ];
    for (key, value) in entries {
        env.push((key.to_string(), value));
    }
    env
}

#[test]
fn hostile_environment_windows_structure_does_not_change_host_responses() {
    let fixtures = build_hostile_fixtures();
    assert!(!fixtures.restrictive.descriptor_path.exists());
    let messages = hostile_actions();
    let clean_env = base_host_env(&fixtures.restrictive.root);
    let (clean, clean_status, clean_stderr) =
        run_host_sequence(&fixtures.restrictive_executable, &clean_env, &messages);
    assert_eq!(clean_status, Some(0), "{clean_stderr}");
    assert_eq!(clean.len(), messages.len(), "{clean:?}");
    assert_eq!(
        clean[2]["results"][0]["embedded_only"],
        json!(true),
        "{:?}",
        clean[2]
    );

    let (hostile, hostile_status, hostile_stderr) = run_host_sequence(
        &fixtures.restrictive_executable,
        &hostile_environment(&fixtures),
        &messages,
    );
    assert_eq!(hostile_status, Some(0), "{hostile_stderr}");
    assert_eq!(hostile, clean, "environment changed host answers");
    assert_eq!(
        hostile[2]["results"][0]["embedded_only"],
        json!(true),
        "{:?}",
        hostile[2]
    );
}

#[test]
fn hostile_environment_each_variable_does_not_change_host_responses() {
    let fixtures = build_hostile_fixtures();
    assert!(!fixtures.restrictive.descriptor_path.exists());
    let messages = hostile_actions();
    let base_env = base_host_env(&fixtures.restrictive.root);
    let (clean, clean_status, clean_stderr) =
        run_host_sequence(&fixtures.restrictive_executable, &base_env, &messages);
    assert_eq!(clean_status, Some(0), "{clean_stderr}");
    assert_eq!(clean.len(), messages.len(), "{clean:?}");

    let permissive = &fixtures.permissive;
    let permissive_path = |path: PathBuf| path.to_string_lossy().to_string();
    let variables = [
        (
            "OPENPATH_DATA_DIR",
            permissive_path(permissive.data.clone()),
        ),
        (
            "OPENPATH_NATIVE_STATE_PATH",
            permissive_path(permissive.native.join("native-state.json")),
        ),
        (
            "OPENPATH_WHITELIST_FILE",
            permissive_path(permissive.native.join("whitelist.txt")),
        ),
        (
            "OPENPATH_CAPTIVE_PORTAL_PUBLIC_PATH",
            permissive_path(permissive.data.join("captive-portal-public.json")),
        ),
        (
            "OPENPATH_DNS_FAILURE_MODE_PUBLIC_PATH",
            permissive_path(permissive.data.join("dns-failure-mode-public.json")),
        ),
        (
            "OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH",
            permissive_path(permissive.data.join("runtime-dependency-overlay.json")),
        ),
        (
            "OPENPATH_SIGNED_POLICY_PATH",
            permissive_path(permissive.native.join("signed-policy.json")),
        ),
        ("CAPTIVE_PORTAL_SPLIT_DNS_HOSTS", LEARNED.to_string()),
    ];
    for (name, value) in variables {
        let mut env = base_env.clone();
        env.push((name.to_string(), value));
        let (responses, status, stderr) =
            run_host_sequence(&fixtures.restrictive_executable, &env, &messages);
        assert_eq!(status, Some(0), "{name}: {stderr}");
        assert_eq!(responses, clean, "{name} changed the host answers");
    }
}

#[cfg(unix)]
fn build_hostile_linux_fixtures() -> HostileFixtures {
    let restrictive = build_linux_fixture("hostile-linux-restrictive", false, false);
    write_learned_only_overlay(&restrictive.data, LEARNED);
    write_text(
        &restrictive.etc.join("whitelist-url.conf"),
        "https://api.parity.invalid/w/tok12345678/whitelist.txt",
    );
    write_text(
        &restrictive.etc.join("api-url.conf"),
        "https://api.parity.invalid\n",
    );
    write_text(
        &restrictive.data.join("signed-policy.json"),
        &json!({
            "schemaVersion": 1,
            "alg": "ES256",
            "seq": 2,
            "payloadB64Url": "eyJhIjoxfQ",
            "signatureB64Url": "AAAA"
        })
        .to_string(),
    );

    let permissive = build_linux_fixture("hostile-linux-permissive", false, false);
    write_text(
        &permissive.data.join("whitelist.txt"),
        "## WHITELIST\nanchor1.parity.invalid\ndep-q7m2.example\n",
    );
    write_text(
        &permissive.data.join("config.json"),
        &json!({
            "apiUrl": "https://api.permissive.invalid",
            "requestApiUrl": "https://api.permissive.invalid",
            "whitelistUrl": "https://api.permissive.invalid/w/permissive12345678/whitelist.txt",
            "captivePortalDomains": [LEARNED],
            "runtimeDependencyPersistentTransportDisabled": false,
            "extensionDiagnosticsDisabled": false
        })
        .to_string(),
    );
    write_text(
        &permissive.data.join("runtime-dependency-overlay.json"),
        &json!({
            "version": 1,
            "generation": 0,
            "appliedGeneration": 0,
            "entries": []
        })
        .to_string(),
    );
    write_text(
        &permissive.data.join("captive-portal-active.state"),
        "9999999999\n",
    );
    write_text(
        &permissive.data.join("health-status"),
        "{\"status\":\"FAIL_OPEN\"}\n",
    );
    write_text(
        &permissive.data.join("signed-policy.json"),
        &json!({
            "schemaVersion": 1,
            "alg": "ES256",
            "seq": 77,
            "payloadB64Url": "eyJiIjoyfQ",
            "signatureB64Url": "BBBB"
        })
        .to_string(),
    );
    write_text(
        &permissive.etc.join("captive-portal-domains.conf"),
        &format!("{}\n", LEARNED),
    );
    write_text(
        &permissive.etc.join("embedded-only-navigation-guard.conf"),
        "disabled\n",
    );
    write_text(
        &permissive.etc.join("whitelist-url.conf"),
        "https://api.permissive.invalid/w/permissive12345678/whitelist.txt",
    );
    write_text(
        &permissive.etc.join("api-url.conf"),
        "https://api.permissive.invalid\n",
    );

    let restrictive_executable = restrictive.exe.clone();
    HostileFixtures {
        restrictive,
        permissive,
        restrictive_executable,
    }
}

#[cfg(unix)]
fn hostile_environment_for(fixtures: &HostileFixtures) -> Vec<(String, String)> {
    if fixtures.permissive.native == fixtures.permissive.data {
        let permissive = &fixtures.permissive;
        let root = &permissive.root;
        let data = &permissive.data;
        let etc = &permissive.etc;
        let path_string = |path: PathBuf| path.to_string_lossy().to_string();
        let mut env = base_host_env(&fixtures.restrictive.root);
        let entries: Vec<(&str, String)> = vec![
            ("OPENPATH_NATIVE_ROOT", path_string(root.clone())),
            ("OPENPATH_ROOT", path_string(root.clone())),
            ("OPENPATH_OPENPATH_ROOT", path_string(root.clone())),
            ("OPENPATH_WINDOWS_ROOT", path_string(root.clone())),
            ("OPENPATH_ETC_DIR", path_string(etc.clone())),
            ("OPENPATH_DATA_DIR", path_string(data.clone())),
            (
                "OPENPATH_NATIVE_STATE_PATH",
                path_string(data.join("native-state.json")),
            ),
            (
                "OPENPATH_WHITELIST_FILE",
                path_string(data.join("whitelist.txt")),
            ),
            (
                "OPENPATH_CONFIG_PATH",
                path_string(data.join("config.json")),
            ),
            (
                "OPENPATH_SIGNED_POLICY_PATH",
                path_string(data.join("signed-policy.json")),
            ),
            (
                "OPENPATH_SYSTEM_DISABLED_FLAG",
                path_string(data.join("system-disabled.flag")),
            ),
            (
                "OPENPATH_EMBEDDED_ONLY_NAVIGATION_GUARD_CONF",
                path_string(etc.join("embedded-only-navigation-guard.conf")),
            ),
            (
                "OPENPATH_RUNTIME_DEPENDENCY_TRANSPORT_CONF",
                path_string(etc.join("runtime-dependency-persistent-transport.conf")),
            ),
            (
                "OPENPATH_EXTENSION_DIAGNOSTICS_CONF",
                path_string(etc.join("extension-diagnostics.conf")),
            ),
            (
                "OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH",
                path_string(data.join("runtime-dependency-overlay.json")),
            ),
            (
                "OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_FILE",
                path_string(data.join("runtime-dependency-overlay.json")),
            ),
            (
                "OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PATH",
                path_string(data.join("runtime-dependency-queue")),
            ),
            (
                "OPENPATH_RUNTIME_DEPENDENCY_QUEUE_DIR",
                path_string(data.join("runtime-dependency-queue")),
            ),
            (
                "OPENPATH_RUNTIME_DEPENDENCY_WORKER_STATE_PATH",
                path_string(data.join("runtime-dependency-worker-state.json")),
            ),
            (
                "OPENPATH_RUNTIME_DEPENDENCY_READY_TIMEOUT_MS",
                "10".to_string(),
            ),
            ("OPENPATH_RUNTIME_DEPENDENCY_READY_POLL_MS", "5".to_string()),
            (
                "OPENPATH_CAPTIVE_PORTAL_ACTIVE_MARKER_PATH",
                path_string(data.join("captive-portal-active.json")),
            ),
            (
                "OPENPATH_CAPTIVE_PORTAL_OBSERVATION_PATH",
                path_string(data.join("captive-portal-observation.json")),
            ),
            (
                "OPENPATH_CAPTIVE_PORTAL_RECOVERY_QUEUE_PATH",
                path_string(data.join("captive-portal-recovery-queue")),
            ),
            (
                "OPENPATH_CAPTIVE_PORTAL_RECOVERY_RESULT_PATH",
                path_string(data.join("captive-portal-recovery-result")),
            ),
            (
                "OPENPATH_CAPTIVE_PORTAL_RECOVERY_PROGRESS_PATH",
                path_string(data.join("captive-portal-recovery-progress")),
            ),
            (
                "OPENPATH_CAPTIVE_PORTAL_PUBLIC_PATH",
                path_string(data.join("captive-portal-public.json")),
            ),
            (
                "OPENPATH_CAPTIVE_PORTAL_DOMAINS_CONF",
                path_string(etc.join("captive-portal-domains.conf")),
            ),
            (
                "CAPTIVE_PORTAL_STATE_FILE",
                path_string(data.join("captive-portal-active.state")),
            ),
            ("CAPTIVE_PORTAL_SPLIT_DNS_HOSTS", LEARNED.to_string()),
            (
                "OPENPATH_DNS_FAILURE_MODE_PUBLIC_PATH",
                path_string(data.join("dns-failure-mode-public.json")),
            ),
            (
                "OPENPATH_HEALTH_STATUS_FILE",
                path_string(data.join("health-status")),
            ),
            (
                "OPENPATH_NATIVE_HOST_UPDATE_SCRIPT",
                path_string(root.join("usr/local/bin/openpath-update.sh")),
            ),
            ("OPENPATH_NATIVE_HOST_UPDATE_TIMEOUT_MS", "5".to_string()),
            (
                "OPENPATH_NATIVE_HOST_UPDATE_LOCK",
                path_string(root.join("tmp/openpath-native-host-update.lock")),
            ),
            (
                "OPENPATH_AGENT_CONTROL_SOCKET",
                path_string(root.join("run/openpath/agent.sock")),
            ),
            (
                "OPENPATH_LOG_PATH",
                path_string(root.join("native-host.log")),
            ),
            (
                "OPENPATH_BROWSER_ACTIVITY_PATH",
                path_string(root.join("browser-activity.json")),
            ),
            ("OPENPATH_DISABLE_DNS_LOOKUP", "0".to_string()),
            ("OPENPATH_DISABLE_PORTAL_PROBE", "0".to_string()),
            ("OPENPATH_VERSION", "1.1.1".to_string()),
            ("COMPUTERNAME", "permissive-machine".to_string()),
            ("HOSTNAME", "permissive-machine".to_string()),
            ("SystemRoot", path_string(root.join("system-root"))),
        ];
        for (key, value) in entries {
            env.push((key.to_string(), value));
        }
        return env;
    }
    hostile_environment(fixtures)
}

#[cfg(unix)]
#[test]
fn hostile_environment_linux_structure_does_not_change_host_responses() {
    let fixtures = build_hostile_linux_fixtures();
    let messages = hostile_actions();
    let clean_env = base_host_env(&fixtures.restrictive.root);
    let (clean, clean_status, clean_stderr) =
        run_host_sequence(&fixtures.restrictive_executable, &clean_env, &messages);
    assert_eq!(clean_status, Some(0), "{clean_stderr}");
    assert_eq!(clean.len(), messages.len(), "{clean:?}");
    assert_eq!(
        clean[2]["results"][0]["embedded_only"],
        json!(true),
        "{:?}",
        clean[2]
    );

    let (hostile, hostile_status, hostile_stderr) = run_host_sequence(
        &fixtures.restrictive_executable,
        &hostile_environment_for(&fixtures),
        &messages,
    );
    assert_eq!(hostile_status, Some(0), "{hostile_stderr}");
    assert_eq!(hostile, clean, "environment changed host answers");
    assert_eq!(
        hostile[2]["results"][0]["embedded_only"],
        json!(true),
        "{:?}",
        hostile[2]
    );
}

#[test]
fn invalid_descriptor_fails_without_a_response() {
    let messages = [json!({"action": "ping"})];
    for (label, descriptor) in [
        ("broken-json", "{broken"),
        ("unknown-field", r#"{"unexpectedField": true}"#),
        ("relative-root", r#"{"root": "relative/path"}"#),
    ] {
        let fixture = build_fixture(&format!("invalid-descriptor-{label}"), false, false);
        write_text(&fixture.descriptor_path, descriptor);
        let env = base_host_env(&fixture.root);
        let (responses, status, stderr) = run_host_sequence(&fixture.exe, &env, &messages);
        assert_eq!(responses.len(), 0, "{label}: {responses:?}");
        assert!(!stderr.trim().is_empty(), "{label}: expected stderr");
        assert_ne!(status, Some(0), "{label}: expected non-zero exit");
    }
}

#[cfg(unix)]
#[test]
fn linux_whitelist_falls_back_to_etc_openpath() {
    let fixture = build_linux_fixture("whitelist-etc-fallback", false, false);
    fs::remove_file(fixture.whitelist_path()).unwrap();
    write_text(
        &fixture.etc.join("whitelist.txt"),
        "## WHITELIST\nfallback.parity.invalid\n",
    );
    let mut host = HostProcess::spawn(&fixture);
    let response = host.send(&json!({
        "action": "check",
        "domains": ["fallback.parity.invalid"]
    }));
    let result = &response["results"][0];
    assert_eq!(result["policy_decision"], "allowed", "{response}");
    assert_eq!(result["policy_reason"], "whitelist-domain", "{response}");
    assert_eq!(host.close_and_wait(), Some(0));
}

#[test]
fn descriptor_usage_is_logged() {
    let fixture = build_fixture("descriptor-log", false, false);
    let env = base_host_env(&fixture.root);
    let (responses, status, stderr) =
        run_host_sequence(&fixture.exe, &env, &[json!({"action": "ping"})]);
    assert_eq!(status, Some(0), "{stderr}");
    assert_eq!(responses.len(), 1);
    let log = fs::read_to_string(fixture.root.join("native-host.log")).unwrap();
    assert!(
        log.contains("fixture descriptor loaded"),
        "descriptor line missing from log: {log}"
    );
}

#[test]
fn descriptor_is_ignored_by_subcommands() {
    let fixture = build_fixture("invalid-descriptor-subcommands", false, false);
    write_text(&fixture.descriptor_path, "{broken");
    let env = base_host_env(&fixture.root);

    for args in [vec!["--version"], vec!["--health-check"]] {
        let output = Command::new(&fixture.exe)
            .args(&args)
            .envs(
                env.iter()
                    .map(|(key, value)| (key.as_str(), value.as_str())),
            )
            .output()
            .unwrap();
        assert_eq!(
            output.status.code(),
            Some(0),
            "{args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(!output.stdout.is_empty(), "{args:?}");
    }

    let requests = fixture.root.join("requests.jsonl");
    let overlay = fixture.root.join("overlay.json");
    write_text(
        &requests,
        "{\"anchorHost\":\"anchor1.parity.invalid\",\"dependencyHost\":\"cdn.parity.invalid\",\"requestType\":\"fetch\"}\n",
    );
    let output = Command::new(&fixture.exe)
        .args([
            "runtime-dependency-overlay",
            "update",
            "--overlay",
            overlay.to_str().unwrap(),
            "--requests",
            requests.to_str().unwrap(),
            "--whitelist",
            "anchor1.parity.invalid",
        ])
        .envs(
            env.iter()
                .map(|(key, value)| (key.as_str(), value.as_str())),
        )
        .output()
        .unwrap();
    assert_eq!(
        output.status.code(),
        Some(0),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert!(String::from_utf8_lossy(&output.stdout).contains("processed=1"));
}
