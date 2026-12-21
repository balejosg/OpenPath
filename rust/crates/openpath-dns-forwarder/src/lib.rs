//! Phase 2A DNS policy engine and loopback forwarder (`127.0.0.1:53` UDP/TCP).
//!
//! Pure wire parsing, policy decisions and sslip synthesis live in this crate
//! with zero `unsafe`; platform cache flushing is injected through
//! [`server::DnsCacheFlusher`].

#![forbid(unsafe_code)]
#![cfg_attr(test, allow(clippy::unwrap_used, clippy::expect_used))]

pub mod policy;
pub mod server;
pub mod sslip;
pub mod wire;

pub use policy::{
    Decision, DnsFailureMode, DnsPolicyConfig, DnsPolicySnapshot, PolicyMode, PortalMarkerMode,
    UpstreamGroup,
};
pub use server::{DnsCacheFlusher, DnsServer, NoopDnsCacheFlusher};
