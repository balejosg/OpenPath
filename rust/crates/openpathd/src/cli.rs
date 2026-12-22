//! Command line of `openpathd`.

use std::net::{Ipv4Addr, SocketAddr};
use std::path::PathBuf;

pub const USAGE: &str = "usage:
  openpathd --service [--root <dir>]
  openpathd --console --root <dir> [--dns-address 127.0.0.1:<port>]
  openpathd --health-check --root <dir>
  openpathd --swap-service-binary (--staged <path> | --restore) --active <path>
  openpathd --install-service [--root <dir>]
  openpathd --uninstall-service";

const DEFAULT_ROOT: &str = r"C:\OpenPath";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Command {
    Service {
        root: PathBuf,
    },
    Console {
        root: PathBuf,
        dns_address: SocketAddr,
    },
    HealthCheck {
        root: PathBuf,
    },
    /// Without `staged`, restores the previous binary.
    Swap {
        staged: Option<PathBuf>,
        active: PathBuf,
    },
    InstallService {
        root: PathBuf,
    },
    UninstallService,
}

pub fn parse(args: &[String]) -> Result<Command, String> {
    let mut mode = None;
    let (mut root, mut staged, mut active) = (None, None, None);
    let mut dns_address = SocketAddr::from((Ipv4Addr::LOCALHOST, 53));
    let mut restore = false;
    let mut items = args.iter();
    while let Some(item) = items.next() {
        let mut value = || items.next().ok_or_else(|| format!("{item} needs a value"));
        match item.as_str() {
            "--service"
            | "--console"
            | "--health-check"
            | "--swap-service-binary"
            | "--install-service"
            | "--uninstall-service" => {
                if mode.replace(item.as_str()).is_some() {
                    return Err("only one mode may be given".to_string());
                }
            }
            "--root" => root = Some(PathBuf::from(value()?)),
            "--staged" => staged = Some(PathBuf::from(value()?)),
            "--active" => active = Some(PathBuf::from(value()?)),
            "--restore" => restore = true,
            "--dns-address" => {
                dns_address = value()?
                    .parse()
                    .map_err(|_| "invalid --dns-address".to_string())?;
                if dns_address.ip() != Ipv4Addr::LOCALHOST {
                    return Err("--dns-address must be on 127.0.0.1".to_string());
                }
            }
            other => return Err(format!("unknown argument: {other}")),
        }
    }
    let default_root = || PathBuf::from(DEFAULT_ROOT);
    match mode {
        Some("--service") => Ok(Command::Service {
            root: root.unwrap_or_else(default_root),
        }),
        Some("--console") => Ok(Command::Console {
            root: root.ok_or("--root is required")?,
            dns_address,
        }),
        Some("--health-check") => Ok(Command::HealthCheck {
            root: root.ok_or("--root is required")?,
        }),
        Some("--swap-service-binary") => {
            if restore == staged.is_some() {
                return Err("give either --staged or --restore".to_string());
            }
            Ok(Command::Swap {
                staged,
                active: active.ok_or("--active is required")?,
            })
        }
        Some("--install-service") => Ok(Command::InstallService {
            root: root.unwrap_or_else(default_root),
        }),
        Some("--uninstall-service") => Ok(Command::UninstallService),
        _ => Err("no mode given".to_string()),
    }
}
