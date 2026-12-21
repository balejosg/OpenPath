//! Pure Latin-1 logic for the Windows control-plane hosts valve.
//!
//! Mirrors `windows/lib/internal/DNS.ControlPlaneValve.ps1` without touching
//! the filesystem: hosts text is processed as Latin-1 bytes so existing user
//! bytes and CRLF/LF line endings round-trip unchanged. The golden vectors in
//! `tests/contracts/dns-control-plane-valve.golden.json` pin the contract.

use crate::time_util::parse_iso8601_utc;
use std::collections::{BTreeMap, HashSet};

pub const VALVE_BEGIN_MARKER: &str = "# BEGIN OpenPath control-plane valve";
pub const VALVE_END_MARKER: &str = "# END OpenPath control-plane valve";
pub const MAX_VALVE_LINES: usize = 8;
pub const CACHE_MAX_AGE_DAYS: u32 = 30;
pub const VALVE_UNAVAILABLE_REASON: &str = "control_plane_valve_unavailable";

/// Encodes a string whose chars are Latin-1 code points into its byte form.
/// The golden fixtures and PowerShell modules treat hosts content as one byte
/// per char (`Encoding.GetEncoding(28591)`).
pub fn latin1_encode(text: &str) -> Vec<u8> {
    text.chars()
        .map(|ch| u8::try_from(u32::from(ch)).unwrap_or(b'?'))
        .collect()
}

/// Decodes Latin-1 bytes into a Rust string with one char per byte.
pub fn latin1_decode(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| char::from(*byte)).collect()
}

/// Accepts only routable unicast IPv4 addresses, matching
/// `Test-OpenPathControlPlaneIpv4` (trim, IPv4 quad, reject 0/8, 127/8 and
/// multicast 224/4).
pub fn is_unicast_ipv4(address: &str) -> bool {
    let trimmed = address.trim();
    let mut octets = [0u8; 4];
    let mut count = 0usize;
    for part in trimmed.split('.') {
        if count >= 4 || part.is_empty() || part.len() > 3 {
            return false;
        }
        if !part.bytes().all(|byte| byte.is_ascii_digit()) {
            return false;
        }
        let Ok(value) = part.parse::<u16>() else {
            return false;
        };
        if value > 255 {
            return false;
        }
        octets[count] = value as u8;
        count += 1;
    }
    if count != 4 {
        return false;
    }
    let first = octets[0];
    if first == 0 || first == 127 {
        return false;
    }
    if (224..=239).contains(&first) {
        return false;
    }
    true
}

/// Returns true when the cache timestamp is present, parseable and no older
/// than `max_age_days` relative to `now_seconds`.
pub fn cache_is_fresh(captured_at: &str, max_age_days: u32, now_seconds: i64) -> bool {
    if captured_at.trim().is_empty() {
        return false;
    }
    let Some(captured_seconds) = parse_iso8601_utc(captured_at) else {
        return false;
    };
    let age_seconds = now_seconds.saturating_sub(captured_seconds);
    age_seconds <= i64::from(max_age_days) * 86_400
}

fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

/// Removes every marked valve block without touching surrounding user bytes.
/// Mirrors `Remove-OpenPathControlPlaneValveBlockFromText`, including the
/// preceding CRLF/LF removal behavior.
pub fn remove_valve_block_bytes(current: &[u8]) -> Vec<u8> {
    let begin = VALVE_BEGIN_MARKER.as_bytes();
    let end = VALVE_END_MARKER.as_bytes();
    let mut text = current.to_vec();
    while let Some(start_index) = find_subslice(&text, begin) {
        let Some(relative_end) = find_subslice(&text[start_index..], end) else {
            break;
        };
        let mut end_index = start_index + relative_end + end.len();
        if end_index < text.len() && text[end_index] == b'\r' {
            end_index += 1;
        }
        if end_index < text.len() && text[end_index] == b'\n' {
            end_index += 1;
        }
        let mut remove_start = start_index;
        if remove_start > 0 {
            if remove_start >= 2 && &text[remove_start - 2..remove_start] == b"\r\n" {
                remove_start -= 2;
            } else if text[remove_start - 1] == b'\n' {
                remove_start -= 1;
            }
        }
        text.drain(remove_start..end_index);
    }
    text
}

/// Renders the marked valve block with CRLF line endings and no BOM.
pub fn build_valve_block(lines: &[String]) -> Vec<u8> {
    let mut out = Vec::new();
    out.extend_from_slice(VALVE_BEGIN_MARKER.as_bytes());
    out.extend_from_slice(b"\r\n");
    for line in lines {
        out.extend_from_slice(&latin1_encode(line));
        out.extend_from_slice(b"\r\n");
    }
    out.extend_from_slice(VALVE_END_MARKER.as_bytes());
    out.extend_from_slice(b"\r\n");
    out
}

