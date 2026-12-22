//! RFC 1035 DNS wire parsing and local response encoding.
//!
//! Forwarded queries and upstream replies are passed through byte-for-byte;
//! this module only parses the header and Question section with strict
//! compression-loop protection (at most 16 jumps, strictly decreasing pointer
//! targets) and builds local synthetic responses (`NXDOMAIN`, `NODATA`,
//! `FORMERR`, `SERVFAIL` and `A` with `TTL=300`).

use std::collections::HashSet;
use std::fmt;

pub const DNS_HEADER_LEN: usize = 12;
pub const MAX_COMPRESSION_JUMPS: usize = 16;
pub const MAX_DNS_NAME_LEN: usize = 255;
pub const SYNTHETIC_A_TTL: u32 = 300;

pub const TYPE_A: u16 = 1;
pub const TYPE_AAAA: u16 = 28;
pub const TYPE_HTTPS: u16 = 65;
pub const TYPE_ANY: u16 = 255;
pub const CLASS_IN: u16 = 1;

pub const RCODE_NOERROR: u8 = 0;
pub const RCODE_FORMERR: u8 = 1;
pub const RCODE_SERVFAIL: u8 = 2;
pub const RCODE_NXDOMAIN: u8 = 3;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WireError {
    TooShort,
    NotAQuery,
    NotAResponse,
    InvalidQuestionCount,
    TruncatedName,
    InvalidLabel,
    InvalidLabelChar,
    TruncatedPointer,
    PointerLoop,
    PointerLimit,
    PointerForward,
    NameTooLong,
    TruncatedQuestion,
    TruncatedRecord,
    IdMismatch,
    QuestionMismatch,
}

impl fmt::Display for WireError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "{self:?}")
    }
}

impl std::error::Error for WireError {}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedQuery {
    pub id: u16,
    pub flags: u16,
    pub qdcount: u16,
    pub arcount: u16,
    pub qname: String,
    pub qtype: u16,
    pub qclass: u16,
    pub question_end: usize,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedReply {
    pub id: u16,
    pub flags: u16,
    pub question_end: usize,
}

impl ParsedReply {
    pub fn rcode(&self) -> u8 {
        (self.flags & 0x000f) as u8
    }

