use hmac::{Hmac, Mac};
use rand::Rng;
use sha2::Sha256;
use subtle::ConstantTimeEq;
use thiserror::Error;

type HmacSha256 = Hmac<Sha256>;

#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum AuthError {
    #[error("PIN must be exactly 4 ASCII digits")]
    InvalidPinFormat,
}

pub fn validate_pin_format(pin: &str) -> Result<(), AuthError> {
    if pin.len() == 4 && pin.bytes().all(|b| b.is_ascii_digit()) {
        Ok(())
    } else {
        Err(AuthError::InvalidPinFormat)
    }
}

pub fn hmac_sha256_bytes(key: &[u8], msg: &[u8]) -> [u8; 32] {
    let mut mac = HmacSha256::new_from_slice(key).expect("HMAC accepts keys of any length");
    mac.update(msg);
    let result = mac.finalize().into_bytes();
    let mut out = [0u8; 32];
    out.copy_from_slice(&result);
    out
}

pub fn hmac_sha256_hex(key: &[u8], msg: &[u8]) -> String {
    hex::encode(hmac_sha256_bytes(key, msg))
}

pub fn compute_pin_hmac(nonce: &str, pin: &str) -> Result<String, AuthError> {
    validate_pin_format(pin)?;
    Ok(hmac_sha256_hex(nonce.as_bytes(), pin.as_bytes()))
}

pub fn verify_pin_hmac(nonce: &str, expected_pin: &str, provided_hmac_hex: &str) -> bool {
    if validate_pin_format(expected_pin).is_err() {
        return false;
    }
    let provided = match hex::decode(provided_hmac_hex.trim()) {
        Ok(bytes) if bytes.len() == 32 => bytes,
        _ => return false,
    };
    let expected = hmac_sha256_bytes(nonce.as_bytes(), expected_pin.as_bytes());
    bool::from(expected.ct_eq(&provided[..]))
}

pub fn generate_nonce() -> String {
    let mut bytes = [0u8; 16];
    rand::thread_rng().fill(&mut bytes);
    hex::encode(bytes)
}

pub fn generate_dynamic_pin() -> String {
    let code: u16 = rand::thread_rng().gen_range(0..10000);
    format!("{code:04}")
}
