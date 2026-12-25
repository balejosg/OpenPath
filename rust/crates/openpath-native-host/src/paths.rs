use openpath_core::whitelist::{parse_whitelist_sections, WhitelistSections};
use serde_json::Value;
use std::fs;
use std::path::{Component, Path, PathBuf};

fn env_nonempty(name: &str) -> Option<String> {
    std::env::var(name)
        .ok()
        .map(|value| value.trim().to_string())
        .filter(|value| !value.is_empty())
}

fn env_path(name: &str) -> Option<PathBuf> {
    env_nonempty(name).map(PathBuf::from)
}

fn first_env_path(names: &[&str]) -> Option<PathBuf> {
    for name in names {
        if let Some(path) = env_path(name) {
            return Some(path);
        }
    }
    None
}

fn exe_dir() -> PathBuf {
    std::env::current_exe()
        .ok()
        .and_then(|path| path.parent().map(Path::to_path_buf))
        .or_else(|| std::env::current_dir().ok())
        .unwrap_or_else(|| PathBuf::from("."))
}

fn is_browser_extension_native_dir(path: &Path) -> bool {
    let components: Vec<String> = path
        .components()
        .filter_map(|component| match component {
            Component::Normal(value) => Some(value.to_string_lossy().to_string()),
            _ => None,
        })
        .collect();
    let length = components.len();
    if length < 3 {
        return false;
    }
    components[length - 3].eq_ignore_ascii_case("browser-extension")
        && components[length - 2].eq_ignore_ascii_case("firefox")
        && components[length - 1].eq_ignore_ascii_case("native")
}

fn parent_three(path: &Path) -> PathBuf {
    let mut result = path.to_path_buf();
    for _ in 0..3 {
        if let Some(parent) = result.parent() {
            result = parent.to_path_buf();
        }
    }
    result
}

/// Decodes agent-written files that may carry UTF-8 or UTF-16 BOMs.
pub fn decode_agent_text(bytes: &[u8]) -> String {
    if bytes.is_empty() {
        return String::new();
    }
    if bytes.len() >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE {
        let units: Vec<u16> = bytes[2..]
            .as_chunks::<2>()
            .0
            .iter()
            .map(|chunk| u16::from_le_bytes(*chunk))
            .collect();
        return String::from_utf16_lossy(&units);
    }
    if bytes.len() >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF {
        let units: Vec<u16> = bytes[2..]
            .as_chunks::<2>()
            .0
            .iter()
            .map(|chunk| u16::from_be_bytes(*chunk))
            .collect();
        return String::from_utf16_lossy(&units);
    }
    let offset = if bytes.len() >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF {
        3
    } else {
        0
    };
    let text = String::from_utf8_lossy(&bytes[offset..]).to_string();
    text.strip_prefix('\u{FEFF}').unwrap_or(&text).to_string()
}

pub fn read_bytes_shared(path: &Path) -> Option<Vec<u8>> {
    fs::read(path).ok()
}

pub fn read_text_shared(path: &Path) -> String {
    match fs::read(path) {
        Ok(bytes) => decode_agent_text(&bytes),
        Err(_) => String::new(),
    }
}

pub fn read_json_object(path: &Path) -> Option<serde_json::Map<String, Value>> {
    let text = read_text_shared(path);
    if text.trim().is_empty() {
        return None;
    }
    let value: Value = serde_json::from_str(&text).ok()?;
    value.as_object().cloned()
}

pub fn file_mtime_seconds(path: &Path) -> i64 {
    fs::metadata(path)
        .ok()
        .and_then(|metadata| metadata.modified().ok())
        .and_then(|modified| {
            modified
                .duration_since(std::time::UNIX_EPOCH)
                .ok()
                .map(|duration| duration.as_secs() as i64)
        })
        .unwrap_or(0)
}

pub fn file_modified_seconds(path: &Path) -> Option<i64> {
    let modified = fs::metadata(path).ok()?.modified().ok()?;
    let duration = modified.duration_since(std::time::UNIX_EPOCH).ok()?;
    Some(duration.as_secs() as i64)
}

