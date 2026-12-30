use openpath_core::whitelist::{parse_whitelist_sections, WhitelistSections};
use serde::Deserialize;
use serde_json::Value;
use std::fs;
use std::path::{Component, Path, PathBuf};

/// Test-only fixture descriptor that may sit next to the executable.
///
/// This is safe because anyone who can write next to the installed executable
/// can already replace the executable itself.
pub const FIXTURE_DESCRIPTOR_NAME: &str = "openpath-native-host.fixture.json";

#[derive(Debug, Clone, Default, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct FixtureDescriptor {
    pub root: Option<PathBuf>,
    pub dns_lookup: Option<bool>,
    pub portal_probe: Option<bool>,
    pub update_timeout_ms: Option<u64>,
    pub ready_timeout_ms: Option<u64>,
    pub ready_poll_ms: Option<u64>,
    pub log_path: Option<PathBuf>,
    pub activity_path: Option<PathBuf>,
}

impl FixtureDescriptor {
    pub fn parse(text: &str) -> Result<Self, String> {
        let descriptor: Self = serde_json::from_str(text)
            .map_err(|error| format!("invalid fixture descriptor: {}", error))?;
        if let Some(root) = &descriptor.root {
            if !root.is_absolute() {
                return Err(format!(
                    "fixture descriptor root must be absolute: {}",
                    root.display()
                ));
            }
        }
        Ok(descriptor)
    }
}

/// User-scoped folders allowed only for placing the log and activity heartbeat.
#[derive(Debug, Clone, Default)]
pub struct UserDirs {
    pub local_app_data: Option<PathBuf>,
    pub temp: Option<PathBuf>,
    pub xdg_data_home: Option<PathBuf>,
    pub xdg_state_home: Option<PathBuf>,
    pub home: Option<PathBuf>,
}

impl UserDirs {
    fn from_lookup(lookup: impl Fn(&str) -> Option<String>) -> Self {
        let absolute = |name: &str| {
            lookup(name)
                .map(|value| value.trim().to_string())
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .filter(|path| path.is_absolute())
        };
        Self {
            local_app_data: absolute("LOCALAPPDATA"),
            temp: absolute("TEMP"),
            xdg_data_home: absolute("XDG_DATA_HOME"),
            xdg_state_home: absolute("XDG_STATE_HOME"),
            home: absolute("HOME"),
        }
    }

    #[allow(clippy::disallowed_methods)] // Justified: the only variables allowed, and only for the log/activity folder.
    pub fn read() -> Self {
        Self::from_lookup(|name| std::env::var(name).ok())
    }
}

fn load_fixture_descriptor(exe_dir: &Path) -> Result<Option<(PathBuf, FixtureDescriptor)>, String> {
    let path = exe_dir.join(FIXTURE_DESCRIPTOR_NAME);
    let text = match fs::read_to_string(&path) {
        Ok(text) => text,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => {
            return Err(format!(
                "cannot read fixture descriptor {}: {}",
                path.display(),
                error
            ))
        }
    };
    let descriptor = FixtureDescriptor::parse(&text)
        .map_err(|error| format!("{}: {}", path.display(), error))?;
    Ok(Some((path, descriptor)))
}

fn fixed_linux_path(is_windows: bool, root: Option<&Path>, relative: &[&str]) -> Option<PathBuf> {
    if let Some(root) = root {
        let mut path = root.to_path_buf();
        for part in relative {
            path.push(part);
        }
        return Some(path);
    }
    if is_windows {
        return None;
    }
    let mut path = PathBuf::from("/");
    for part in relative {
        path.push(part);
    }
    Some(path)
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
    pub transport_conf: Option<PathBuf>,
    pub diagnostics_conf: Option<PathBuf>,
    pub navigation_guard_conf: Option<PathBuf>,
    pub captive_public_path: PathBuf,
    pub captive_state_path: PathBuf,
    pub portal_domains_conf: Option<PathBuf>,
    pub failure_mode_public_path: PathBuf,
    pub health_status_path: PathBuf,
    pub update_script: Option<PathBuf>,
    pub update_timeout_ms: u64,
    pub ready_timeout_ms: Option<u64>,
    pub ready_poll_ms: u64,
    pub update_lock_path: Option<PathBuf>,
    pub control_endpoint: Option<PathBuf>,
    pub etc_dir: Option<PathBuf>,
    pub data_dir: PathBuf,
    pub dns_lookup: bool,
    pub portal_probe: bool,
    pub fixture_descriptor_path: Option<PathBuf>,
}

