//! Selection of the DHCP resolvers kept in the registry, ordered as
//! `Get-OpenPathCaptivePortalDhcpNameServerCandidates` orders them.

use std::net::Ipv4Addr;

/// Parses a `DhcpNameServer` value.
pub fn parse_name_servers(value: &str) -> Vec<Ipv4Addr> {
    value
        .split(|c: char| c == ',' || c.is_whitespace())
        .filter_map(|item| item.trim().parse::<Ipv4Addr>().ok())
        .filter(|address| !address.is_loopback() && !address.is_unspecified())
        .collect()
}

/// Resolvers of the default-route interfaces (GUIDs ordered by metric), without
/// duplicates. The registry also keeps those of networks the machine has left,
/// on interfaces without a default route: they are not part of this network.
pub fn order_by_route(
    interfaces: &[(String, Vec<Ipv4Addr>)],
    route_guids: &[String],
) -> Vec<Ipv4Addr> {
    let routed = route_guids.iter().flat_map(|guid| {
        interfaces
            .iter()
            .filter(move |(name, _)| name.eq_ignore_ascii_case(guid))
    });
    let mut ordered = Vec::new();
    for (_, addresses) in routed {
        for address in addresses {
            if !ordered.contains(address) {
                ordered.push(*address);
            }
        }
    }
    ordered
}
