use super::wide;
use crate::network::{order_by_route, parse_name_servers};
use std::net::Ipv4Addr;
use windows_sys::core::GUID;
use windows_sys::Win32::NetworkManagement::IpHelper::{
    ConvertInterfaceLuidToGuid, FreeMibTable, GetIpForwardTable2, MIB_IPFORWARD_TABLE2,
};
use windows_sys::Win32::Networking::WinSock::AF_INET;
use windows_sys::Win32::System::Registry::{
    RegCloseKey, RegEnumKeyExW, RegGetValueW, RegOpenKeyExW, HKEY, HKEY_LOCAL_MACHINE, KEY_READ,
    RRF_RT_REG_SZ,
};

const INTERFACES: &str = r"SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces";

/// DHCP-offered resolvers of the current network, which Windows keeps after the
/// adapter DNS has been pinned to loopback.
pub fn dhcp_resolvers() -> Vec<Ipv4Addr> {
    order_by_route(&interfaces(), &default_route_guids())
}

fn interfaces() -> Vec<(String, Vec<Ipv4Addr>)> {
    let path = wide(INTERFACES.as_ref());
    let mut root: HKEY = std::ptr::null_mut();
    // SAFETY: `path` is NUL-terminated and `root` is valid for writes.
    let opened =
        unsafe { RegOpenKeyExW(HKEY_LOCAL_MACHINE, path.as_ptr(), 0, KEY_READ, &mut root) };
    if opened != 0 {
        return Vec::new();
    }
    let mut found = Vec::new();
    for index in 0.. {
        let mut name = [0u16; 256];
        let mut length = name.len() as u32;
        // SAFETY: `name` has `length` elements; unused out-parameters are null.
        let status = unsafe {
            RegEnumKeyExW(
                root,
                index,
                name.as_mut_ptr(),
                &mut length,
                std::ptr::null(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            )
        };
        if status != 0 {
            break;
        }
        let guid = String::from_utf16_lossy(&name[..length as usize]);
        if let Some(value) = read_string(root, &name, "DhcpNameServer") {
            let addresses = parse_name_servers(&value);
            if !addresses.is_empty() {
                found.push((guid, addresses));
            }
        }
    }
    // SAFETY: `root` was opened above and is closed once.
    unsafe {
        RegCloseKey(root);
    }
    found
}

fn read_string(key: HKEY, subkey: &[u16], value: &str) -> Option<String> {
    let value = wide(value.as_ref());
    let mut data = [0u16; 512];
    let mut bytes = std::mem::size_of_val(&data) as u32;
    // SAFETY: `subkey` and `value` are NUL-terminated; `data` holds `bytes`
    // bytes; RegGetValueW guarantees a terminated string on success.
    let status = unsafe {
        RegGetValueW(
            key,
            subkey.as_ptr(),
            value.as_ptr(),
            RRF_RT_REG_SZ,
            std::ptr::null_mut(),
            data.as_mut_ptr().cast(),
            &mut bytes,
        )
    };
    if status != 0 {
        return None;
    }
    let text = String::from_utf16_lossy(&data[..bytes as usize / 2]);
    Some(text.trim_end_matches('\0').to_string())
}

/// Interfaces owning an IPv4 default route, lowest route metric first.
fn default_route_guids() -> Vec<String> {
    let mut table: *mut MIB_IPFORWARD_TABLE2 = std::ptr::null_mut();
    // SAFETY: `table` is valid for writes and freed below on success.
    if unsafe { GetIpForwardTable2(AF_INET, &mut table) } != 0 || table.is_null() {
        return Vec::new();
    }
    // SAFETY: on success the table holds `NumEntries` contiguous rows.
    let rows = unsafe {
        std::slice::from_raw_parts((*table).Table.as_ptr(), (*table).NumEntries as usize)
    };
    let mut routes: Vec<(u32, String)> = Vec::new();
    for row in rows {
        // SAFETY: the table was requested for AF_INET, so `Ipv4` is the
        // active union member.
        let next_hop = unsafe { row.NextHop.Ipv4.sin_addr.S_un.S_addr };
        if row.DestinationPrefix.PrefixLength != 0 || next_hop == 0 {
            continue;
        }
        let mut guid = GUID::from_u128(0);
        // SAFETY: both pointers are valid for the duration of the call.
        if unsafe { ConvertInterfaceLuidToGuid(&row.InterfaceLuid, &mut guid) } == 0 {
            routes.push((row.Metric, format_guid(&guid)));
        }
    }
    // SAFETY: `table` came from GetIpForwardTable2 and `rows` is no longer used.
    unsafe {
        FreeMibTable(table.cast());
    }
    routes.sort();
    routes.into_iter().map(|(_, guid)| guid).collect()
}

fn format_guid(guid: &GUID) -> String {
    let tail = guid.data4;
    format!(
        "{{{:08X}-{:04X}-{:04X}-{:02X}{:02X}-{:02X}{:02X}{:02X}{:02X}{:02X}{:02X}}}",
        guid.data1,
        guid.data2,
        guid.data3,
        tail[0],
        tail[1],
        tail[2],
        tail[3],
        tail[4],
        tail[5],
        tail[6],
        tail[7]
    )
}