impl HostPaths {
    pub fn from_sources(
        exe_dir: &Path,
        descriptor: Option<&FixtureDescriptor>,
        user_dirs: &UserDirs,
        is_windows: bool,
    ) -> Self {
        let native_root = exe_dir.to_path_buf();
        let fixture_markers = native_root.join("native-state.json").is_file()
            || native_root.join("whitelist.txt").is_file();
        let windows_layout = is_windows || fixture_markers;
        let openpath_root = if is_browser_extension_native_dir(&native_root) {
            parent_three(&native_root)
        } else {
            native_root.clone()
        };
        let descriptor_root = descriptor.and_then(|descriptor| descriptor.root.as_deref());

        let etc_dir = fixed_linux_path(is_windows, descriptor_root, &["etc", "openpath"]);
        let data_dir = if windows_layout {
            openpath_root.join("data")
        } else {
            match fixed_linux_path(is_windows, descriptor_root, &["var", "lib", "openpath"]) {
                Some(path) => path,
                None => openpath_root.join("data"),
            }
        };

        let state_path = if windows_layout {
            native_root.join("native-state.json")
        } else {
            data_dir.join("native-state.json")
        };

        let whitelist_path = if windows_layout {
            native_root.join("whitelist.txt")
        } else {
            let var_whitelist = data_dir.join("whitelist.txt");
            if var_whitelist.is_file() {
                var_whitelist
            } else {
                let etc_whitelist = etc_dir.as_ref().map(|dir| dir.join("whitelist.txt"));
                match etc_whitelist {
                    Some(path) if path.is_file() => path,
                    _ => var_whitelist,
                }
            }
        };

        let config_path = data_dir.join("config.json");
        let overlay_path = data_dir.join("runtime-dependency-overlay.json");
        let queue_dir = data_dir.join("runtime-dependency-queue");
        let worker_state_path = data_dir.join("runtime-dependency-worker-state.json");
        let captive_marker_path = data_dir.join("captive-portal-active.json");
        let captive_observation_path = data_dir.join("captive-portal-observation.json");
        let recovery_queue_dir = data_dir.join("captive-portal-recovery-queue");
        let recovery_result_dir = data_dir.join("captive-portal-recovery-result");
        let recovery_progress_dir = data_dir.join("captive-portal-recovery-progress");

        let default_log_path = if let Some(local_app_data) = &user_dirs.local_app_data {
            local_app_data.join("OpenPath").join("native-host.log")
        } else if is_windows {
            user_dirs
                .temp
                .clone()
                .unwrap_or_else(|| PathBuf::from(r"C:\Windows\Temp"))
                .join("OpenPath")
                .join("native-host.log")
        } else {
            let data_home = user_dirs.xdg_data_home.clone().or_else(|| {
                user_dirs
                    .home
                    .as_ref()
                    .map(|home| home.join(".local").join("share"))
            });
            match data_home {
                Some(base) => base.join("openpath").join("native-host.log"),
                None => PathBuf::from("/tmp/openpath-native-host.log"),
            }
        };
        let log_path = descriptor
            .and_then(|descriptor| descriptor.log_path.clone())
            .unwrap_or(default_log_path);

        let default_activity_path = if is_windows {
            log_path
                .parent()
                .map(|parent| parent.join("browser-activity.json"))
                .unwrap_or_else(|| native_root.join("browser-activity.json"))
        } else {
            let state_base = user_dirs.xdg_state_home.clone().or_else(|| {
                user_dirs
                    .home
                    .as_ref()
                    .map(|home| home.join(".local").join("state"))
            });
            match state_base {
                Some(base) => base.join("openpath").join("browser-activity.json"),
                None => PathBuf::from("/tmp/openpath-browser-activity.json"),
            }
        };
        let activity_path = descriptor
            .and_then(|descriptor| descriptor.activity_path.clone())
            .unwrap_or(default_activity_path);

        let signed_policy_path = if windows_layout {
            native_root.join("signed-policy.json")
        } else {
            data_dir.join("signed-policy.json")
        };
        let system_disabled_flag = data_dir.join("system-disabled.flag");
        let transport_conf = etc_dir
            .as_ref()
            .map(|dir| dir.join("runtime-dependency-persistent-transport.conf"));
        let diagnostics_conf = etc_dir
            .as_ref()
            .map(|dir| dir.join("extension-diagnostics.conf"));
        let navigation_guard_conf = etc_dir
            .as_ref()
            .map(|dir| dir.join("embedded-only-navigation-guard.conf"));
        let captive_public_path = data_dir.join("captive-portal-public.json");
        let captive_state_path = data_dir.join("captive-portal-active.state");
        let portal_domains_conf = etc_dir
            .as_ref()
            .map(|dir| dir.join("captive-portal-domains.conf"));
        let failure_mode_public_path = data_dir.join("dns-failure-mode-public.json");
        let health_status_path = data_dir.join("health-status");
        let update_script = fixed_linux_path(
            is_windows,
            descriptor_root,
            &["usr", "local", "bin", "openpath-update.sh"],
        );
        let update_timeout_ms = descriptor
            .and_then(|descriptor| descriptor.update_timeout_ms)
            .unwrap_or(45_000);
        let ready_timeout_ms = descriptor.and_then(|descriptor| descriptor.ready_timeout_ms);
        let ready_poll_ms = descriptor
            .and_then(|descriptor| descriptor.ready_poll_ms)
            .unwrap_or(100)
            .clamp(10, 1_000);
        let update_lock_path = fixed_linux_path(
            is_windows,
            descriptor_root,
            &["tmp", "openpath-native-host-update.lock"],
        );
        let control_endpoint = fixed_linux_path(
            is_windows,
            descriptor_root,
            &["run", "openpath", "agent.sock"],
        );
        let dns_lookup = descriptor
            .and_then(|descriptor| descriptor.dns_lookup)
            .unwrap_or(true);
        let portal_probe = descriptor
            .and_then(|descriptor| descriptor.portal_probe)
            .unwrap_or(true);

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
            ready_timeout_ms,
            ready_poll_ms,
            update_lock_path,
            control_endpoint,
            etc_dir,
            data_dir,
            dns_lookup,
            portal_probe,
            fixture_descriptor_path: None,
        }
    }

    pub fn discover() -> Result<Self, String> {
        let executable = std::env::current_exe()
            .map_err(|error| format!("cannot determine executable path: {}", error))?;
        let exe_dir = executable
            .parent()
            .filter(|parent| !parent.as_os_str().is_empty())
            .ok_or_else(|| {
                format!(
                    "executable has no parent directory: {}",
                    executable.display()
                )
            })?
            .to_path_buf();
        let fixture = load_fixture_descriptor(&exe_dir)?;
        let descriptor = fixture.as_ref().map(|(_, descriptor)| descriptor);
        let user_dirs = UserDirs::read();
        let mut paths = Self::from_sources(&exe_dir, descriptor, &user_dirs, cfg!(windows));
        paths.fixture_descriptor_path = fixture.map(|(path, _)| path);
        Ok(paths)
    }

    pub fn etc_file(&self, name: &str) -> Option<PathBuf> {
        self.etc_dir.as_ref().map(|dir| dir.join(name))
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
    ) || paths.transport_conf.as_deref().is_some_and(conf_switch_on)
}

