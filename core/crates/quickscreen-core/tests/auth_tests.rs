use quickscreen_core::auth::{
    compute_pin_hmac, generate_dynamic_pin, generate_nonce, hmac_sha256_hex, validate_pin_format,
    verify_pin_hmac, AuthError,
};

#[test]
fn matches_rfc4231_test_case_2_hmac_sha256_vector() {
    let digest = hmac_sha256_hex(b"Jefe", b"what do ya want for nothing?");
    assert_eq!(
        digest,
        "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
    );
}

#[test]
fn computes_known_pin_hmac_vector_and_rejects_non_4_digit_pins() {
    let mac = compute_pin_hmac("qs-nonce-2026", "4829").expect("valid 4-digit PIN");
    assert_eq!(
        mac,
        "ac2a814217aedbc9d39688047c1ae8fe80e4264ec0071518824437b046decd53"
    );

    assert_eq!(validate_pin_format("0000"), Ok(()));
    assert_eq!(
        compute_pin_hmac("qs-nonce-2026", "123"),
        Err(AuthError::InvalidPinFormat)
    );
    assert_eq!(
        compute_pin_hmac("qs-nonce-2026", "12345"),
        Err(AuthError::InvalidPinFormat)
    );
    assert_eq!(
        compute_pin_hmac("qs-nonce-2026", "12a4"),
        Err(AuthError::InvalidPinFormat)
    );
}

#[test]
fn verifies_pin_hmac_constant_time_and_rejects_tampering() {
    let valid_hex = "ac2a814217aedbc9d39688047c1ae8fe80e4264ec0071518824437b046decd53";
    assert!(verify_pin_hmac("qs-nonce-2026", "4829", valid_hex));
    assert!(verify_pin_hmac(
        "qs-nonce-2026",
        "4829",
        &valid_hex.to_ascii_uppercase()
    ));

    // Wrong PIN, wrong nonce, flipped bit, truncated hex, non-hex
    assert!(!verify_pin_hmac("qs-nonce-2026", "4828", valid_hex));
    assert!(!verify_pin_hmac("other-nonce", "4829", valid_hex));
    assert!(!verify_pin_hmac(
        "qs-nonce-2026",
        "4829",
        "ac2a814217aedbc9d39688047c1ae8fe80e4264ec0071518824437b046decd52"
    ));
    assert!(!verify_pin_hmac("qs-nonce-2026", "4829", "ac2a8142"));
    assert!(!verify_pin_hmac("qs-nonce-2026", "4829", "zzzz"));
}

#[test]
fn generates_unique_nonces_and_valid_4_digit_pins() {
    let n1 = generate_nonce();
    let n2 = generate_nonce();
    assert_eq!(n1.len(), 32);
    assert_eq!(n2.len(), 32);
    assert_ne!(n1, n2);
    assert!(hex::decode(&n1).is_ok());

    let pin = generate_dynamic_pin();
    assert_eq!(validate_pin_format(&pin), Ok(()));
}
