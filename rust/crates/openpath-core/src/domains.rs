//! Domain/host normalization, validation and the static protected-host catalogs.

use crate::contract_constants;
use crate::whitelist::WhitelistSections;

pub const CONTROL_PLANE_PROTECTED_HOSTS: &[&str] = &[
    "raw.githubusercontent.com",
    "github.com",
    "githubusercontent.com",
    "api.github.com",
    "release-assets.githubusercontent.com",
    "objects.githubusercontent.com",
    "sourceforge.net",
    "downloads.sourceforge.net",
];

pub const MICROSOFT_SYSTEM_DOMAINS: &[&str] = &[
    "windowsupdate.com",
    "windowsupdate.microsoft.com",
    "update.microsoft.com",
    "delivery.mp.microsoft.com",
    "do.dsp.mp.microsoft.com",
    "api.cdp.microsoft.com",
    "definitionupdates.microsoft.com",
    "download.microsoft.com",
    "download.windowsupdate.com",
    "go.microsoft.com",
    "adl.windows.com",
    "tsfe.trafficshaping.dsp.mp.microsoft.com",
    "wdcp.microsoft.com",
    "wdcpalt.microsoft.com",
    "wd.microsoft.com",
    "smartscreen-prod.microsoft.com",
    "crl.microsoft.com",
    "www.microsoft.com",
    "msftconnecttest.com",
    "www.msftconnecttest.com",
    "wns.windows.com",
    "displaycatalog.mp.microsoft.com",
    "storequality.microsoft.com",
    "dsx.mp.microsoft.com",
    "edge.microsoft.com",
    "config.edge.skype.com",
    "iecvlist.microsoft.com",
    "manage.microsoft.com",
    "dm.microsoft.com",
    "graph.microsoft.com",
    "login.microsoft.com",
    "login.live.com",
    "login.microsoftonline.com",
    "aadcdn.msauth.net",
    "aadcdn.msftauth.net",
    "azureedge.net",
    "blob.core.windows.net",
];

pub const FIREFOX_SYSTEM_DOMAINS: &[&str] = &[
    "aus5.mozilla.org",
    "firefox.settings.services.mozilla.com",
    "firefox-settings-attachments.cdn.mozilla.net",
    "content-signature-2.cdn.mozilla.net",
    "download.mozilla.org",
    "download.cdn.mozilla.net",
    "archive.mozilla.org",
    "ftp.mozilla.org",
    "safebrowsing.googleapis.com",
    "addons.mozilla.org",
    "versioncheck.addons.mozilla.org",
    "services.addons.mozilla.org",
    "ciscobinary.openh264.org",
    "redirector.gvt1.com",
    "clients2.googleusercontent.com",
];

pub const LINUX_OS_SYSTEM_DOMAINS: &[&str] = &[
    "ntp.ubuntu.com",
    "time.google.com",
    "pool.ntp.org",
    "security.ubuntu.com",
    "archive.ubuntu.com",
    "changelogs.ubuntu.com",
];

pub const WINDOWS_NTP_DOMAINS: &[&str] = &["time.windows.com", "time.google.com"];

/// Normalizes and validates a runtime-dependency host, matching
/// `Normalize-OpenPathRuntimeDependencyHost`.
pub fn normalize_runtime_dependency_host(value: &str) -> Option<String> {
    let normalized = value.trim().trim_matches('.').to_ascii_lowercase();
    if normalized.is_empty() || normalized.ends_with(".local") {
        return None;
    }
    if normalized.len() < 4 || normalized.len() > 253 {
        return None;
    }
    if !is_valid_dotted_host(&normalized) {
        return None;
    }
    Some(normalized)
}

/// Shared host format validator (every label must be non-empty, alphanumeric
/// or hyphen, and must not start/end with a hyphen). Requires at least 2 labels.
pub fn is_valid_dotted_host(value: &str) -> bool {
    let labels: Vec<&str> = value.split('.').collect();
    if labels.len() < 2 {
        return false;
    }
    for label in labels {
        if label.is_empty() || label.len() > 63 {
            return false;
        }
        let bytes = label.as_bytes();
        if !bytes
            .iter()
            .all(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit() || *byte == b'-')
        {
            return false;
        }
        if bytes[0] == b'-' || bytes[bytes.len() - 1] == b'-' {
            return false;
        }
    }
    true
}