#[derive(Debug, Clone)]
pub struct HostPaths {
    pub native_root: PathBuf,
    pub openpath_root: PathBuf,
    pub windows_layout: bool,
    pub state_path: PathBuf,
    pub whitelist_path: PathBuf,
    pub config_path: PathBuf,
    pub overlay_path: PathBuf,
    pub queue_dir: PathBuf,
    pub worker_state_path: PathBuf,
    pub captive_marker_path: PathBuf,
    pub captive_observation_path: PathBuf,
    pub recovery_queue_dir: PathBuf,
    pub recovery_result_dir: PathBuf,
    pub recovery_progress_dir: PathBuf,
    pub log_path: PathBuf,
    pub activity_path: PathBuf,
    pub signed_policy_path: PathBuf,
    pub system_disabled_flag: PathBuf,
    pub transport_conf: PathBuf,
    pub diagnostics_conf: PathBuf,
    pub navigation_guard_conf: PathBuf,
    pub captive_public_path: PathBuf,
    pub captive_state_path: PathBuf,
    pub portal_domains_conf: PathBuf,
    pub failure_mode_public_path: PathBuf,
    pub health_status_path: PathBuf,
    pub update_script: PathBuf,
    pub update_timeout_ms: u64,
    pub update_lock_path: PathBuf,
    pub control_endpoint: PathBuf,
    pub etc_dir: PathBuf,
    pub data_dir: PathBuf,
}

