use std::net::{Ipv4Addr, SocketAddrV4};
use thiserror::Error;

use crate::DEFAULT_CONTROL_PORT;

const CROCKFORD_ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum QuickCodeError {
    #[error("IPv4 address {0} is not in a supported private LAN subnet")]
    UnsupportedSubnet(Ipv4Addr),
    #[error("port {0} cannot be encoded in quick-connect code for this subnet")]
    UnsupportedPort(u16),
    #[error("invalid quick-connect code length")]
    InvalidLength,
    #[error("invalid Crockford Base32 character '{0}'")]
    InvalidCharacter(char),
    #[error("quick-connect code checksum mismatch")]
    ChecksumMismatch,
    #[error("reserved subnet type in quick-connect code")]
    ReservedSubnetType,
    #[error("invalid target address '{0}'")]
    InvalidTarget(String),
}

fn checksum4(payload26: u32) -> u32 {
    let mut acc = 0u32;
    for shift in (0..=24).step_by(4) {
        acc ^= (payload26 >> shift) & 0xF;
    }
    acc & 0xF
}

fn crockford_val(ch: char) -> Result<u32, QuickCodeError> {
    let normalized = match ch.to_ascii_uppercase() {
        'O' => '0',
        'I' | 'L' => '1',
        other => other,
    };
    CROCKFORD_ALPHABET
        .iter()
        .position(|&b| b as char == normalized)
        .map(|i| i as u32)
        .ok_or(QuickCodeError::InvalidCharacter(ch))
}

pub fn encode_quick_code(ip: Ipv4Addr, port: u16) -> Result<String, QuickCodeError> {
    let [o0, o1, o2, o3] = ip.octets();
    let payload26 = match (o0, o1) {
        (192, 168) => {
            if port < DEFAULT_CONTROL_PORT || port > DEFAULT_CONTROL_PORT.saturating_add(255) {
                return Err(QuickCodeError::UnsupportedPort(port));
            }
            let port_offset = u32::from(port - DEFAULT_CONTROL_PORT) & 0xFF;
            (port_offset << 16) | (u32::from(o2) << 8) | u32::from(o3)
        }
        (10, a) => {
            if port != DEFAULT_CONTROL_PORT {
                return Err(QuickCodeError::UnsupportedPort(port));
            }
            (1u32 << 24) | (u32::from(a) << 16) | (u32::from(o2) << 8) | u32::from(o3)
        }
        (172, second) if (16..=31).contains(&second) => {
            if port != DEFAULT_CONTROL_PORT {
                return Err(QuickCodeError::UnsupportedPort(port));
            }
            let x = u32::from(second - 16) & 0xF;
            (2u32 << 24) | (x << 16) | (u32::from(o2) << 8) | u32::from(o3)
        }
        _ => return Err(QuickCodeError::UnsupportedSubnet(ip)),
    };

    let val30 = (payload26 << 4) | checksum4(payload26);
    let mut chars = [0u8; 6];
    for (idx, slot) in chars.iter_mut().enumerate() {
        let shift = 25 - (idx * 5);
        *slot = CROCKFORD_ALPHABET[((val30 >> shift) & 0x1F) as usize];
    }

    Ok(format!(
        "{}-{}",
        std::str::from_utf8(&chars[0..3]).unwrap(),
        std::str::from_utf8(&chars[3..6]).unwrap()
    ))
}

pub fn decode_quick_code(code: &str) -> Result<SocketAddrV4, QuickCodeError> {
    let cleaned: Vec<char> = code
        .chars()
        .filter(|c| !c.is_ascii_whitespace() && *c != '-')
        .collect();
    if cleaned.len() != 6 {
        return Err(QuickCodeError::InvalidLength);
    }

    let mut val30 = 0u32;
    for ch in cleaned {
        val30 = (val30 << 5) | crockford_val(ch)?;
    }

    let payload26 = val30 >> 4;
    let csum = val30 & 0xF;
    if csum != checksum4(payload26) {
        return Err(QuickCodeError::ChecksumMismatch);
    }

    let subnet_type = (payload26 >> 24) & 0x3;
    match subnet_type {
        0 => {
            let port_offset = ((payload26 >> 16) & 0xFF) as u16;
            let a = ((payload26 >> 8) & 0xFF) as u8;
            let b = (payload26 & 0xFF) as u8;
            Ok(SocketAddrV4::new(
                Ipv4Addr::new(192, 168, a, b),
                DEFAULT_CONTROL_PORT + port_offset,
            ))
        }
        1 => {
            let a = ((payload26 >> 16) & 0xFF) as u8;
            let b = ((payload26 >> 8) & 0xFF) as u8;
            let c = (payload26 & 0xFF) as u8;
            Ok(SocketAddrV4::new(
                Ipv4Addr::new(10, a, b, c),
                DEFAULT_CONTROL_PORT,
            ))
        }
        2 => {
            let x = ((payload26 >> 16) & 0xF) as u8;
            let a = ((payload26 >> 8) & 0xFF) as u8;
            let b = (payload26 & 0xFF) as u8;
            Ok(SocketAddrV4::new(
                Ipv4Addr::new(172, 16 + x, a, b),
                DEFAULT_CONTROL_PORT,
            ))
        }
        _ => Err(QuickCodeError::ReservedSubnetType),
    }
}

pub fn parse_connect_target(input: &str) -> Result<SocketAddrV4, QuickCodeError> {
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return Err(QuickCodeError::InvalidTarget(input.to_string()));
    }

    if let Ok(sock) = trimmed.parse::<SocketAddrV4>() {
        return Ok(sock);
    }

    if let Ok(ip) = trimmed.parse::<Ipv4Addr>() {
        return Ok(SocketAddrV4::new(ip, DEFAULT_CONTROL_PORT));
    }

    decode_quick_code(trimmed)
}