/// Validates the domains accepted by the `check` action: trim, lowercase, remove
/// trailing dots, allow `[a-z0-9.-]+`, cap at `max`.
pub fn valid_check_domains(domains: &[serde_json::Value], max: usize) -> Vec<String> {
    let mut result = Vec::new();
    for value in domains {
        if result.len() >= max {
            break;
        }
        let Some(raw) = value.as_str() else {
            continue;
        };
        let normalized = raw.trim().trim_end_matches('.').to_ascii_lowercase();
        if normalized.is_empty() {
            continue;
        }
        if normalized.bytes().all(|byte| {
            byte.is_ascii_lowercase() || byte.is_ascii_digit() || byte == b'.' || byte == b'-'
        }) {
            result.push(normalized);
        }
    }
    result
}

/// True for localhost, *.localhost, 0.0.0.0 and 127.0.0.0/8 literals.
pub fn is_loopback_host(hostname: &str) -> bool {
    let normalized = hostname.trim().trim_end_matches('.').to_ascii_lowercase();
    if normalized.is_empty() {
        return false;
    }
    if normalized == "localhost" || normalized.ends_with(".localhost") {
        return true;
    }
    if normalized == "0.0.0.0" {
        return true;
    }
    let octets: Vec<&str> = normalized.split('.').collect();
    if octets.len() != 4 || octets[0] != "127" {
        return false;
    }
    octets.iter().all(|octet| {
        !octet.is_empty()
            && octet.len() <= 3
            && octet.bytes().all(|byte| byte.is_ascii_digit())
            && octet
                .parse::<u16>()
                .map(|value| value <= 255)
                .unwrap_or(false)
    })
}

/// Case-insensitive host coverage: equal or subdomain of any entry.
pub fn host_matches_any(host: &str, entries: &[String]) -> bool {
    let host = host.trim().to_ascii_lowercase();
    entries.iter().any(|entry| {
        let entry = entry.trim().trim_end_matches('.').to_ascii_lowercase();
        if entry.is_empty() {
            return false;
        }
        host == entry || host.ends_with(&format!(".{}", entry))
    })
}

pub fn host_matches_any_str(host: &str, entries: &[&str]) -> bool {
    let host = host.trim().to_ascii_lowercase();
    entries.iter().any(|entry| {
        let entry = entry.trim().trim_end_matches('.').to_ascii_lowercase();
        !entry.is_empty() && (host == entry || host.ends_with(&format!(".{}", entry)))
    })
}

/// Builds the protected-host set used by policy checks and dependency validation.
/// `extra_hosts` usually contains the configured API/whitelist hosts.
pub fn protected_hosts_for(windows: bool, extra_hosts: &[String]) -> Vec<String> {
    let mut hosts: Vec<String> = Vec::new();
    let mut add = |value: &str| {
        if let Some(normalized) = normalize_runtime_dependency_host(value) {
            if !hosts.contains(&normalized) {
                hosts.push(normalized);
            }
        }
    };
    for domain in CONTROL_PLANE_PROTECTED_HOSTS {
        add(domain);
    }
    let probes: &[&str] = if windows {
        contract_constants::WINDOWS_CAPTIVE_PORTAL_PROBE_DOMAINS
    } else {
        contract_constants::LINUX_CAPTIVE_PORTAL_PROBE_DOMAINS
    };
    for domain in probes {
        add(domain);
    }
    // The Linux DNS never allows these, so Linux must not report them as protected.
    if windows {
        for domain in MICROSOFT_SYSTEM_DOMAINS {
            add(domain);
        }
    }
    for domain in FIREFOX_SYSTEM_DOMAINS {
        add(domain);
    }
    if windows {
        for domain in WINDOWS_NTP_DOMAINS {
            add(domain);
        }
    } else {
        for domain in LINUX_OS_SYSTEM_DOMAINS {
            add(domain);
        }
    }
    for domain in extra_hosts {
        if let Some(normalized) = normalize_runtime_dependency_host(domain) {
            if !hosts.contains(&normalized) {
                hosts.push(normalized);
            }
        }
    }
    hosts
}

