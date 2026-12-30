//! Windows adapter inspection for captive portal detection.
//!
//! FFI only; `unsafe` is scoped here (the crate denies it elsewhere).

use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use windows_sys::Win32::Foundation::{ERROR_BUFFER_OVERFLOW, ERROR_MORE_DATA, NO_ERROR};
use windows_sys::Win32::NetworkManagement::IpHelper::{
    GetAdaptersAddresses, GAA_FLAG_INCLUDE_GATEWAYS, IF_TYPE_SOFTWARE_LOOPBACK,
    IP_ADAPTER_ADDRESSES_LH,
};
use windows_sys::Win32::NetworkManagement::Ndis::{
    IfOperStatusDown, IfOperStatusNotPresent, IfOperStatusUp,
};
use windows_sys::Win32::Networking::WinSock::{
    AF_INET, AF_INET6, AF_UNSPEC, SOCKADDR, SOCKADDR_IN, SOCKADDR_IN6,
};
use windows_sys::Win32::System::SystemInformation::{
    ComputerNameDnsFullyQualified, ComputerNameDnsHostname, ComputerNameNetBIOS,
    GetComputerNameExW, GetSystemWindowsDirectoryW,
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

/// Returns all unicast IPv4/IPv6 addresses assigned to adapters that are not
/// down or absent. Any API error returns an empty list.
#[allow(unsafe_code)]
pub fn local_unicast_ips() -> Vec<IpAddr> {
    let mut size: u32 = 16 * 1024;
    for _ in 0..4 {
        let mut buffer = vec![0u64; (size as usize).div_ceil(std::mem::size_of::<u64>())];
        let head = buffer.as_mut_ptr().cast::<IP_ADAPTER_ADDRESSES_LH>();
        // SAFETY: `head` points to at least `size` writable, aligned bytes and
        // `size` is valid for reads and writes; reserved pointer is null.
        let status = unsafe {
            GetAdaptersAddresses(u32::from(AF_UNSPEC), 0, std::ptr::null(), head, &mut size)
        };
        match status {
            // SAFETY: on success `head` starts a list living inside `buffer`.
            NO_ERROR => return unsafe { collect_unicast_ips(head) },
            ERROR_BUFFER_OVERFLOW => {}
            _ => return Vec::new(),
        }
    }
    Vec::new()
}

/// # Safety
/// `adapter` must be null or the head of a list filled by `GetAdaptersAddresses`
/// whose buffer is still alive.
#[allow(unsafe_code)]
unsafe fn collect_unicast_ips(mut adapter: *const IP_ADAPTER_ADDRESSES_LH) -> Vec<IpAddr> {
    let mut ips = Vec::new();
    // SAFETY: caller guarantees every linked node lives in the same buffer.
    while let Some(current) = unsafe { adapter.as_ref() } {
        if current.OperStatus != IfOperStatusDown && current.OperStatus != IfOperStatusNotPresent {
            let mut unicast = current.FirstUnicastAddress;
            // SAFETY: as above.
            while let Some(entry) = unsafe { unicast.as_ref() } {
                // SAFETY: as above, for the entry's socket address.
                if let Some(ip) = unsafe { ip_of(entry.Address.lpSockaddr) } {
                    ips.push(ip);
                }
                unicast = entry.Next;
            }
        }
        adapter = current.Next;
    }
    ips
}

#[allow(unsafe_code)]
fn read_computer_name(format: i32) -> Option<String> {
    let mut size: u32 = 260;
    for _ in 0..3 {
        let mut buffer = vec![0u16; size as usize];
        // SAFETY: `buffer` holds `size` writable UTF-16 code units and
        // `size` is valid for reads and writes.
        let ok = unsafe { GetComputerNameExW(format, buffer.as_mut_ptr(), &mut size) };
        if ok != 0 {
            let text = String::from_utf16_lossy(&buffer[..(size as usize).min(buffer.len())]);
            let trimmed = text.trim();
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
            return None;
        }
        // SAFETY: retrieves thread-local last error set by `GetComputerNameExW`.
        if unsafe { windows_sys::Win32::Foundation::GetLastError() } == ERROR_MORE_DATA {
            size = size.saturating_add(1);
            continue;
        }
        break;
    }
    None
}

/// Returns the NetBIOS computer name, matching the historical `COMPUTERNAME` value.
pub fn netbios_computer_name() -> Option<String> {
    read_computer_name(ComputerNameNetBIOS)
}

/// Returns the local machine DNS hostname, FQDN, and NetBIOS name.
pub fn local_computer_names() -> Vec<String> {
    let mut names = Vec::new();
    for format in [
        ComputerNameDnsHostname,
        ComputerNameDnsFullyQualified,
        ComputerNameNetBIOS,
    ] {
        if let Some(name) = read_computer_name(format) {
            names.push(name);
        }
    }
    names
}

/// Returns the system Windows directory reported by the system API
/// (`GetSystemWindowsDirectoryW`, not the per-user Terminal Server folder).
#[allow(unsafe_code)]
pub fn windows_directory() -> String {
    let mut buffer = vec![0u16; 260];
    // SAFETY: `buffer` is writable for `buffer.len()` UTF-16 code units.
    let length = unsafe { GetSystemWindowsDirectoryW(buffer.as_mut_ptr(), buffer.len() as u32) };
    if length == 0 || length as usize >= buffer.len() {
        return r"C:\Windows".to_string();
    }
    let text = String::from_utf16_lossy(&buffer[..length as usize]);
    if text.trim().is_empty() {
        r"C:\Windows".to_string()
    } else {
        text
    }
}
