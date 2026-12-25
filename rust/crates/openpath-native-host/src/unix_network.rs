//! Unix adapter and hostname inspection for self-host blocking.
//!
//! FFI only; `unsafe` is scoped here (the crate denies it elsewhere).

use std::ffi::CStr;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::ptr;

struct IfAddrsGuard(*mut libc::ifaddrs);

impl Drop for IfAddrsGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: `self.0` was populated by a successful `libc::getifaddrs` call
            // and has not been freed yet.
            #[allow(unsafe_code)]
            unsafe {
                libc::freeifaddrs(self.0);
            }
        }
    }
}

/// Returns all unicast IPv4/IPv6 addresses assigned to interfaces that are up.
#[allow(unsafe_code)]
pub fn local_unicast_ips() -> Vec<IpAddr> {
    let mut head: *mut libc::ifaddrs = ptr::null_mut();
    // SAFETY: `head` is a valid writable pointer to receive the linked list.
    if unsafe { libc::getifaddrs(&mut head) } != 0 || head.is_null() {
        return Vec::new();
    }
    let _guard = IfAddrsGuard(head);
    let mut ips = Vec::new();
    let mut current: *const libc::ifaddrs = head;
    // SAFETY: every non-null `ifa_next` pointer remains valid until `_guard` drops.
    while let Some(entry) = unsafe { current.as_ref() } {
        if (entry.ifa_flags & libc::IFF_UP as u32) != 0 {
            if let Some(ip) = unsafe { ip_of(entry.ifa_addr) } {
                ips.push(ip);
            }
        }
        current = entry.ifa_next;
    }
    ips
}

/// Returns the local machine hostnames from `/proc` / env and `gethostname`.
#[allow(unsafe_code)]
pub fn local_computer_names() -> Vec<String> {
    let mut names = vec![crate::platform::hostname()];
    let mut buf = [0u8; 256];
    // SAFETY: `buf` is writable for `buf.len() - 1` bytes, leaving a trailing NUL.
    if unsafe { libc::gethostname(buf.as_mut_ptr().cast::<libc::c_char>(), buf.len() - 1) } == 0 {
        // SAFETY: `buf` always ends with a NUL byte.
        if let Ok(text) = unsafe { CStr::from_ptr(buf.as_ptr().cast::<libc::c_char>()) }.to_str() {
            let trimmed = text.trim();
            if !trimmed.is_empty() {
                names.push(trimmed.to_string());
            }
        }
    }
    names
}

/// # Safety
/// `address` must be null or point to a valid `sockaddr` matching `sa_family`.
#[allow(unsafe_code)]
unsafe fn ip_of(address: *const libc::sockaddr) -> Option<IpAddr> {
    // SAFETY: caller guarantees non-null `address` is a readable `sockaddr`.
    let family = i32::from(unsafe { address.as_ref() }?.sa_family);
    match family {
        libc::AF_INET => {
            // SAFETY: `AF_INET` addresses are `sockaddr_in`; read unaligned.
            let v4 = unsafe { address.cast::<libc::sockaddr_in>().read_unaligned() };
            Some(IpAddr::V4(Ipv4Addr::from(v4.sin_addr.s_addr.to_ne_bytes())))
        }
        libc::AF_INET6 => {
            // SAFETY: `AF_INET6` addresses are `sockaddr_in6`; read unaligned.
            let v6 = unsafe { address.cast::<libc::sockaddr_in6>().read_unaligned() };
            Some(IpAddr::V6(Ipv6Addr::from(v6.sin6_addr.s6_addr)))
        }
        _ => None,
    }
}