/// Extracts the host portion of an HTTP(S) URL without a URL crate.
pub fn url_host(value: &str) -> Option<String> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return None;
    }
    let after_scheme = match trimmed.split_once("://") {
        Some((_, rest)) => rest,
        None => trimmed,
    };
    let host_port = after_scheme
        .split(['/', '?', '#'])
        .next()
        .unwrap_or_default();
    let host = host_port
        .split('@')
        .next_back()
        .unwrap_or(host_port)
        .split(':')
        .next()
        .unwrap_or(host_port);
    normalize_runtime_dependency_host(host)
}

/// Builds the whitelist set semantically: normalized entries only (an entry
/// shorter than a host or without a dot is ignored, matching the PowerShell
/// HashSet builder).
pub fn normalized_whitelist_set(entries: &[String]) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    let mut set = Vec::new();
    for entry in entries {
        if let Some(normalized) = normalize_runtime_dependency_host(entry) {
            if seen.insert(normalized.clone()) {
                set.push(normalized);
            }
        }
    }
    set
}

pub fn whitelist_set_covers(host: &str, whitelist_set: &[String]) -> bool {
    let host = host.trim().to_ascii_lowercase();
    whitelist_set
        .iter()
        .any(|entry| host == *entry || host.ends_with(&format!(".{}", entry)))
}

/// Lenient host normalization used by the Linux policy comparison (matching
/// the retired Python host): trim, strip surrounding dots and lowercase, with
/// no format or length validation. Single-label hosts, `.local` names and
/// short entries stay comparable with what dnsmasq resolves.
pub fn lenient_policy_host_set(entries: &[String]) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    let mut set = Vec::new();
    for entry in entries {
        let normalized = entry.trim().trim_matches('.').to_ascii_lowercase();
        if !normalized.is_empty() && seen.insert(normalized.clone()) {
            set.push(normalized);
        }
    }
    set
}

/// Normalizes a whitelist section into a set of hosts for policy matching.
/// Windows keeps the strict C# normalization; Linux uses the lenient Python one.
pub fn policy_whitelist_matches(sections: &WhitelistSections, lenient: bool) -> Vec<String> {
    if lenient {
        lenient_policy_host_set(&sections.whitelist)
    } else {
        normalized_whitelist_set(&sections.whitelist)
    }
}

/// Normalizes the blocked-subdomain section for policy matching with the same
/// platform split as `policy_whitelist_matches`.
pub fn policy_blocked_subdomain_matches(
    sections: &WhitelistSections,
    lenient: bool,
) -> Vec<String> {
    if lenient {
        lenient_policy_host_set(&sections.blocked_subdomains)
    } else {
        normalized_whitelist_set(&sections.blocked_subdomains)
    }
}

/// Extracts configured white-list explicit entries normalized.
pub fn normalized_explicit_whitelist(sections: &WhitelistSections) -> Vec<String> {
    normalized_whitelist_set(&sections.explicit_whitelist)
}

