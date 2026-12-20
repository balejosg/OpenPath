use crate::paths::{decode_agent_text, read_bytes_shared};
use openpath_core::overlay::{
    format_rejection_lines, mark_applied, overlay_domains, parse_host_list, update_overlay,
    OverlayParams,
};
use openpath_core::time_util::{current_unix_seconds, format_utc};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

struct CliOptions {
    overlay: Option<PathBuf>,
    requests: Option<PathBuf>,
    ttl_days: i64,
    capacity: usize,
    whitelist: String,
    explicit_whitelist: String,
    protected_hosts: String,
    blocked_subdomains: String,
    prune: bool,
    command: String,
}

fn parse_args(args: &[String]) -> Result<CliOptions, String> {
    let Some(command) = args.first().cloned() else {
        return Err("missing command".to_string());
    };
    if !matches!(command.as_str(), "update" | "domains" | "mark-applied") {
        return Err(format!("unknown command: {}", command));
    }
    let mut options = CliOptions {
        overlay: None,
        requests: None,
        ttl_days: 7,
        capacity: 300,
        whitelist: String::new(),
        explicit_whitelist: String::new(),
        protected_hosts: String::new(),
        blocked_subdomains: String::new(),
        prune: false,
        command,
    };
    let mut index = 1usize;
    while index < args.len() {
        let flag = args[index].as_str();
        let value = args
            .get(index + 1)
            .ok_or_else(|| format!("argument {}: expected one argument", flag))?;
        match flag {
            "--overlay" => options.overlay = Some(PathBuf::from(value)),
            "--requests" => options.requests = Some(PathBuf::from(value)),
            "--ttl-days" => {
                options.ttl_days = value
                    .parse::<i64>()
                    .map_err(|_| format!("invalid int value: {}", value))?
            }
            "--capacity" => {
                let parsed = value
                    .parse::<i64>()
                    .map_err(|_| format!("invalid int value: {}", value))?;
                options.capacity = parsed.max(0) as usize;
            }
            "--whitelist" => options.whitelist = value.clone(),
            "--explicit-whitelist" => options.explicit_whitelist = value.clone(),
            "--protected-hosts" => options.protected_hosts = value.clone(),
            "--blocked-subdomains" => options.blocked_subdomains = value.clone(),
            "--prune" => match value.as_str() {
                "true" => options.prune = true,
                "false" => options.prune = false,
                other => {
                    return Err(format!(
                        "invalid choice: '{}' (choose from 'true', 'false')",
                        other
                    ))
                }
            },
            other => return Err(format!("unrecognized arguments: {}", other)),
        }
        index += 2;
    }
    Ok(options)
}

fn read_overlay_raw(path: &Path) -> Option<String> {
    let bytes = read_bytes_shared(path)?;
    Some(decode_agent_text(&bytes))
}

fn widen_permissions(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o644));
    }
    #[cfg(not(unix))]
    {
        let _ = path;
    }
}

fn atomic_write_overlay(path: &Path, contents: &str) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|error| error.to_string())?;
        }
    }
    let file_name = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("overlay.json");
    let temp_path = path.with_file_name(format!(
        ".{}.{}.{}.tmp",
        file_name,
        std::process::id(),
        crate::platform::new_request_id_32hex()
    ));
    let write_result = (|| -> std::io::Result<()> {
        let mut file = fs::File::create(&temp_path)?;
        file.write_all(contents.as_bytes())?;
        file.flush()?;
        Ok(())
    })();
    if let Err(error) = write_result {
        let _ = fs::remove_file(&temp_path);
        return Err(error.to_string());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Err(error) = fs::set_permissions(&temp_path, fs::Permissions::from_mode(0o644)) {
            let _ = fs::remove_file(&temp_path);
            return Err(error.to_string());
        }
    }
    if let Err(error) = fs::rename(&temp_path, path) {
        let _ = fs::remove_file(&temp_path);
        return Err(error.to_string());
    }
    Ok(())
}

pub fn run(args: &[String]) -> i32 {
    match run_inner(args) {
        Ok(()) => 0,
        Err(error) => {
            eprintln!("{}", error);
            1
        }
    }
}

fn run_inner(args: &[String]) -> Result<(), String> {
    let options = parse_args(args)?;
    let overlay_path = options
        .overlay
        .clone()
        .ok_or_else(|| "the following arguments are required: --overlay".to_string())?;
    let existing_raw = read_overlay_raw(&overlay_path);
    let now = current_unix_seconds();
    let now_iso = format_utc(now);
    let params = OverlayParams {
        ttl_days: options.ttl_days,
        capacity: options.capacity,
        whitelist: parse_host_list(&options.whitelist),
        explicit_whitelist: parse_host_list(&options.explicit_whitelist),
        protected_hosts: parse_host_list(&options.protected_hosts),
        blocked_subdomains: parse_host_list(&options.blocked_subdomains),
    };
    match options.command.as_str() {
        "update" => {
            let requests_path = options
                .requests
                .clone()
                .ok_or_else(|| "the following arguments are required: --requests".to_string())?;
            let requests_raw = read_bytes_shared(&requests_path)
                .ok_or_else(|| format!("requests file not found: {}", requests_path.display()))?;
            let request_lines = decode_agent_text(&requests_raw);
            let update = update_overlay(
                existing_raw.as_deref(),
                &request_lines,
                &params,
                now,
                &now_iso,
            );
            if update.should_write {
                atomic_write_overlay(&overlay_path, &update.serialized)?;
            }
            widen_permissions(&overlay_path);
            for line in format_rejection_lines(&update.rejections) {
                eprintln!("{}", line);
            }
            println!("processed={}", update.processed);
            println!("rejected={}", update.rejected);
            println!("changed={}", if update.changed { "true" } else { "false" });
            Ok(())
        }
        "mark-applied" => {
            let result = mark_applied(existing_raw.as_deref(), &now_iso);
            if result.should_write {
                if let Some(serialized) = result.serialized.as_deref() {
                    atomic_write_overlay(&overlay_path, serialized)?;
                }
            }
            widen_permissions(&overlay_path);
            Ok(())
        }
        "domains" => {
            let result = overlay_domains(
                existing_raw.as_deref(),
                options.prune,
                &params,
                now,
                &now_iso,
            );
            if let Some(serialized) = result.serialized.as_deref() {
                atomic_write_overlay(&overlay_path, serialized)?;
            }
            for domain in result.domains {
                println!("{}", domain);
            }
            Ok(())
        }
        other => Err(format!("unknown command: {}", other)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_unknown_flags_and_prune_values() {
        assert!(
            parse_args(&["update".to_string(), "--bogus".to_string(), "x".to_string()]).is_err()
        );
        assert!(parse_args(&[
            "domains".to_string(),
            "--prune".to_string(),
            "maybe".to_string()
        ])
        .is_err());
    }

    #[test]
    fn parses_documented_flags() {
        let options = parse_args(&[
            "update".to_string(),
            "--overlay".to_string(),
            "/tmp/overlay.json".to_string(),
            "--requests".to_string(),
            "/tmp/requests.jsonl".to_string(),
            "--ttl-days".to_string(),
            "3".to_string(),
            "--capacity".to_string(),
            "42".to_string(),
            "--whitelist".to_string(),
            "allowed.example".to_string(),
        ])
        .unwrap();
        assert_eq!(options.ttl_days, 3);
        assert_eq!(options.capacity, 42);
        assert_eq!(options.whitelist, "allowed.example");
    }
}
