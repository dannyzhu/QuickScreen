pub const DEFAULT_CONTROL_PORT: u16 = 9870;
pub const DEFAULT_MEDIA_UDP_PORT: u16 = 9871;

#[cfg(any(target_os = "android", test))]
mod alac;
pub mod auth;
pub mod diagnostics;
pub mod discovery;
pub mod ffi;
pub mod media;
pub mod performance;
pub mod quality;
pub mod quick_code;
pub mod session;
pub mod tls;
pub mod video_policy;
