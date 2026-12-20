use openpath_core::time_util::format_log_timestamp;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::Instant;

const LOG_MAX_BYTES: u64 = 262_144;

fn find_case_insensitive(haystack: &str, needle: &str) -> Option<usize> {
    let haystack_bytes = haystack.as_bytes();
    let needle_bytes = needle.as_bytes();
    if needle_bytes.is_empty() || haystack_bytes.len() < needle_bytes.len() {
        return None;
    }
    (0..=haystack_bytes.len() - needle_bytes.len()).find(|&index| {
        haystack_bytes[index..index + needle_bytes.len()].eq_ignore_ascii_case(needle_bytes)
    })
}

/// Redacts `token=` values and tokenized `/w/<token>` paths from log lines.
pub fn redact_log_message(message: &str) -> String {
    let mut text = message.to_string();
    let needle = "token=";
    let mut search_from = 0usize;
    while let Some(relative) = find_case_insensitive(&text[search_from..], needle) {
        let start = search_from + relative;
        let value_start = start + needle.len();
        let bytes = text.as_bytes();
        let mut value_end = value_start;
        while value_end < bytes.len()
            && !bytes[value_end].is_ascii_whitespace()
            && bytes[value_end] != b'&'
        {
            value_end += 1;
        }
        if value_end > value_start {
            text.replace_range(value_start..value_end, "<redacted>");
            search_from = value_start + "<redacted>".len();
        } else {
            search_from = value_start;
        }
        if search_from >= text.len() {
            break;
        }
    }

    let mut search_from = 0usize;
    while let Some(relative) = find_case_insensitive(&text[search_from..], "/w/") {
        let start = search_from + relative;
        let value_start = start + 3;
        let bytes = text.as_bytes();
        let mut value_end = value_start;
        while value_end < bytes.len() {
            let byte = bytes[value_end];
            if byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-') {
                value_end += 1;
            } else {
                break;
            }
        }
        if value_end - value_start >= 8 {
            text.replace_range(start..value_end, "/w/<redacted>");
            search_from = start + "/w/<redacted>".len();
        } else {
            search_from = value_start;
        }
        if search_from >= text.len() {
            break;
        }
    }
    text
}

/// Formats an action-log value with whitespace collapsed, redaction and a
/// 240-character cap.
pub fn format_action_log_value(value: &str) -> String {
    let flattened: String = value
        .chars()
        .map(|character| match character {
            '\r' | '\n' | '\t' => ' ',
            other => other,
        })
        .collect();
    let compact = flattened.split_whitespace().collect::<Vec<_>>().join(" ");
    let redacted = redact_log_message(&compact);
    redacted.chars().take(240).collect()
}

pub struct Logger {
    path: PathBuf,
    started: Instant,
    process_started: Instant,
}

impl Logger {
    pub fn new(path: PathBuf) -> Self {
        let now = Instant::now();
        Self {
            path,
            started: now,
            process_started: now,
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }

    fn rotate_if_needed(&self) {
        if let Ok(metadata) = fs::metadata(&self.path) {
            if metadata.len() >= LOG_MAX_BYTES {
                let backup = PathBuf::from(format!("{}.1", self.path.display()));
                let _ = fs::copy(&self.path, &backup);
                let _ = fs::remove_file(&self.path);
            }
        }
    }

    pub fn write(&self, message: &str) {
        let safe = redact_log_message(message);
        let timestamp = format_log_timestamp(openpath_core::time_util::current_unix_millis());
        let script_ms = self.started.elapsed().as_millis();
        let process_ms = self.process_started.elapsed().as_millis();
        let line = format!(
            "[{}] [+{}ms script] [proc={}ms] {}\n",
            timestamp, script_ms, process_ms, safe
        );
        if let Some(parent) = self.path.parent() {
            if !parent.as_os_str().is_empty() {
                let _ = fs::create_dir_all(parent);
            }
        }
        self.rotate_if_needed();
        for attempt in 0..5u64 {
            let result = OpenOptions::new()
                .create(true)
                .append(true)
                .open(&self.path)
                .and_then(|mut file| file.write_all(line.as_bytes()));
            if result.is_ok() {
                return;
            }
            if attempt < 4 {
                std::thread::sleep(std::time::Duration::from_millis(50 * (attempt + 1)));
            }
        }
    }

    pub fn log_stage(
        &self,
        stage: &str,
        domains: &[String],
        elapsed_ms: i64,
        fields: &[(String, String)],
    ) {
        let mut parts = vec![format!("stage={}", stage)];
        if elapsed_ms > 0 {
            parts.push(format!("elapsedMs={}", elapsed_ms));
        }
        let safe_domains = openpath_core::domains::valid_check_domains(
            &domains
                .iter()
                .map(|domain| serde_json::Value::String(domain.clone()))
                .collect::<Vec<_>>(),
            200,
        );
        if !safe_domains.is_empty() {
            parts.push(format!("domains={}", safe_domains.join(",")));
        }
        let mut sorted_fields = fields.to_vec();
        sorted_fields.sort_by(|left, right| left.0.cmp(&right.0));
        for (key, value) in sorted_fields {
            if key.is_empty()
                || !key.bytes().enumerate().all(|(index, byte)| {
                    if index == 0 {
                        byte.is_ascii_alphabetic()
                    } else {
                        byte.is_ascii_alphanumeric()
                    }
                })
            {
                continue;
            }
            if value.trim().is_empty() {
                continue;
            }
            parts.push(format!("{}={}", key, format_action_log_value(&value)));
        }
        self.write(&format!("Native host {}", parts.join(" ")));
    }

    #[allow(clippy::too_many_arguments)]
    pub fn log_action(
        &self,
        action: &str,
        domains: &[String],
        success: bool,
        message: &str,
        error_message: &str,
        elapsed_ms: i64,
        extra_fields: &[(String, i64)],
    ) {
        let mut parts = vec![
            format!("action={}", action),
            format!("success={}", if success { "true" } else { "false" }),
            format!("elapsedMs={}", elapsed_ms),
        ];
        let safe_domains = openpath_core::domains::valid_check_domains(
            &domains
                .iter()
                .map(|domain| serde_json::Value::String(domain.clone()))
                .collect::<Vec<_>>(),
            200,
        );
        parts.push(format!("domains={}", safe_domains.join(",")));
        if !message.is_empty() {
            parts.push(format!("message={}", format_action_log_value(message)));
        }
        if !error_message.is_empty() {
            parts.push(format!("error={}", format_action_log_value(error_message)));
        }
        let mut sorted = extra_fields.to_vec();
        sorted.sort_by(|left, right| left.0.cmp(&right.0));
        for (key, value) in sorted {
            if value == 0 {
                continue;
            }
            parts.push(format!("{key}={value}"));
        }
        self.write(&format!("Native host {}", parts.join(" ")));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redacts_tokens_and_tokenized_paths() {
        let line = "url=https://api.example/w/abcdefgh12345/whitelist.txt?token=secret123&x=1";
        let redacted = redact_log_message(line);
        assert!(!redacted.contains("abcdefgh12345"));
        assert!(!redacted.contains("secret123"));
        assert!(redacted.contains("/w/<redacted>"));
        assert!(redacted.contains("token=<redacted>"));
    }

    #[test]
    fn formats_action_values() {
        let value = "a\tb\nc  d";
        assert_eq!(format_action_log_value(value), "a b c d");
        assert_eq!(format_action_log_value(&"x".repeat(300)).len(), 240);
    }
}
