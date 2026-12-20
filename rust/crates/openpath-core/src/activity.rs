//! Local browser activity heartbeat. Only `activityCount` and
//! `lastActivityAt` are ever persisted; extra request fields are ignored.

use crate::time_util::format_utc;
use serde::{Deserialize, Serialize};
use std::fs;
use std::path::Path;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct BrowserActivityRecord {
    pub activity_count: i64,
    pub last_activity_at: String,
}

impl BrowserActivityRecord {
    /// Ordered JSON payload (`activityCount` then `lastActivityAt`).
    pub fn to_json_string(&self) -> String {
        format!(
            "{{\"activityCount\":{},\"lastActivityAt\":\"{}\"}}",
            self.activity_count, self.last_activity_at
        )
    }
}

pub fn read_existing_count(path: &Path) -> i64 {
    let Ok(raw) = fs::read_to_string(path) else {
        return 0;
    };
    let Ok(value) = serde_json::from_str::<serde_json::Value>(&raw) else {
        return 0;
    };
    value
        .get("activityCount")
        .and_then(serde_json::Value::as_i64)
        .filter(|count| *count > 0)
        .unwrap_or(0)
}

/// Increments and atomically persists the local activity heartbeat.
pub fn record_browser_activity(
    path: &Path,
    now_seconds: i64,
) -> Result<BrowserActivityRecord, String> {
    let count = read_existing_count(path) + 1;
    let record = BrowserActivityRecord {
        activity_count: count,
        last_activity_at: format_utc(now_seconds),
    };
    let payload = record.to_json_string();
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|error| error.to_string())?;
        }
    }
    let file_name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("browser-activity.json");
    let temp_path = path.with_file_name(format!(".{}.{}.tmp", file_name, std::process::id()));
    if let Err(error) = fs::write(&temp_path, payload.as_bytes()) {
        let _ = fs::remove_file(&temp_path);
        return Err(format!("browser activity failed: {}", error));
    }
    if let Err(error) = fs::rename(&temp_path, path) {
        // Windows cannot always replace an existing file via rename; fall back
        // to an in-place write before reporting failure.
        let fallback = fs::write(path, payload.as_bytes());
        let _ = fs::remove_file(&temp_path);
        if let Err(fallback_error) = fallback {
            return Err(format!(
                "browser activity failed: {} ({})",
                error, fallback_error
            ));
        }
    }
    Ok(record)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn increments_existing_count_and_keeps_only_contract_fields() {
        let dir =
            std::env::temp_dir().join(format!("openpath-activity-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let path = dir.join("browser-activity.json");
        let first = record_browser_activity(&path, 1_791_000_000).unwrap();
        assert_eq!(first.activity_count, 1);
        let second = record_browser_activity(&path, 1_791_000_001).unwrap();
        assert_eq!(second.activity_count, 2);
        let stored = fs::read_to_string(&path).unwrap();
        assert!(stored.contains("\"activityCount\":2"));
        assert!(stored.contains("\"lastActivityAt\":\"2026-10-03T04:00:01Z\""));
        assert!(!stored.contains("url"));
        let _ = fs::remove_dir_all(&dir);
    }
}