pub fn extension_diagnostics_disabled(paths: &HostPaths) -> bool {
    config_switch_on(&paths.config_path, "extensionDiagnosticsDisabled")
        || paths
            .diagnostics_conf
            .as_deref()
            .is_some_and(conf_switch_on)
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
    let Some(path) = paths.etc_file(file_name) else {
        return String::new();
    };
    read_text_shared(&path).trim().to_string()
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

    #[test]
    fn descriptor_validates_root_and_unknown_fields() {
        assert!(FixtureDescriptor::parse("{broken").is_err());
        assert!(FixtureDescriptor::parse(r#"{"unknown": true}"#).is_err());
        assert!(FixtureDescriptor::parse(r#"{"root": "relative/path"}"#).is_err());
        let root = if cfg!(windows) {
            r"C:\fixture"
        } else {
            "/fixture"
        };
        let text = format!(
            r#"{{"root":{:?},"dnsLookup":false,"portalProbe":false,"readyTimeoutMs":40}}"#,
            root
        );
        let descriptor = FixtureDescriptor::parse(&text).unwrap();
        assert_eq!(descriptor.root, Some(PathBuf::from(root)));
        assert_eq!(descriptor.dns_lookup, Some(false));
        assert_eq!(descriptor.portal_probe, Some(false));
        assert_eq!(descriptor.ready_timeout_ms, Some(40));
    }

    #[test]
    fn user_dirs_discards_relative_values() {
        let absolute = if cfg!(windows) {
            r"C:\fixture\user"
        } else {
            "/fixture/user"
        };
        let relative = if cfg!(windows) {
            r"relative\user"
        } else {
            "relative/user"
        };
        let dirs = UserDirs::from_lookup(|name| match name {
            "LOCALAPPDATA" | "TEMP" | "HOME" => Some(relative.to_string()),
            "XDG_DATA_HOME" => Some(absolute.to_string()),
            "XDG_STATE_HOME" => Some("   ".to_string()),
            _ => None,
        });
        assert_eq!(dirs.local_app_data, None);
        assert_eq!(dirs.temp, None);
        assert_eq!(dirs.home, None);
        assert_eq!(dirs.xdg_state_home, None);
        assert_eq!(dirs.xdg_data_home, Some(PathBuf::from(absolute)));
    }

    #[cfg(not(windows))]
    #[test]
    fn default_system_paths_do_not_depend_on_the_environment() {
        let exe_dir = Path::new("/nonexistent-openpath-default-exe-dir");
        let paths = HostPaths::from_sources(exe_dir, None, &UserDirs::default(), false);
        assert!(!paths.windows_layout);
        assert_eq!(paths.etc_dir, Some(PathBuf::from("/etc/openpath")));
        assert_eq!(paths.data_dir, PathBuf::from("/var/lib/openpath"));
        assert_eq!(
            paths.state_path,
            PathBuf::from("/var/lib/openpath/native-state.json")
        );
        assert_eq!(
            paths.whitelist_path,
            PathBuf::from("/var/lib/openpath/whitelist.txt")
        );
        assert_eq!(
            paths.update_script,
            Some(PathBuf::from("/usr/local/bin/openpath-update.sh"))
        );
        assert_eq!(
            paths.update_lock_path,
            Some(PathBuf::from("/tmp/openpath-native-host-update.lock"))
        );
        assert_eq!(
            paths.control_endpoint,
            Some(PathBuf::from("/run/openpath/agent.sock"))
        );
        assert_eq!(
            paths.log_path,
            PathBuf::from("/tmp/openpath-native-host.log")
        );
        assert_eq!(
            paths.activity_path,
            PathBuf::from("/tmp/openpath-browser-activity.json")
        );
        assert!(paths.dns_lookup);
        assert!(paths.portal_probe);
        assert_eq!(paths.update_timeout_ms, 45_000);
        assert_eq!(paths.ready_timeout_ms, None);
        assert_eq!(paths.ready_poll_ms, 100);
        assert!(paths.fixture_descriptor_path.is_none());
    }

    #[cfg(not(windows))]
    #[test]
    fn windows_without_root_has_no_fixed_linux_paths() {
        let paths = HostPaths::from_sources(
            Path::new("/fixture/browser-extension/firefox/native"),
            None,
            &UserDirs::default(),
            true,
        );
        assert!(paths.windows_layout);
        for (name, path) in [
            ("etc_dir", paths.etc_dir.as_ref()),
            ("transport_conf", paths.transport_conf.as_ref()),
            ("diagnostics_conf", paths.diagnostics_conf.as_ref()),
            (
                "navigation_guard_conf",
                paths.navigation_guard_conf.as_ref(),
            ),
            ("portal_domains_conf", paths.portal_domains_conf.as_ref()),
            ("update_script", paths.update_script.as_ref()),
            ("update_lock_path", paths.update_lock_path.as_ref()),
            ("control_endpoint", paths.control_endpoint.as_ref()),
        ] {
            assert!(path.is_none(), "{name} should be None on Windows: {path:?}");
        }
        assert!(!persistent_transport_disabled(&paths));
        assert!(!extension_diagnostics_disabled(&paths));
        assert_eq!(read_etc_conf(&paths, "api-url.conf"), "");
        assert_eq!(paths.etc_file("api-url.conf"), None);
    }

    #[cfg(not(windows))]
    #[test]
    fn windows_with_root_resolves_absolute_fixed_paths() {
        let root = Path::new("/fixture/root");
        let descriptor = FixtureDescriptor {
            root: Some(root.to_path_buf()),
            log_path: Some(root.join("native-host.log")),
            activity_path: Some(root.join("browser-activity.json")),
            ..FixtureDescriptor::default()
        };
        let paths = HostPaths::from_sources(
            Path::new("/fixture/root/browser-extension/firefox/native"),
            Some(&descriptor),
            &UserDirs::default(),
            true,
        );
        assert!(paths.windows_layout);
        assert_eq!(paths.etc_dir, Some(root.join("etc/openpath")));
        assert_eq!(
            paths.transport_conf,
            Some(root.join("etc/openpath/runtime-dependency-persistent-transport.conf"))
        );
        assert_eq!(
            paths.diagnostics_conf,
            Some(root.join("etc/openpath/extension-diagnostics.conf"))
        );
        assert_eq!(
            paths.navigation_guard_conf,
            Some(root.join("etc/openpath/embedded-only-navigation-guard.conf"))
        );
        assert_eq!(
            paths.portal_domains_conf,
            Some(root.join("etc/openpath/captive-portal-domains.conf"))
        );
        assert_eq!(
            paths.update_script,
            Some(root.join("usr/local/bin/openpath-update.sh"))
        );
        assert_eq!(
            paths.update_lock_path,
            Some(root.join("tmp/openpath-native-host-update.lock"))
        );
        assert_eq!(
            paths.control_endpoint,
            Some(root.join("run/openpath/agent.sock"))
        );
        for path in [
            paths.etc_dir.as_ref(),
            paths.transport_conf.as_ref(),
            paths.diagnostics_conf.as_ref(),
            paths.navigation_guard_conf.as_ref(),
            paths.portal_domains_conf.as_ref(),
            paths.update_script.as_ref(),
            paths.update_lock_path.as_ref(),
            paths.control_endpoint.as_ref(),
        ] {
            let path = path.unwrap();
            assert!(path.is_absolute(), "expected absolute path: {path:?}");
        }
    }

    #[cfg(not(windows))]
    #[test]
    fn descriptor_root_prefixes_fixed_linux_paths() {
        let root = Path::new("/fixture/root");
        let descriptor = FixtureDescriptor {
            root: Some(root.to_path_buf()),
            dns_lookup: Some(false),
            portal_probe: Some(false),
            update_timeout_ms: Some(200),
            ready_timeout_ms: Some(40),
            ready_poll_ms: Some(10),
            log_path: Some(root.join("native-host.log")),
            activity_path: Some(root.join("browser-activity.json")),
        };
        let paths = HostPaths::from_sources(
            Path::new("/fixture/root/bin"),
            Some(&descriptor),
            &UserDirs::default(),
            false,
        );
        assert!(!paths.windows_layout);
        assert_eq!(paths.etc_dir, Some(root.join("etc/openpath")));
        assert_eq!(paths.data_dir, root.join("var/lib/openpath"));
        assert_eq!(
            paths.whitelist_path,
            root.join("var/lib/openpath/whitelist.txt")
        );
        assert_eq!(
            paths.update_script,
            Some(root.join("usr/local/bin/openpath-update.sh"))
        );
        assert_eq!(
            paths.update_lock_path,
            Some(root.join("tmp/openpath-native-host-update.lock"))
        );
        assert_eq!(
            paths.control_endpoint,
            Some(root.join("run/openpath/agent.sock"))
        );
        assert_eq!(paths.log_path, root.join("native-host.log"));
        assert_eq!(paths.activity_path, root.join("browser-activity.json"));
        assert!(!paths.dns_lookup);
        assert!(!paths.portal_probe);
        assert_eq!(paths.update_timeout_ms, 200);
        assert_eq!(paths.ready_timeout_ms, Some(40));
        assert_eq!(paths.ready_poll_ms, 10);
    }

    #[cfg(not(windows))]
    #[test]
    fn host_paths_are_never_relative() {
        fn assert_all_absolute(paths: &HostPaths) {
            let fields: [(&str, Option<&Path>); 31] = [
                ("native_root", Some(paths.native_root.as_path())),
                ("openpath_root", Some(paths.openpath_root.as_path())),
                ("state_path", Some(paths.state_path.as_path())),
                ("whitelist_path", Some(paths.whitelist_path.as_path())),
                ("config_path", Some(paths.config_path.as_path())),
                ("overlay_path", Some(paths.overlay_path.as_path())),
                ("queue_dir", Some(paths.queue_dir.as_path())),
                ("worker_state_path", Some(paths.worker_state_path.as_path())),
                (
                    "captive_marker_path",
                    Some(paths.captive_marker_path.as_path()),
                ),
                (
                    "captive_observation_path",
                    Some(paths.captive_observation_path.as_path()),
                ),
                (
                    "recovery_queue_dir",
                    Some(paths.recovery_queue_dir.as_path()),
                ),
                (
                    "recovery_result_dir",
                    Some(paths.recovery_result_dir.as_path()),
                ),
                (
                    "recovery_progress_dir",
                    Some(paths.recovery_progress_dir.as_path()),
                ),
                ("log_path", Some(paths.log_path.as_path())),
                ("activity_path", Some(paths.activity_path.as_path())),
                (
                    "signed_policy_path",
                    Some(paths.signed_policy_path.as_path()),
                ),
                (
                    "system_disabled_flag",
                    Some(paths.system_disabled_flag.as_path()),
                ),
                ("transport_conf", paths.transport_conf.as_deref()),
                ("diagnostics_conf", paths.diagnostics_conf.as_deref()),
                (
                    "navigation_guard_conf",
                    paths.navigation_guard_conf.as_deref(),
                ),
                (
                    "captive_public_path",
                    Some(paths.captive_public_path.as_path()),
                ),
                (
                    "captive_state_path",
                    Some(paths.captive_state_path.as_path()),
                ),
                ("portal_domains_conf", paths.portal_domains_conf.as_deref()),
                (
                    "failure_mode_public_path",
                    Some(paths.failure_mode_public_path.as_path()),
                ),
                (
                    "health_status_path",
                    Some(paths.health_status_path.as_path()),
                ),
                ("update_script", paths.update_script.as_deref()),
                ("update_lock_path", paths.update_lock_path.as_deref()),
                ("control_endpoint", paths.control_endpoint.as_deref()),
                ("etc_dir", paths.etc_dir.as_deref()),
                ("data_dir", Some(paths.data_dir.as_path())),
                (
                    "fixture_descriptor_path",
                    paths.fixture_descriptor_path.as_deref(),
                ),
            ];
            for (name, path) in fields {
                if let Some(path) = path {
                    assert!(path.is_absolute(), "{name} is relative: {}", path.display());
                }
            }
        }

        let linux_defaults = HostPaths::from_sources(
            Path::new("/opt/openpath-native-host"),
            None,
            &UserDirs::default(),
            false,
        );
        assert_all_absolute(&linux_defaults);

        let root = Path::new("/fixture/root");
        let windows_rooted_descriptor = FixtureDescriptor {
            root: Some(root.to_path_buf()),
            log_path: Some(root.join("native-host.log")),
            activity_path: Some(root.join("browser-activity.json")),
            ..FixtureDescriptor::default()
        };
        let windows_rooted = HostPaths::from_sources(
            Path::new("/fixture/root/browser-extension/firefox/native"),
            Some(&windows_rooted_descriptor),
            &UserDirs::default(),
            true,
        );
        assert_all_absolute(&windows_rooted);

        let windows_user_dirs = UserDirs {
            local_app_data: Some(PathBuf::from("/fixture/localappdata")),
            temp: Some(PathBuf::from("/fixture/temp")),
            ..UserDirs::default()
        };
        let windows_no_root = HostPaths::from_sources(
            Path::new("/fixture/OpenPath/browser-extension/firefox/native"),
            None,
            &windows_user_dirs,
            true,
        );
        assert_all_absolute(&windows_no_root);
    }
}