pub fn blocked_subdomain_matches(host: &str, blocked: &[String]) -> bool {
    let host = host.trim().to_ascii_lowercase();
    blocked.iter().any(|entry| {
        let Some(normalized) = normalize_runtime_dependency_host(entry) else {
            return false;
        };
        host == normalized || host.ends_with(&format!(".{}", normalized))
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LocalContentClass {
    None,
    Safe,
    Governed,
}

const SAFE_LOCAL_EXTENSIONS: &[&str] = &[
    "txt", "pdf", "png", "jpg", "jpeg", "gif", "webp", "bmp", "mp3", "mp4", "webm", "ogg", "wav",
    "csv", "json",
];

const GOVERNED_DATA_MIMES: &[&str] = &[
    "text/html",
    "application/xhtml+xml",
    "image/svg+xml",
    "text/xml",
    "application/xml",
];

/// Classifies a local-document URL as `none`, `safe` or `governed`, matching
/// the extension contract and `tests/contracts/local-content-urls.json`.
pub fn classify_local_content_url(url: &str) -> LocalContentClass {
    let Some((scheme, rest)) = url.split_once(':') else {
        return LocalContentClass::None;
    };
    let scheme = scheme.to_ascii_lowercase();
    match scheme.as_str() {
        "file" => {
            let lower = rest.to_ascii_lowercase();
            let path = lower.split(['?', '#']).next().unwrap_or_default();
            if path.ends_with('/') || path.ends_with('\\') {
                return LocalContentClass::Safe;
            }
            let file_name = path.rsplit(['/', '\\']).next().unwrap_or(path);
            if let Some((_, extension)) = file_name.rsplit_once('.') {
                if SAFE_LOCAL_EXTENSIONS.contains(&extension) {
                    return LocalContentClass::Safe;
                }
            }
            LocalContentClass::Governed
        }
        "jar" => LocalContentClass::Governed,
        "data" => {
            if let Some((meta, _payload)) = rest.split_once(',') {
                let mime = meta
                    .split(';')
                    .next()
                    .unwrap_or_default()
                    .trim()
                    .to_ascii_lowercase();
                if GOVERNED_DATA_MIMES.contains(&mime.as_str()) {
                    return LocalContentClass::Governed;
                }
            }
            LocalContentClass::None
        }
        _ => LocalContentClass::None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_and_validates_hosts() {
        assert_eq!(
            normalize_runtime_dependency_host("  Example.COM. "),
            Some("example.com".to_string())
        );
        assert_eq!(normalize_runtime_dependency_host("example.local"), None);
        assert_eq!(normalize_runtime_dependency_host("localhost"), None);
        assert_eq!(normalize_runtime_dependency_host("-bad.example.com"), None);
        assert_eq!(normalize_runtime_dependency_host("bad..example.com"), None);
        assert_eq!(
            normalize_runtime_dependency_host("xn--caf-dma.com"),
            Some("xn--caf-dma.com".to_string())
        );
    }

    #[test]
    fn loopback_matches_reference_contract() {
        assert!(is_loopback_host("localhost"));
        assert!(is_loopback_host("app.localhost"));
        assert!(is_loopback_host("127.0.0.1"));
        assert!(is_loopback_host("127.255.255.255"));
        assert!(is_loopback_host("0.0.0.0"));
        assert!(!is_loopback_host("localhost.example.com"));
        assert!(!is_loopback_host("127.0.0.256"));
        assert!(!is_loopback_host("[::1]"));
    }

    #[test]
    fn extracts_url_hosts() {
        assert_eq!(
            url_host("https://api.parity.invalid/w/tok/whitelist.txt"),
            Some("api.parity.invalid".to_string())
        );
        assert_eq!(url_host("not a url"), None);
    }

    #[test]
    fn linux_protected_hosts_match_the_linux_dns_allow_list() {
        let mut expected = [
            "raw.githubusercontent.com",
            "github.com",
            "githubusercontent.com",
            "api.github.com",
            "release-assets.githubusercontent.com",
            "objects.githubusercontent.com",
            "sourceforge.net",
            "downloads.sourceforge.net",
            "detectportal.firefox.com",
            "firefox-portal-detection.com",
            "connectivity-check.ubuntu.com",
            "captive.apple.com",
            "www.msftconnecttest.com",
            "clients3.google.com",
            "ntp.ubuntu.com",
            "time.google.com",
            "pool.ntp.org",
            "security.ubuntu.com",
            "archive.ubuntu.com",
            "changelogs.ubuntu.com",
            "aus5.mozilla.org",
            "firefox.settings.services.mozilla.com",
            "firefox-settings-attachments.cdn.mozilla.net",
            "content-signature-2.cdn.mozilla.net",
            "download.mozilla.org",
            "download.cdn.mozilla.net",
            "archive.mozilla.org",
            "ftp.mozilla.org",
            "safebrowsing.googleapis.com",
            "addons.mozilla.org",
            "versioncheck.addons.mozilla.org",
            "services.addons.mozilla.org",
            "ciscobinary.openh264.org",
            "redirector.gvt1.com",
            "clients2.googleusercontent.com",
        ];
        expected.sort_unstable();
        let mut actual = protected_hosts_for(false, &[]);
        actual.sort();
        assert_eq!(actual, expected);
        assert!(protected_hosts_for(true, &[]).contains(&"azureedge.net".to_string()));
    }
}
