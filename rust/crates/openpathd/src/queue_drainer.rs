//! Applies the runtime-dependency queue to the overlay. The queue directory is
//! writable by students: file count, size and overlay growth are all bounded,
//! and only validated host names reach the logs.
//!
//! The caller holds the writers mutex.

use crate::files::{read_text, write_atomic, FileProtector, Paths};
use crate::policy_loader::overlay_params;
use openpath_core::domains::url_host;
use openpath_core::overlay::{
    format_rejection_lines, mark_applied, update_overlay_limited, DependencyEvent, GrowthLimits,
};
use openpath_core::time_util::format_utc;
use openpath_core::whitelist::parse_whitelist_sections;
use serde_json::Value;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;

const MAX_FILES_PER_PASS: usize = 200;
const MAX_REQUEST_BYTES: u64 = 16 * 1024;

#[derive(Debug, Clone)]
pub struct DrainSettings {
    pub ttl_days: i64,
    pub capacity: usize,
    pub limits: GrowthLimits,
}

impl Default for DrainSettings {
    fn default() -> Self {
        Self {
            ttl_days: 7,
            capacity: 300,
            limits: GrowthLimits {
                max_per_anchor: 32,
                rate_limit: 60,
                rate_window_seconds: 300,
            },
        }
    }
}

impl DrainSettings {
    /// Same overrides as `Get-OpenPathRuntimeDependencyOverlaySettings`.
    pub fn from_env() -> Self {
        let number = |name: &str, default: usize| {
            std::env::var(format!("OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_{name}"))
                .ok()
                .and_then(|value| value.trim().parse::<usize>().ok())
                .map_or(default, |value| value.max(1))
        };
        Self {
            ttl_days: number("TTL_DAYS", 7) as i64,
            capacity: number("CAPACITY", 300),
            limits: GrowthLimits {
                max_per_anchor: number("MAX_PER_ANCHOR", 32),
                rate_limit: number("RATE_LIMIT", 60),
                rate_window_seconds: number("RATE_WINDOW_MINUTES", 5) as i64 * 60,
            },
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct DrainOutcome {
    pub processed: usize,
    pub rejected: usize,
    pub changed: bool,
    /// Files left for another pass.
    pub remaining: bool,
    pub log_lines: Vec<String>,
}

/// Regular `*.json` files in the queue, oldest first. Links are never followed.
pub fn queued_files(paths: &Paths) -> Vec<PathBuf> {
    let Ok(entries) = fs::read_dir(paths.dependency_queue()) else {
        return Vec::new();
    };
    let mut files: Vec<_> = entries
        .filter_map(Result::ok)
        .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_file()))
        .filter(|entry| entry.path().extension().is_some_and(|ext| ext == "json"))
        .map(|entry| {
            let modified = entry.metadata().and_then(|data| data.modified()).ok();
            (modified, entry.path())
        })
        .collect();
    files.sort();
    files.into_iter().map(|(_, path)| path).collect()
}

fn request_line(path: &PathBuf) -> Option<String> {
    if fs::metadata(path).ok()?.len() > MAX_REQUEST_BYTES {
        return None;
    }
    let value: Value = serde_json::from_str(&read_text(path).ok()??).ok()?;
    value.is_object().then(|| value.to_string())
}

fn printable(value: &str) -> String {
    value
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .take(32)
        .collect()
}

pub fn drain_queue(
    paths: &Paths,
    settings: &DrainSettings,
    protector: &dyn FileProtector,
    now: i64,
) -> Result<DrainOutcome, String> {
    let mut outcome = DrainOutcome::default();
    let describe = |error: std::io::Error| error.to_string();
    let Some(whitelist) = read_text(&paths.whitelist()).map_err(describe)? else {
        return Ok(outcome);
    };
    let sections = parse_whitelist_sections(&whitelist);
    if sections.is_disabled {
        return Ok(outcome);
    }
    let mut files = queued_files(paths);
    if files.is_empty() {
        return Ok(outcome);
    }
    outcome.remaining = files.len() > MAX_FILES_PER_PASS;
    files.truncate(MAX_FILES_PER_PASS);

    let mut lines = String::new();
    for file in &files {
        match request_line(file) {
            Some(line) => {
                lines.push_str(&line);
                lines.push('\n');
            }
            None => outcome.rejected += 1,
        }
    }

    let config = read_text(&paths.config())
        .map_err(describe)?
        .and_then(|raw| serde_json::from_str::<Value>(&raw).ok());
    let control_domains: Vec<String> = ["whitelistUrl", "apiUrl"]
        .iter()
        .filter_map(|key| config.as_ref()?.get(*key)?.as_str().and_then(url_host))
        .collect();
    let mut params = overlay_params(&sections, &control_domains);
    params.ttl_days = settings.ttl_days;
    params.capacity = settings.capacity;
    let existing = read_text(&paths.overlay()).map_err(describe)?;
    let now_iso = format_utc(now);
    let result = update_overlay_limited(
        existing.as_deref(),
        &lines,
        &params,
        &settings.limits,
        now,
        &now_iso,
    );
    if result.update.should_write {
        write_atomic(
            &paths.overlay(),
            result.update.serialized.as_bytes(),
            Some(protector),
        )
        .map_err(describe)?;
    }
    // Only now: a failed overlay write leaves the requests queued.
    for file in &files {
        let _ = fs::remove_file(file);
    }

    outcome.processed = result.update.processed;
    outcome.rejected += result.update.rejected;
    outcome.changed = result.update.changed;
    outcome.log_lines = format_rejection_lines(&result.update.rejections);
    for event in &result.accepted {
        outcome.log_lines.push(format!(
            "runtime-dependency auto-allow: anchor={} dependency={} type={}",
            event.anchor_host,
            event.dependency_host,
            printable(&event.request_type)
        ));
    }
    for event in result.limit_rejected.iter().take(10) {
        outcome.log_lines.push(format!(
            "runtime-dependency rejected: reason={} anchor={} dependency={}",
            event.reason, event.anchor_host, event.dependency_host
        ));
    }
    audit(paths, &now_iso, "accepted", &result.accepted);
    audit(paths, &now_iso, "rejected", &result.limit_rejected);
    Ok(outcome)
}

/// The audit file inherits the administrators-only ACL of the data directory.
fn audit(paths: &Paths, now_iso: &str, kind: &str, events: &[DependencyEvent]) {
    if events.is_empty() {
        return;
    }
    let Ok(mut file) = OpenOptions::new()
        .append(true)
        .create(true)
        .open(paths.audit_log())
    else {
        return;
    };
    for event in events {
        let _ = writeln!(
            file,
            "{now_iso} event={kind} anchor={} dependency={} type={} reason={}",
            event.anchor_host,
            event.dependency_host,
            printable(&event.request_type),
            event.reason
        );
    }
}

/// Stamps the current generation as served and returns it.
pub fn seal_applied(paths: &Paths, protector: &dyn FileProtector, now: i64) -> Result<i64, String> {
    let existing = read_text(&paths.overlay()).map_err(|error| error.to_string())?;
    let result = mark_applied(existing.as_deref(), &format_utc(now));
    if let Some(serialized) = result.serialized.as_deref() {
        write_atomic(&paths.overlay(), serialized.as_bytes(), Some(protector))
            .map_err(|error| error.to_string())?;
    }
    Ok(result.document.applied_generation)
}