impl HostPaths {
    pub fn discover() -> Self {
        let native_root = env_path("OPENPATH_NATIVE_ROOT").unwrap_or_else(exe_dir);
        let fixture_markers = env_nonempty("OPENPATH_NATIVE_ROOT").is_some()
            || env_nonempty("OPENPATH_NATIVE_STATE_PATH").is_some()
            || native_root.join("native-state.json").is_file()
            || native_root.join("whitelist.txt").is_file();
        let windows_layout = cfg!(windows) || fixture_markers;
        let openpath_root = env_path("OPENPATH_ROOT")
            .or_else(|| env_path("OPENPATH_OPENPATH_ROOT"))
            .unwrap_or_else(|| {
                if is_browser_extension_native_dir(&native_root) {
                    parent_three(&native_root)
                } else {
                    native_root.clone()
                }
            });

        let etc_dir =
            env_path("OPENPATH_ETC_DIR").unwrap_or_else(|| PathBuf::from("/etc/openpath"));
        let default_data_dir = if windows_layout {
            openpath_root.join("data")
        } else {
            PathBuf::from("/var/lib/openpath")
        };
        let data_dir = env_path("OPENPATH_DATA_DIR").unwrap_or(default_data_dir);

        let state_path = env_path("OPENPATH_NATIVE_STATE_PATH")
            .or_else(|| {
                if windows_layout {
                    Some(native_root.join("native-state.json"))
                } else {
                    Some(data_dir.join("native-state.json"))
                }
            })
            .unwrap_or_else(|| data_dir.join("native-state.json"));

        let whitelist_path = env_path("OPENPATH_WHITELIST_FILE").unwrap_or_else(|| {
            if windows_layout {
                native_root.join("whitelist.txt")
            } else {
                let var_whitelist = data_dir.join("whitelist.txt");
                if var_whitelist.is_file() {
                    var_whitelist
                } else {
                    let etc_whitelist = etc_dir.join("whitelist.txt");
                    if etc_whitelist.is_file() {
                        etc_whitelist
                    } else {
                        var_whitelist
                    }
                }
            }
        });

        let config_path =
            env_path("OPENPATH_CONFIG_PATH").unwrap_or_else(|| data_dir.join("config.json"));
        let overlay_path = first_env_path(&[
            "OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH",
            "OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_FILE",
        ])
        .unwrap_or_else(|| data_dir.join("runtime-dependency-overlay.json"));
        let queue_dir = first_env_path(&[
            "OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PATH",
            "OPENPATH_RUNTIME_DEPENDENCY_QUEUE_DIR",
        ])
        .unwrap_or_else(|| data_dir.join("runtime-dependency-queue"));
        let worker_state_path = env_path("OPENPATH_RUNTIME_DEPENDENCY_WORKER_STATE_PATH")
            .unwrap_or_else(|| data_dir.join("runtime-dependency-worker-state.json"));
        let captive_marker_path = env_path("OPENPATH_CAPTIVE_PORTAL_ACTIVE_MARKER_PATH")
            .unwrap_or_else(|| data_dir.join("captive-portal-active.json"));
        let captive_observation_path = env_path("OPENPATH_CAPTIVE_PORTAL_OBSERVATION_PATH")
            .unwrap_or_else(|| data_dir.join("captive-portal-observation.json"));
        let recovery_queue_dir = env_path("OPENPATH_CAPTIVE_PORTAL_RECOVERY_QUEUE_PATH")
            .unwrap_or_else(|| data_dir.join("captive-portal-recovery-queue"));
        let recovery_result_dir = env_path("OPENPATH_CAPTIVE_PORTAL_RECOVERY_RESULT_PATH")
            .unwrap_or_else(|| data_dir.join("captive-portal-recovery-result"));
        let recovery_progress_dir = env_path("OPENPATH_CAPTIVE_PORTAL_RECOVERY_PROGRESS_PATH")
            .unwrap_or_else(|| data_dir.join("captive-portal-recovery-progress"));

        let log_path = env_path("OPENPATH_LOG_PATH").unwrap_or_else(|| {
            if let Some(local_app_data) = env_path("LOCALAPPDATA") {
                return local_app_data.join("OpenPath").join("native-host.log");
            }
            if cfg!(windows) {
                let base = env_path("TEMP").unwrap_or_else(std::env::temp_dir);
                return base.join("OpenPath").join("native-host.log");
            }
            let data_home = env_path("XDG_DATA_HOME")
                .or_else(|| env_path("HOME").map(|home| home.join(".local").join("share")));
            match data_home {
                Some(base) => base.join("openpath").join("native-host.log"),
                None => PathBuf::from("/tmp/openpath-native-host.log"),
            }
        });

        let activity_path =
            if let Some(override_path) = env_nonempty("OPENPATH_BROWSER_ACTIVITY_PATH") {
                PathBuf::from(override_path)
            } else if cfg!(windows) {
                log_path
                    .parent()
                    .map(|parent| parent.join("browser-activity.json"))
                    .unwrap_or_else(|| native_root.join("browser-activity.json"))
            } else {
                let state_base = env_path("XDG_STATE_HOME")
                    .or_else(|| env_path("HOME").map(|home| home.join(".local").join("state")));
                match state_base {
                    Some(base) => base.join("openpath").join("browser-activity.json"),
                    None => PathBuf::from("/tmp/openpath-browser-activity.json"),
                }
            };

        let signed_policy_path = env_path("OPENPATH_SIGNED_POLICY_PATH").unwrap_or_else(|| {
            if windows_layout {
                native_root.join("signed-policy.json")
            } else {
                data_dir.join("signed-policy.json")
            }
        });
        let system_disabled_flag = env_path("OPENPATH_SYSTEM_DISABLED_FLAG")
            .unwrap_or_else(|| data_dir.join("system-disabled.flag"));
        let transport_conf = env_path("OPENPATH_RUNTIME_DEPENDENCY_TRANSPORT_CONF")
            .unwrap_or_else(|| etc_dir.join("runtime-dependency-persistent-transport.conf"));
        let diagnostics_conf = env_path("OPENPATH_EXTENSION_DIAGNOSTICS_CONF")
            .unwrap_or_else(|| etc_dir.join("extension-diagnostics.conf"));
        let navigation_guard_conf = env_path("OPENPATH_EMBEDDED_ONLY_NAVIGATION_GUARD_CONF")
            .unwrap_or_else(|| etc_dir.join("embedded-only-navigation-guard.conf"));
        let captive_public_path = env_path("OPENPATH_CAPTIVE_PORTAL_PUBLIC_PATH")
            .unwrap_or_else(|| data_dir.join("captive-portal-public.json"));
        let captive_state_path = env_path("CAPTIVE_PORTAL_STATE_FILE")
            .unwrap_or_else(|| data_dir.join("captive-portal-active.state"));
        let portal_domains_conf = env_path("OPENPATH_CAPTIVE_PORTAL_DOMAINS_CONF")
            .unwrap_or_else(|| etc_dir.join("captive-portal-domains.conf"));
        let failure_mode_public_path = env_path("OPENPATH_DNS_FAILURE_MODE_PUBLIC_PATH")
            .unwrap_or_else(|| data_dir.join("dns-failure-mode-public.json"));
        let health_status_path = env_path("OPENPATH_HEALTH_STATUS_FILE")
            .unwrap_or_else(|| data_dir.join("health-status"));
        let update_script = env_path("OPENPATH_NATIVE_HOST_UPDATE_SCRIPT")
            .unwrap_or_else(|| PathBuf::from("/usr/local/bin/openpath-update.sh"));
        let update_timeout_ms = env_nonempty("OPENPATH_NATIVE_HOST_UPDATE_TIMEOUT_MS")
            .and_then(|value| value.parse::<u64>().ok())
            .unwrap_or(45_000);
        let update_lock_path = env_path("OPENPATH_NATIVE_HOST_UPDATE_LOCK")
            .unwrap_or_else(|| PathBuf::from("/tmp/openpath-native-host-update.lock"));
        let control_endpoint = env_path("OPENPATH_AGENT_CONTROL_SOCKET")
            .unwrap_or_else(|| PathBuf::from("/run/openpath/agent.sock"));

        Self {
            native_root,
            openpath_root,
            windows_layout,
            state_path,
            whitelist_path,
            config_path,
            overlay_path,
            queue_dir,
            worker_state_path,
            captive_marker_path,
            captive_observation_path,
            recovery_queue_dir,
            recovery_result_dir,
            recovery_progress_dir,
            log_path,
            activity_path,
            signed_policy_path,
            system_disabled_flag,
            transport_conf,
            diagnostics_conf,
            navigation_guard_conf,
            captive_public_path,
            captive_state_path,
            portal_domains_conf,
            failure_mode_public_path,
            health_status_path,
            update_script,
            update_timeout_ms,
            update_lock_path,
            control_endpoint,
            etc_dir,
            data_dir,
        }
    }

