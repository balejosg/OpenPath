//! Shared domain logic for the unified OpenPath native host.
//!
//! This crate deliberately contains no OS FFI (`unsafe_code = "forbid"`).
//! Platform specific transports live in `openpath-native-host`.

#![forbid(unsafe_code)]
#![cfg_attr(test, allow(clippy::unwrap_used, clippy::expect_used))]

pub mod activity;
pub mod app_control_catalog;
pub mod captive_portal;
pub mod contract_constants;
pub mod control_plane_valve;
pub mod diagnostics;
pub mod domains;
pub mod ipc_notify;
pub mod overlay;
pub mod policy;
pub mod runtime_dependency;
pub mod time_util;
pub mod whitelist;

/// Build version compiled into the unified host. Sourced from `OpenPath/VERSION`.
pub const OPENPATH_VERSION_RAW: &str = include_str!("../../../../VERSION");

pub fn openpath_version() -> &'static str {
    OPENPATH_VERSION_RAW.trim()
}
