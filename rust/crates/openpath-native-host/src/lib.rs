//! Unified OpenPath native messaging host and Linux overlay CLI.
//!
//! Domain parsing/policy logic lives in `openpath-core`; this crate owns the
//! platform boundaries: stdio framing, filesystem paths, logging, scheduled
//! task/systemd triggers and the non-blocking local daemon control channel.

#![deny(unsafe_code)]
#![cfg_attr(test, allow(clippy::unwrap_used, clippy::expect_used))]

pub mod host;
pub mod logging;
pub mod overlay_cli;
pub mod paths;
pub mod platform;
#[cfg(windows)]
pub mod windows_notify;

pub fn run_main() -> i32 {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if let Some(first) = args.first().map(String::as_str) {
        match first {
            "--version" | "-V" => {
                println!("{}", openpath_core::openpath_version());
                return 0;
            }
            "--health-check" | "health-check" => {
                println!("ok");
                return 0;
            }
            "update" | "domains" | "mark-applied" => {
                return overlay_cli::run(&args);
            }
            "runtime-dependency-overlay" => {
                return overlay_cli::run(&args[1..]);
            }
            "--help" | "-h" | "help" => {
                print_usage();
                return 0;
            }
            _ => {
                // The browser invokes the host with no arguments. Unknown flags
                // fail closed with a non-zero status instead of hijacking stdin.
                eprintln!("openpath-native-host: unknown command: {first}");
                print_usage();
                return 2;
            }
        }
    }
    host::run_native_host()
}

fn print_usage() {
    eprintln!(
        "Usage:
  openpath-native-host
  openpath-native-host --version
  openpath-native-host --health-check
  openpath-native-host [runtime-dependency-overlay] update --overlay <json> --requests <jsonl> [options]
  openpath-native-host [runtime-dependency-overlay] domains --overlay <json> [--prune true|false] [options]
  openpath-native-host [runtime-dependency-overlay] mark-applied --overlay <json>"
    );
}

#[cfg(test)]
mod version_tests {
    #[test]
    fn embedded_version_is_non_empty() {
        assert!(!openpath_core::openpath_version().is_empty());
        assert!(!env!("OPENPATH_EMBEDDED_VERSION").is_empty());
    }
}