    pub fn etc_file(&self, name: &str) -> PathBuf {
        self.etc_dir.join(name)
    }
}

pub fn config_value(config_path: &Path, name: &str) -> Option<Value> {
    let object = read_json_object(config_path)?;
    object.get(name).cloned()
}

/// Mirrors `IsConfigSwitchOn` in the compiled Windows host.
pub fn config_switch_on(config_path: &Path, name: &str) -> bool {
    let Some(value) = config_value(config_path, name) else {
        return false;
    };
    let text = match value {
        Value::Bool(true) => "true".to_string(),
        Value::Bool(false) => "false".to_string(),
        Value::String(text) => text,
        Value::Number(number) => number.to_string(),
        _ => return false,
    };
    let normalized = text.trim().to_ascii_lowercase();
    matches!(
        normalized.as_str(),
        "1" | "true" | "yes" | "on" | "disabled"
    )
}

pub fn conf_switch_on(path: &Path) -> bool {
    let Ok(bytes) = fs::read(path) else {
        return false;
    };
    let text = decode_agent_text(&bytes).trim().to_ascii_lowercase();
    if text.is_empty() {
        return false;
    }
    let value = text
        .split_once('=')
        .map(|(_, rest)| rest.trim().to_string())
        .unwrap_or(text);
    matches!(value.as_str(), "1" | "true" | "yes" | "on" | "disabled")
}

pub fn persistent_transport_disabled(paths: &HostPaths) -> bool {
    config_switch_on(
        &paths.config_path,
        "runtimeDependencyPersistentTransportDisabled",
    ) || conf_switch_on(&paths.transport_conf)
}

pub fn extension_diagnostics_disabled(paths: &HostPaths) -> bool {
    config_switch_on(&paths.config_path, "extensionDiagnosticsDisabled")
        || conf_switch_on(&paths.diagnostics_conf)
}

pub fn read_whitelist_sections(path: &Path) -> Option<(WhitelistSections, Vec<u8>)> {
    let bytes = read_bytes_shared(path)?;
    let text = decode_agent_text(&bytes);
    let sections = parse_whitelist_sections(&text);
    Some((sections, bytes))
}

pub fn read_native_state(paths: &HostPaths) -> serde_json::Map<String, Value> {
    read_json_object(&paths.state_path).unwrap_or_default()
}

/// Reads a Linux configuration file (`api-url.conf`, `whitelist-url.conf`, ...).
pub fn read_etc_conf(paths: &HostPaths, file_name: &str) -> String {
    read_text_shared(&paths.etc_file(file_name))
        .trim()
        .to_string()
}

pub fn extract_machine_token(whitelist_url: &str) -> String {
    let Some(after) = whitelist_url.split_once("/w/").map(|(_, rest)| rest) else {
        return String::new();
    };
    let Some((token, _)) = after.split_once('/') else {
        return String::new();
    };
    token.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_boms() {
        assert_eq!(decode_agent_text(b"\xEF\xBB\xBFhello"), "hello");
        let utf16le = [0xFF, 0xFE, b'h', 0, b'i', 0];
        assert_eq!(decode_agent_text(&utf16le), "hi");
    }

    #[test]
    fn extracts_machine_tokens() {
        assert_eq!(
            extract_machine_token("https://api.example/w/tok12345678/whitelist.txt"),
            "tok12345678"
        );
        assert_eq!(extract_machine_token("https://api.example/no-token"), "");
    }

    #[test]
    fn detects_the_browser_extension_native_layout_only() {
        assert!(is_browser_extension_native_dir(Path::new(
            "/opt/OpenPath/browser-extension/firefox/native"
        )));
        assert!(is_browser_extension_native_dir(Path::new(
            "C:/OpenPath/browser-extension/firefox/native"
        )));
        assert!(!is_browser_extension_native_dir(Path::new(
            "C:/Temp/fixture"
        )));
        assert!(!is_browser_extension_native_dir(Path::new(
            "/tmp/openpath-fixture"
        )));
    }
}
