use std::net::{Ipv4Addr, SocketAddrV4};

use quickscreen_core::quick_code::{
    decode_quick_code, encode_quick_code, parse_connect_target, QuickCodeError,
};
use quickscreen_core::DEFAULT_CONTROL_PORT;

#[test]
fn encodes_and_decodes_192_168_default_port_known_vector() {
    let ip = Ipv4Addr::new(192, 168, 1, 88);
    let code =
        encode_quick_code(ip, DEFAULT_CONTROL_PORT).expect("192.168.1.88:9870 should encode");
    assert_eq!(code, "000-5CC");

    let decoded = decode_quick_code(&code).expect("000-5CC should decode");
    assert_eq!(decoded, SocketAddrV4::new(ip, DEFAULT_CONTROL_PORT));
}

#[test]
fn encodes_and_decodes_192_168_with_port_offset() {
    let ip = Ipv4Addr::new(192, 168, 10, 42);
    let code = encode_quick_code(ip, 9875).expect("192.168.10.42:9875 should encode");
    assert_eq!(code, "051-8N7");

    let decoded = decode_quick_code(&code).expect("051-8N7 should decode");
    assert_eq!(decoded, SocketAddrV4::new(ip, 9875));
}

#[test]
fn encodes_and_decodes_10_subnet_known_vector() {
    let ip = Ipv4Addr::new(10, 20, 3, 45);
    let code = encode_quick_code(ip, DEFAULT_CONTROL_PORT).expect("10.20.3.45 should encode");
    assert_eq!(code, "8M0-CPR");

    let decoded = decode_quick_code(&code).expect("8M0-CPR should decode");
    assert_eq!(decoded, SocketAddrV4::new(ip, DEFAULT_CONTROL_PORT));
}

#[test]
fn encodes_and_decodes_172_16_subnet_known_vector() {
    let ip = Ipv4Addr::new(172, 19, 4, 100);
    let code = encode_quick_code(ip, DEFAULT_CONTROL_PORT).expect("172.19.4.100 should encode");
    assert_eq!(code, "G30-HJ7");

    let decoded = decode_quick_code(&code).expect("G30-HJ7 should decode");
    assert_eq!(decoded, SocketAddrV4::new(ip, DEFAULT_CONTROL_PORT));
}

#[test]
fn decodes_crockford_ambiguous_characters_and_case_insensitivity() {
    // 'O' -> '0', lowercase, missing dash
    let decoded = decode_quick_code("ooo5cc").expect("ooo5cc should normalize to 000-5CC");
    assert_eq!(
        decoded,
        SocketAddrV4::new(Ipv4Addr::new(192, 168, 1, 88), DEFAULT_CONTROL_PORT)
    );

    // 'I' and 'L' -> '1' (051-8N7 -> o5i-8n7 and O5L8N7)
    let decoded_il = decode_quick_code("o5l8n7").expect("o5l8n7 should normalize to 051-8N7");
    assert_eq!(
        decoded_il,
        SocketAddrV4::new(Ipv4Addr::new(192, 168, 10, 42), 9875)
    );
}

#[test]
fn rejects_checksum_mismatch_and_reserved_subnet() {
    assert_eq!(
        decode_quick_code("000-5CD"),
        Err(QuickCodeError::ChecksumMismatch)
    );

    // subnet_type = 3 (payload26 = 0x3000000, checksum4 = 3, val30 = 0x30000003 -> R00-003)
    assert_eq!(
        decode_quick_code("R00-003"),
        Err(QuickCodeError::ReservedSubnetType)
    );

    assert_eq!(
        encode_quick_code(Ipv4Addr::new(8, 8, 8, 8), DEFAULT_CONTROL_PORT),
        Err(QuickCodeError::UnsupportedSubnet(Ipv4Addr::new(8, 8, 8, 8)))
    );
}

#[test]
fn parses_quick_code_and_direct_ip_and_ip_port_fallbacks() {
    assert_eq!(
        parse_connect_target("000-5CC").unwrap(),
        SocketAddrV4::new(Ipv4Addr::new(192, 168, 1, 88), DEFAULT_CONTROL_PORT)
    );
    assert_eq!(
        parse_connect_target("192.168.1.88").unwrap(),
        SocketAddrV4::new(Ipv4Addr::new(192, 168, 1, 88), DEFAULT_CONTROL_PORT)
    );
    assert_eq!(
        parse_connect_target("10.20.3.45:9899").unwrap(),
        SocketAddrV4::new(Ipv4Addr::new(10, 20, 3, 45), 9899)
    );
    assert!(parse_connect_target("not-a-valid-target").is_err());
}
