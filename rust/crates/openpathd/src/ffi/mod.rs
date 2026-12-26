//! Every `unsafe` block of the service. Each submodule is a thin safe wrapper
//! over one Win32 area.

#![allow(unsafe_code)]

pub mod clock;
pub mod dir_watch;
pub mod dns_cache;
pub mod file_acl;
pub mod file_lock;
pub mod network;
pub mod pipe_dacl;
pub mod scm;
mod security;

/// NUL-terminated UTF-16.
pub(crate) fn wide(text: &std::ffi::OsStr) -> Vec<u16> {
    use std::os::windows::ffi::OsStrExt;
    text.encode_wide().chain(std::iter::once(0)).collect()
}
