pub const DEFAULT_CONTROL_PORT: u16 = 9870;
pub const DEFAULT_MEDIA_UDP_PORT: u16 = 9871;

#[cfg(any(target_os = "android", test))]
mod alac;
pub mod auth;
pub mod discovery;
pub mod ffi;
pub mod media;
pub mod quick_code;
pub mod session;
pub mod tls;
