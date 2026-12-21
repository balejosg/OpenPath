//! Pure sslip.io IPv4 extractor.
//!
//! Matches `Resolve-SslipIpv4Address` in `AcrylicHostsModel.ps1`:
//! `(?i)(?:^|\.)(?<ip>\d{1,3}(?:[.-]\d{1,3}){3})\.sslip\.io$`.
//! This function only extracts the embedded address; policy decides whether
//! the name is allowed and whether it is synthesized or forwarded.

use std::net::Ipv4Addr;

fn parse_four_groups(value: &str) -> Option<[u8; 4]> {
    let bytes = value.as_bytes();
    let mut position = 0usize;
    let mut octets = [0u8; 4];
    for (index, octet_slot) in octets.iter_mut().enumerate() {
        let start = position;
        while position < bytes.len() && bytes[position].is_ascii_digit() {
            position += 1;
        }
        let digits = &value[start..position];
        if digits.is_empty() || digits.len() > 3 {
            return None;
        }
        let octet = digits.parse::<u16>().ok()?;
        if octet > 255 {
            return None;
        }
        *octet_slot = octet as u8;
        if index < 3 {
            if position >= bytes.len() || !matches!(bytes[position], b'.' | b'-') {
                return None;
            }
            position += 1;
        } else if position != bytes.len() {
            return None;
        }
    }
    Some(octets)
}

/// Returns the IPv4 address encoded by an `*.sslip.io` name, if any.
pub fn extract_ipv4(domain: &str) -> Option<Ipv4Addr> {
    let normalized = domain.trim().trim_end_matches('.').to_ascii_lowercase();
    let prefix = normalized.strip_suffix(".sslip.io")?;
    if prefix.is_empty() {
        return None;
    }
    let bytes = prefix.as_bytes();
    for (index, byte) in bytes.iter().enumerate() {
        if !byte.is_ascii_digit() {
            continue;
        }
        if index > 0 && bytes[index - 1] != b'.' {
            continue;
        }
        if let Some(octets) = parse_four_groups(&prefix[index..]) {
            return Some(Ipv4Addr::new(octets[0], octets[1], octets[2], octets[3]));
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dotted_and_dashed_forms() {
        assert_eq!(
            extract_ipv4("203.0.113.10.sslip.io"),
            Some(Ipv4Addr::new(203, 0, 113, 10))
        );
        assert_eq!(
            extract_ipv4("sub.198-51-100-20.sslip.io"),
            Some(Ipv4Addr::new(198, 51, 100, 20))
        );
        assert_eq!(
            extract_ipv4("request-domain-ed8c931d.127.0.0.1.sslip.io"),
            Some(Ipv4Addr::new(127, 0, 0, 1))
        );
        assert_eq!(
            extract_ipv4("sub.198.51.100.20.sslip.io"),
            Some(Ipv4Addr::new(198, 51, 100, 20))
        );
    }

    #[test]
    fn rejects_prefix_attached_octets_and_invalid_values() {
        assert_eq!(extract_ipv4("prefix-203-0-113-30.sslip.io"), None);
        assert_eq!(extract_ipv4("child.prefix-203-0-113-30.sslip.io"), None);
        assert_eq!(extract_ipv4("999.0.0.1.sslip.io"), None);
        assert_eq!(extract_ipv4("203.0.113.1000.sslip.io"), None);
        assert_eq!(extract_ipv4("sslip.io"), None);
        assert_eq!(extract_ipv4("example.com"), None);
        assert_eq!(extract_ipv4("203.0.113.10.sslip.io.example.com"), None);
    }

    #[test]
    fn matches_dot_boundary_before_trailing_quartet() {
        assert_eq!(
            extract_ipv4("1.2.3.4.5.sslip.io"),
            Some(Ipv4Addr::new(2, 3, 4, 5))
        );
        assert_eq!(
            extract_ipv4("203.0.113.10.sslip.io."),
            Some(Ipv4Addr::new(203, 0, 113, 10))
        );
    }
}
