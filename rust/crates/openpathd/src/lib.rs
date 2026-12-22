//! `openpathd`: the Windows agent service that serves loopback DNS, applies the
//! runtime-dependency queue and listens on the agent control pipe.
//!
//! All OS FFI lives under [`ffi`]; every other module is safe Rust and runs
//! (and is tested) on Linux too.

#![cfg_attr(test, allow(clippy::unwrap_used, clippy::expect_used))]

pub mod cli;
#[cfg(windows)]
pub mod ffi;
pub mod files;
pub mod health;
pub mod ipc_protocol;
pub mod locks;
pub mod log;
pub mod network;
pub mod policy_loader;
pub mod queue_drainer;
pub mod runtime;
pub mod security;
pub mod self_swap;
#[cfg(windows)]
pub mod service;
pub mod watch;
