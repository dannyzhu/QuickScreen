//! Native Windows 10 (2004+) / Windows 11 platform backends.

pub mod display_enum;
pub mod mf_encoder;
pub mod mute_guardian;
pub mod power_monitor;
pub mod vdd_controller;
mod vmware_tools;
pub mod wasapi_audio;
pub mod wgc_capture;
pub mod window_enum;

pub use display_enum::{WinDisplayEnumerator, WindowsMonitorRecord};
pub use mf_encoder::MfVideoEncoder;
pub use mute_guardian::{
    recover_stale_mute_on_startup, run_mute_watchdog, WinMuteGuardian,
};
pub use power_monitor::WinPowerMonitor;
pub use vdd_controller::WinVirtualDisplayBackend;
pub use wasapi_audio::WinAudioCaptureBackend;
pub use wgc_capture::WinScreenCaptureBackend;
pub use window_enum::WinWindowEnumerator;