    pub fn is_truncated(&self) -> bool {
        self.flags & 0x0200 != 0
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedQuestion {
    pub qname: String,
    pub qtype: u16,
    pub qclass: u16,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedAnswer {
    pub name: String,
    pub rtype: u16,
    pub class: u16,
    pub ttl: u32,
    pub rdata: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedResponse {
    pub id: u16,
    pub flags: u16,
    pub qdcount: u16,
    pub ancount: u16,
    pub nscount: u16,
    pub arcount: u16,
    pub questions: Vec<ParsedQuestion>,
    pub answers: Vec<ParsedAnswer>,
}

struct ParsedName {
    name: String,
    next_offset: usize,
}

fn read_u16(packet: &[u8], offset: usize) -> Result<u16, WireError> {
    let end = offset.checked_add(2).ok_or(WireError::TruncatedName)?;
    let bytes = packet.get(offset..end).ok_or(WireError::TruncatedName)?;
    Ok(u16::from_be_bytes([bytes[0], bytes[1]]))
}

fn read_u32(packet: &[u8], offset: usize) -> Result<u32, WireError> {
    let end = offset.checked_add(4).ok_or(WireError::TruncatedRecord)?;
    let bytes = packet.get(offset..end).ok_or(WireError::TruncatedRecord)?;
    Ok(u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
}

fn read_name(packet: &[u8], start: usize) -> Result<ParsedName, WireError> {
    if start >= packet.len() {
        return Err(WireError::TruncatedName);
    }
    let mut cursor = start;
    let mut next_offset: Option<usize> = None;
    let mut jumps = 0usize;
    let mut visited = HashSet::new();
    let mut labels: Vec<String> = Vec::new();
    let mut expanded_len = 1usize; // root label

    loop {
        if cursor >= packet.len() {
            return Err(WireError::TruncatedName);
        }
        if !visited.insert(cursor) {
            return Err(WireError::PointerLoop);
        }
        let length = packet[cursor];
        if length == 0 {
            if next_offset.is_none() {
                next_offset = Some(cursor + 1);
            }
            break;
        }
        if length & 0xC0 == 0xC0 {
            if cursor + 1 >= packet.len() {
                return Err(WireError::TruncatedPointer);
            }
            let pointer = ((usize::from(length & 0x3F)) << 8) | usize::from(packet[cursor + 1]);
            jumps += 1;
            if jumps > MAX_COMPRESSION_JUMPS {
                return Err(WireError::PointerLimit);
            }
            if pointer < DNS_HEADER_LEN || pointer >= cursor {
                return Err(WireError::PointerForward);
            }
            if next_offset.is_none() {
                next_offset = Some(cursor + 2);
            }
            cursor = pointer;
            continue;
        }
        if length & 0xC0 != 0 {
            return Err(WireError::InvalidLabel);
        }
        let label_len = usize::from(length);
        if label_len == 0 || label_len > 63 {
            return Err(WireError::InvalidLabel);
        }
        let label_start = cursor + 1;
        let label_end = label_start
            .checked_add(label_len)
            .ok_or(WireError::TruncatedName)?;
        let bytes = packet
            .get(label_start..label_end)
            .ok_or(WireError::TruncatedName)?;
        if !bytes
            .iter()
            .all(|byte| (0x21..=0x7E).contains(byte) && *byte != b'.')
        {
            return Err(WireError::InvalidLabelChar);
        }
        expanded_len = expanded_len
            .checked_add(1 + label_len)
            .ok_or(WireError::NameTooLong)?;
        if expanded_len > MAX_DNS_NAME_LEN {
            return Err(WireError::NameTooLong);
        }
        let label = std::str::from_utf8(bytes)
            .map_err(|_| WireError::InvalidLabelChar)?
            .to_ascii_lowercase();
        labels.push(label);
        cursor = label_end;
    }

    let next_offset = next_offset.ok_or(WireError::TruncatedName)?;
    Ok(ParsedName {
        name: labels.join("."),
        next_offset,
    })
}

/// Parses a DNS query header + Question section. Query packets shorter than
/// 12 bytes or with QR=1, QDCOUNT != 1 or a malformed/looping QNAME fail;
/// callers return FORMERR for >= 12-byte failures and silently drop shorter
/// packets.
pub fn parse_dns_query(packet: &[u8]) -> Result<ParsedQuery, WireError> {
    if packet.len() < DNS_HEADER_LEN {
        return Err(WireError::TooShort);
    }
    let id = read_u16(packet, 0)?;
    let flags = read_u16(packet, 2)?;
    if flags & 0x8000 != 0 {
        return Err(WireError::NotAQuery);
    }
    let qdcount = read_u16(packet, 4)?;
    if qdcount != 1 {
        return Err(WireError::InvalidQuestionCount);
    }
    let arcount = read_u16(packet, 10)?;
    let name = read_name(packet, DNS_HEADER_LEN)?;
    let offset = name.next_offset;
    let question_end = offset.checked_add(4).ok_or(WireError::TruncatedQuestion)?;
    if question_end > packet.len() {
        return Err(WireError::TruncatedQuestion);
    }
    let qtype = read_u16(packet, offset)?;
    let qclass = read_u16(packet, offset + 2)?;
    Ok(ParsedQuery {
        id,
        flags,
        qdcount,
        arcount,
        qname: name.name,
        qtype,
        qclass,
        question_end,
    })
}

/// Validates an upstream reply: at least 12 bytes, QR=1, matching TXID and
/// matching Question section. The rest of the reply is opaque passthrough.
pub fn validate_upstream_reply(query: &[u8], reply: &[u8]) -> Result<ParsedReply, WireError> {
    let parsed_query = parse_dns_query(query)?;
    if reply.len() < DNS_HEADER_LEN {
        return Err(WireError::TooShort);
    }
    let id = read_u16(reply, 0)?;
    let flags = read_u16(reply, 2)?;
    if flags & 0x8000 == 0 {
        return Err(WireError::NotAResponse);
    }
    if id != parsed_query.id {
        return Err(WireError::IdMismatch);
    }
    let qdcount = read_u16(reply, 4)?;
    if qdcount != 1 {
        return Err(WireError::QuestionMismatch);
    }
    let name = read_name(reply, DNS_HEADER_LEN)?;
    let offset = name.next_offset;
    let question_end = offset.checked_add(4).ok_or(WireError::TruncatedQuestion)?;
    if question_end > reply.len() {
        return Err(WireError::TruncatedQuestion);
    }
    let qtype = read_u16(reply, offset)?;
    let qclass = read_u16(reply, offset + 2)?;
    if name.name != parsed_query.qname
        || qtype != parsed_query.qtype
        || qclass != parsed_query.qclass
    {
        return Err(WireError::QuestionMismatch);
    }
    Ok(ParsedReply {
        id,
        flags,
        question_end,
    })
}

/// Whether `reply` is a header-only error answer to `query` (same TXID, QR=1,
/// no Question), as some servers send FORMERR, SERVFAIL or REFUSED.
pub fn is_error_without_question(query: &[u8], reply: &[u8]) -> bool {
    reply.len() >= DNS_HEADER_LEN
        && query.get(..2) == reply.get(..2)
        && reply[2] & 0x80 != 0
        && reply[3] & 0x0f != RCODE_NOERROR
        && reply[4..6] == [0, 0]
}

/// Parses a complete DNS message for tests/diagnostics. Unknown RDATA is
/// kept opaque; names inside RDATA are not interpreted.
pub fn parse_dns_response(packet: &[u8]) -> Result<ParsedResponse, WireError> {
    if packet.len() < DNS_HEADER_LEN {
        return Err(WireError::TooShort);
    }
    let id = read_u16(packet, 0)?;
    let flags = read_u16(packet, 2)?;
    let qdcount = read_u16(packet, 4)?;
    let ancount = read_u16(packet, 6)?;
    let nscount = read_u16(packet, 8)?;
    let arcount = read_u16(packet, 10)?;

    let mut offset = DNS_HEADER_LEN;
    let mut questions = Vec::new();
    for _ in 0..qdcount {
        let name = read_name(packet, offset)?;
        let question_end = name
            .next_offset
            .checked_add(4)
            .ok_or(WireError::TruncatedQuestion)?;
        if question_end > packet.len() {
            return Err(WireError::TruncatedQuestion);
        }
        let qtype = read_u16(packet, name.next_offset)?;
        let qclass = read_u16(packet, name.next_offset + 2)?;
        questions.push(ParsedQuestion {
            qname: name.name,
            qtype,
            qclass,
        });
        offset = question_end;
    }

    let mut answers = Vec::new();
    let answer_count = usize::from(ancount);
    let record_count = answer_count + usize::from(nscount) + usize::from(arcount);
    for index in 0..record_count {
        let name = read_name(packet, offset)?;
        let fixed_start = name.next_offset;
        let fixed_end = fixed_start
            .checked_add(10)
            .ok_or(WireError::TruncatedRecord)?;
        if fixed_end > packet.len() {
            return Err(WireError::TruncatedRecord);
        }
        let rtype = read_u16(packet, fixed_start)?;
        let class = read_u16(packet, fixed_start + 2)?;
        let ttl = read_u32(packet, fixed_start + 4)?;
        let rdlength = usize::from(read_u16(packet, fixed_start + 8)?);
        let rdata_start = fixed_end;
        let rdata_end = rdata_start
            .checked_add(rdlength)
            .ok_or(WireError::TruncatedRecord)?;
        if rdata_end > packet.len() {
            return Err(WireError::TruncatedRecord);
        }
        if index < answer_count {
            answers.push(ParsedAnswer {
                name: name.name,
                rtype,
                class,
                ttl,
                rdata: packet[rdata_start..rdata_end].to_vec(),
            });
        }
        offset = rdata_end;
    }

    Ok(ParsedResponse {
        id,
        flags,
        qdcount,
        ancount,
        nscount,
        arcount,
        questions,
        answers,
    })
}

/// Builds a local response echoing the original query's Question bytes.
pub fn build_local_response(
    query: &[u8],
    question: &ParsedQuery,
    rcode: u8,
    answer: Option<[u8; 4]>,
    authoritative: bool,
) -> Vec<u8> {
    let mut out = Vec::with_capacity(question.question_end + if answer.is_some() { 16 } else { 0 });
    out.extend_from_slice(&question.id.to_be_bytes());
    let mut flags = 0x8000u16 | 0x0080u16 | (question.flags & 0x0100);
    if authoritative {
        flags |= 0x0400;
    }
    flags |= u16::from(rcode) & 0x000f;
    out.extend_from_slice(&flags.to_be_bytes());
    out.extend_from_slice(&1u16.to_be_bytes());
    let answer_count: u16 = if answer.is_some() { 1 } else { 0 };
    out.extend_from_slice(&answer_count.to_be_bytes());
    out.extend_from_slice(&0u16.to_be_bytes());
    out.extend_from_slice(&0u16.to_be_bytes());
    let question_bytes = query
        .get(DNS_HEADER_LEN..question.question_end)
        .unwrap_or(&[]);
    out.extend_from_slice(question_bytes);
    if let Some(ip) = answer {
        out.extend_from_slice(&[0xC0, 0x0C]);
        out.extend_from_slice(&TYPE_A.to_be_bytes());
        out.extend_from_slice(&CLASS_IN.to_be_bytes());
        out.extend_from_slice(&SYNTHETIC_A_TTL.to_be_bytes());
        out.extend_from_slice(&4u16.to_be_bytes());
        out.extend_from_slice(&ip);
    }
    out
}

/// Builds a question-less error response (FORMERR) echoing TXID and RD.
pub fn build_error_response(query: &[u8], rcode: u8) -> Vec<u8> {
    let id = if query.len() >= 2 {
        read_u16(query, 0).unwrap_or(0)
    } else {
        0
    };
    let flags = if query.len() >= 4 {
        read_u16(query, 2).unwrap_or(0)
    } else {
        0
    };
    let response_flags = 0x8000u16 | 0x0080u16 | (flags & 0x0100) | (u16::from(rcode) & 0x000f);
    let mut out = Vec::with_capacity(DNS_HEADER_LEN);
    out.extend_from_slice(&id.to_be_bytes());
    out.extend_from_slice(&response_flags.to_be_bytes());
    out.extend_from_slice(&0u16.to_be_bytes());
    out.extend_from_slice(&0u16.to_be_bytes());
    out.extend_from_slice(&0u16.to_be_bytes());
    out.extend_from_slice(&0u16.to_be_bytes());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn label_query(name: &str, qtype: u16) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(&0x5001u16.to_be_bytes());
        out.extend_from_slice(&0x0100u16.to_be_bytes());
        out.extend_from_slice(&1u16.to_be_bytes());
        out.extend_from_slice(&[0u8; 6]);
        for label in name.split('.') {
            out.push(label.len() as u8);
            out.extend_from_slice(label.as_bytes());
        }
        out.push(0);
        out.extend_from_slice(&qtype.to_be_bytes());
        out.extend_from_slice(&CLASS_IN.to_be_bytes());
        out
    }

    #[test]
    fn parses_query_and_echoes_question_in_local_responses() {
        let query = label_query("Allowed.Example.Test", TYPE_A);
        let parsed = parse_dns_query(&query).unwrap();
        assert_eq!(parsed.qname, "allowed.example.test");
        assert_eq!(parsed.qtype, TYPE_A);
        let response = build_local_response(&query, &parsed, RCODE_NXDOMAIN, None, true);
        let decoded = parse_dns_response(&response).unwrap();
        assert_eq!(decoded.id, parsed.id);
        assert_eq!(decoded.answers.len(), 0);
        assert_eq!(
            response[12..parsed.question_end],
            query[12..parsed.question_end]
        );
    }

    #[test]
    fn rejects_compression_loops_and_long_names() {
        let mut looped = vec![0u8; DNS_HEADER_LEN];
        looped[2..4].copy_from_slice(&0x0100u16.to_be_bytes());
        looped[4..6].copy_from_slice(&1u16.to_be_bytes());
        looped.extend_from_slice(&[0xC0, 0x0C]);
        looped.extend_from_slice(&TYPE_A.to_be_bytes());
        looped.extend_from_slice(&CLASS_IN.to_be_bytes());
        assert!(parse_dns_query(&looped).is_err());

        let mut second = vec![0u8; DNS_HEADER_LEN];
        second[2..4].copy_from_slice(&0x0100u16.to_be_bytes());
        second[4..6].copy_from_slice(&1u16.to_be_bytes());
        second.extend_from_slice(&[0xC0, 0x0E]);
        second.extend_from_slice(&[0xC0, 0x0C]);
        assert!(parse_dns_query(&second).is_err());

        let mut long = vec![0u8; DNS_HEADER_LEN];
        long[2..4].copy_from_slice(&0x0100u16.to_be_bytes());
        long[4..6].copy_from_slice(&1u16.to_be_bytes());
        for _ in 0..5 {
            long.push(63);
            long.extend_from_slice(&[b'a'; 63]);
        }
        long.push(0);
        long.extend_from_slice(&TYPE_A.to_be_bytes());
        long.extend_from_slice(&CLASS_IN.to_be_bytes());
        assert_eq!(parse_dns_query(&long), Err(WireError::NameTooLong));

        let mut bad_label = vec![0u8; DNS_HEADER_LEN];
        bad_label[2..4].copy_from_slice(&0x0100u16.to_be_bytes());
        bad_label[4..6].copy_from_slice(&1u16.to_be_bytes());
        bad_label.extend_from_slice(&[64, b'a', 0]);
        assert_eq!(parse_dns_query(&bad_label), Err(WireError::InvalidLabel));
    }
}
