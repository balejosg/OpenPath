#![allow(clippy::unwrap_used, clippy::expect_used)]

use openpathd::cli::{parse, Command};
use openpathd::network::{order_by_route, parse_name_servers};
use openpathd::security::{PIPE_SDDL, STUDENT_PIPE_ACCESS};
use openpathd::watch::is_policy_input;
use std::path::PathBuf;

fn args(line: &str) -> Vec<String> {
    line.split_whitespace().map(str::to_string).collect()
}

#[test]
fn the_student_pipe_mask_cannot_create_instances_read_or_change_the_acl() {
    let forbidden = [
        0x0000_0001u32, // FILE_READ_DATA
        0x0000_0004,    // FILE_CREATE_PIPE_INSTANCE
        0x0004_0000,    // WRITE_DAC
        0x0008_0000,    // WRITE_OWNER
        0xF000_0000,    // generic rights
    ];
    for bit in forbidden {
        assert_eq!(STUDENT_PIPE_ACCESS & bit, 0, "{bit:#x}");
    }
    assert_eq!(STUDENT_PIPE_ACCESS, 0x0012_0192);
    assert_eq!(PIPE_SDDL, "D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;0x00120192;;;BU)");
}

#[test]
fn only_policy_inputs_wake_the_agent() {
    for name in [
        "config.json",
        "WHITELIST.TXT",
        "runtime-dependency-overlay.json",
        "captive-portal-active.json",
        "stale-failsafe-state.json",
        "dns-failure-mode.json",
    ] {
        assert!(is_policy_input(name), "{name}");
    }
    for name in [
        "openpathd-state.json",
        "runtime-dependency-worker-state.json",
        "dns-engine.json",
        "runtime-dependency-audit.log",
        ".config.json.12-0.tmp",
    ] {
        assert!(!is_policy_input(name), "{name}");
    }
}

#[test]
fn resolvers_of_the_preferred_route_come_first() {
    assert_eq!(
        parse_name_servers("10.0.0.1, 10.0.0.2 127.0.0.1 0.0.0.0 fe80::1"),
        [
            "10.0.0.1".parse::<std::net::Ipv4Addr>().unwrap(),
            "10.0.0.2".parse().unwrap()
        ]
    );
    let interfaces = vec![
        ("{AAA}".to_string(), parse_name_servers("192.0.2.1")),
        (
            "{bbb}".to_string(),
            parse_name_servers("192.0.2.2 192.0.2.1"),
        ),
    ];
    let ordered = order_by_route(&interfaces, &["{BBB}".to_string()]);
    assert_eq!(
        ordered,
        [
            "192.0.2.2".parse::<std::net::Ipv4Addr>().unwrap(),
            "192.0.2.1".parse().unwrap()
        ]
    );
    // An interface without a default route contributes nothing.
    let other = vec![
        ("{AAA}".to_string(), parse_name_servers("192.0.2.1")),
        ("{CCC}".to_string(), parse_name_servers("192.0.2.3")),
    ];
    assert_eq!(
        order_by_route(&other, &["{ccc}".to_string(), "{AAA}".to_string()]),
        [
            "192.0.2.3".parse::<std::net::Ipv4Addr>().unwrap(),
            "192.0.2.1".parse().unwrap()
        ]
    );
    assert!(order_by_route(&interfaces, &[]).is_empty());
}

#[test]
fn command_line_modes() {
    assert_eq!(
        parse(&args("--service --root C:/OpenPath")),
        Ok(Command::Service {
            root: PathBuf::from("C:/OpenPath")
        })
    );
    assert_eq!(
        parse(&args("--health-check --root /r")),
        Ok(Command::HealthCheck {
            root: PathBuf::from("/r")
        })
    );
    assert_eq!(
        parse(&args("--console --root /r --dns-address 127.0.0.1:0")),
        Ok(Command::Console {
            root: PathBuf::from("/r"),
            dns_address: "127.0.0.1:0".parse().unwrap()
        })
    );
    assert_eq!(
        parse(&args("--swap-service-binary --staged a.exe --active b.exe")),
        Ok(Command::Swap {
            staged: Some("a.exe".into()),
            active: "b.exe".into()
        })
    );
    assert_eq!(
        parse(&args("--swap-service-binary --restore --active b.exe")),
        Ok(Command::Swap {
            staged: None,
            active: "b.exe".into()
        })
    );
    for bad in [
        "",
        "--health-check",
        "--service --console",
        "--swap-service-binary --active b",
        "--nope",
    ] {
        assert!(parse(&args(bad)).is_err(), "{bad}");
    }
    // The console may never take a non-loopback address.
    assert!(parse(&args("--console --root /r --dns-address 0.0.0.0:53")).is_err());
}
