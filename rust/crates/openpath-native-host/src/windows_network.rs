//! Windows adapter inspection for captive portal detection.
//!
//! FFI only; `unsafe` is scoped here (the crate denies it elsewhere).

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use windows_sys::Win32::Foundation::{ERROR_BUFFER_OVERFLOW, NO_ERROR};
use windows_sys::Win32::NetworkManagement::IpHelper::{
    GetAdaptersAddresses, GAA_FLAG_INCLUDE_GATEWAYS, IF_TYPE_SOFTWARE_LOOPBACK,
    IP_ADAPTER_ADDRESSES_LH,
};
use windows_sys::Win32::NetworkManagement::Ndis::IfOperStatusUp;
use windows_sys::Win32::Networking::WinSock::{
    AF_INET, AF_INET6, AF_UNSPEC, SOCKADDR, SOCKADDR_IN, SOCKADDR_IN6,
};

/// True when a non-loopback adapter is up and has a real gateway. Any API error
/// counts as false.
#[allow(unsafe_code)]
pub fn has_routed_adapter() -> bool {
    let mut size: u32 = 16 * 1024;
    // The required size can grow between calls, hence the bounded retry.
    for _ in 0..4 {
        // u64 elements give the 8-byte alignment IP_ADAPTER_ADDRESSES_LH needs.
        let mut buffer = vec![0u64; (size as usize).div_ceil(std::mem::size_of::<u64>())];
        let head = buffer.as_mut_ptr().cast::<IP_ADAPTER_ADDRESSES_LH>();
        // SAFETY: `head` points to at least `size` writable, aligned bytes and
        // `size` is valid for reads and writes; the reserved pointer is null.
        let status = unsafe {
            GetAdaptersAddresses(
                u32::from(AF_UNSPEC),
                GAA_FLAG_INCLUDE_GATEWAYS,
                std::ptr::null(),
                head,
                &mut size,
            )
        };
        match status {
            // SAFETY: on success `head` starts a list that lives in `buffer`,
            // which outlives this call.
            NO_ERROR => return unsafe { any_routed(head) },
            ERROR_BUFFER_OVERFLOW => {}
            _ => return false,
        }
    }
    false
}

/// # Safety
/// `adapter` must be null or the head of a list filled by `GetAdaptersAddresses`
/// whose buffer is still alive.
#[allow(unsafe_code)]
unsafe fn any_routed(mut adapter: *const IP_ADAPTER_ADDRESSES_LH) -> bool {
    // SAFETY: the caller guarantees every non-null `Next` link and gateway
    // pointer refers to a live entry inside the same buffer.
    while let Some(current) = unsafe { adapter.as_ref() } {
        if current.OperStatus == IfOperStatusUp && current.IfType != IF_TYPE_SOFTWARE_LOOPBACK {
            let mut gateway = current.FirstGatewayAddress;
            // SAFETY: as above.
            while let Some(entry) = unsafe { gateway.as_ref() } {
                // SAFETY: as above, for the entry's socket address.
                if unsafe { ip_of(entry.Address.lpSockaddr) }.is_some_and(is_real_gateway) {
                    return true;
                }
                gateway = entry.Next;
            }
        }
        adapter = current.Next;
    }
    false
}

/// # Safety
/// `address` must be null or point to a socket address matching its family.
#[allow(unsafe_code)]
unsafe fn ip_of(address: *const SOCKADDR) -> Option<IpAddr> {
    // SAFETY: the caller guarantees a non-null pointer is a valid SOCKADDR.
    let family = unsafe { address.as_ref() }?.sa_family;
    match family {
        AF_INET => {
            // SAFETY: AF_INET addresses are SOCKADDR_IN; read without assuming alignment.
            let v4 = unsafe { address.cast::<SOCKADDR_IN>().read_unaligned() };
            // SAFETY: every bit pattern of the address union is a valid u32,
            // stored in network byte order.
            let bits = unsafe { v4.sin_addr.S_un.S_addr };
            Some(IpAddr::V4(Ipv4Addr::from(bits.to_ne_bytes())))
        }
        AF_INET6 => {
            // SAFETY: AF_INET6 addresses are SOCKADDR_IN6; read without assuming alignment.
            let v6 = unsafe { address.cast::<SOCKADDR_IN6>().read_unaligned() };
            // SAFETY: every bit pattern of the address union is a valid byte array.
            let bytes = unsafe { v6.sin6_addr.u.Byte };
            Some(IpAddr::V6(Ipv6Addr::from(bytes)))
        }
        _ => None,
    }
}

fn is_real_gateway(gateway: IpAddr) -> bool {
    !gateway.is_unspecified() && !gateway.is_loopback()
}