/// Writes the valve block at the top of the hosts bytes, replacing any
/// existing block. Returns the new bytes and whether they changed.
pub fn set_valve_block_bytes(current: &[u8], lines: &[String]) -> (Vec<u8>, bool) {
    let desired = build_valve_block(lines);
    if current.starts_with(&desired) {
        return (current.to_vec(), false);
    }
    let remaining = remove_valve_block_bytes(current);
    let mut next = desired;
    next.extend_from_slice(&remaining);
    (next, true)
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ControlPlaneValveCache {
    pub captured_at: String,
    pub hosts: BTreeMap<String, Vec<String>>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ControlPlaneValveState {
    pub mode: String,
    pub reason: String,
    pub valve_hosts: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EnableValveResult {
    pub activated: bool,
    pub reason_code: Option<&'static str>,
    pub valve_hosts: Vec<String>,
    pub hosts: Vec<u8>,
    pub state: Option<ControlPlaneValveState>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DisableValveResult {
    pub hosts: Vec<u8>,
    pub changed: bool,
    pub success: bool,
    pub state_present: bool,
}

/// Enables the hosts valve from the last-known-good cache. Fails closed
/// without a fresh cache or without usable IPv4 addresses; the block contains
/// at most eight address/host lines.
pub fn enable_valve(
    current_hosts: &[u8],
    cache: &ControlPlaneValveCache,
    now_seconds: i64,
    reason: &str,
) -> EnableValveResult {
    let unavailable = |reason_code: &'static str| EnableValveResult {
        activated: false,
        reason_code: Some(reason_code),
        valve_hosts: Vec::new(),
        hosts: current_hosts.to_vec(),
        state: None,
    };

    if !cache_is_fresh(&cache.captured_at, CACHE_MAX_AGE_DAYS, now_seconds) {
        return unavailable(VALVE_UNAVAILABLE_REASON);
    }

    let mut lines = Vec::new();
    'hosts: for (host_name, addresses) in &cache.hosts {
        for address in addresses {
            if is_unicast_ipv4(address) {
                lines.push(format!("{address} {host_name}"));
                if lines.len() >= MAX_VALVE_LINES {
                    break 'hosts;
                }
            }
        }
    }

    if lines.is_empty() {
        return unavailable(VALVE_UNAVAILABLE_REASON);
    }

    let (next_hosts, _changed) = set_valve_block_bytes(current_hosts, &lines);
    let mut valve_hosts: Vec<String> = Vec::new();
    let mut seen = HashSet::new();
    for line in &lines {
        if let Some(host_name) = line.split_whitespace().nth(1) {
            if seen.insert(host_name.to_string()) {
                valve_hosts.push(host_name.to_string());
            }
        }
    }

    EnableValveResult {
        activated: true,
        reason_code: None,
        valve_hosts: valve_hosts.clone(),
        hosts: next_hosts,
        state: Some(ControlPlaneValveState {
            mode: "protected".to_string(),
            reason: reason.to_string(),
            valve_hosts,
        }),
    }
}

/// Removes the valve block and the failure-mode marker.
pub fn disable_valve(current_hosts: &[u8], state_present: bool) -> DisableValveResult {
    let next_hosts = remove_valve_block_bytes(current_hosts);
    let hosts_changed = next_hosts != current_hosts;
    DisableValveResult {
        hosts: next_hosts,
        changed: hosts_changed || state_present,
        success: true,
        state_present: false,
    }
}

/// Removes an orphaned valve block only when no failure-mode marker exists.
/// Returns the resulting hosts bytes and whether a block was removed.
pub fn remove_orphan_valve(current_hosts: &[u8], state_present: bool) -> (Vec<u8>, bool) {
    if state_present {
        return (current_hosts.to_vec(), false);
    }
    let next_hosts = remove_valve_block_bytes(current_hosts);
    let changed = next_hosts != current_hosts;
    (next_hosts, changed)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unicast_validation_matches_valve_rules() {
        assert!(is_unicast_ipv4(" 203.0.113.11 "));
        assert!(!is_unicast_ipv4("0.0.0.0"));
        assert!(!is_unicast_ipv4("127.0.0.1"));
        assert!(!is_unicast_ipv4("224.0.0.1"));
        assert!(!is_unicast_ipv4("::1"));
        assert!(!is_unicast_ipv4("999.1.1.1"));
    }

    #[test]
    fn cache_freshness_handles_missing_and_malformed() {
        assert!(!cache_is_fresh("", 30, 1_800_000_000));
        assert!(!cache_is_fresh("not-a-timestamp", 30, 1_800_000_000));
        assert!(cache_is_fresh("2026-12-01T00:00:00Z", 30, 1_795_000_000));
    }
}
