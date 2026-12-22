use openpath_core::time_util::current_unix_seconds;
use openpathd::cli::{parse, Command, USAGE};
use openpathd::files::Paths;
use openpathd::health;
use openpathd::policy_loader::NetworkInfo;
use openpathd::self_swap::{restore_previous, swap_in};
use std::process::ExitCode;

/// Exit code of a failed rehearsal, distinct from usage and runtime errors.
const UNHEALTHY: u8 = 10;

fn network() -> Box<dyn NetworkInfo> {
    #[cfg(windows)]
    {
        Box::new(openpathd::service::Win32Network)
    }
    #[cfg(not(windows))]
    {
        struct NoDhcp;
        impl NetworkInfo for NoDhcp {
            fn dhcp_resolvers(&self) -> Vec<std::net::Ipv4Addr> {
                Vec::new()
            }
        }
        Box::new(NoDhcp)
    }
}

fn runtime() -> Result<tokio::runtime::Runtime, String> {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|error| error.to_string())
}

fn run(command: Command) -> Result<ExitCode, String> {
    match command {
        Command::HealthCheck { root } => {
            let paths = Paths::new(root);
            let report = runtime()?.block_on(health::check(
                &paths,
                network().as_ref(),
                53,
                current_unix_seconds(),
            ));
            println!(
                "{}",
                serde_json::to_string(&report).map_err(|error| error.to_string())?
            );
            Ok(if report.ok {
                ExitCode::SUCCESS
            } else {
                ExitCode::from(UNHEALTHY)
            })
        }
        Command::Swap { staged, active } => {
            match staged {
                Some(staged) => swap_in(&staged, &active),
                None => restore_previous(&active),
            }
            .map_err(|error| error.to_string())?;
            Ok(ExitCode::SUCCESS)
        }
        other => run_windows(other),
    }
}

#[cfg(windows)]
fn run_windows(command: Command) -> Result<ExitCode, String> {
    use openpathd::ffi::scm;
    use openpathd::service;
    let fail = |error: std::io::Error| error.to_string();
    match command {
        Command::Console { root, dns_address } => {
            runtime()?.block_on(service::run(
                Paths::new(root),
                dns_address,
                true,
                async {
                    let _ = tokio::signal::ctrl_c().await;
                },
                || {},
            ))?;
        }
        Command::Service { root } => {
            scm::run(Box::new(move |stop, ready| {
                runtime()?.block_on(service::run(
                    Paths::new(root),
                    openpath_dns_forwarder::server::DNS_LISTEN_ADDR,
                    false,
                    async {
                        let _ = stop.await;
                    },
                    ready,
                ))
            }))
            .map_err(fail)?;
        }
        Command::InstallService { root } => {
            let executable = std::env::current_exe().map_err(fail)?;
            scm::install(&executable, &root).map_err(fail)?;
        }
        Command::UninstallService => scm::uninstall().map_err(fail)?,
        Command::HealthCheck { .. } | Command::Swap { .. } => {}
    }
    Ok(ExitCode::SUCCESS)
}

#[cfg(not(windows))]
fn run_windows(_command: Command) -> Result<ExitCode, String> {
    Err("this mode only runs on Windows".to_string())
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let command = match parse(&args) {
        Ok(command) => command,
        Err(error) => {
            eprintln!("{error}\n{USAGE}");
            return ExitCode::from(2);
        }
    };
    run(command).unwrap_or_else(|error| {
        eprintln!("openpathd: {error}");
        ExitCode::FAILURE
    })
}
