//! `quickscreen-win-sys`: Native Windows 10 (2004+) / Windows 11 capture, hardware encoding,
//! WASAPI audio + crash-safe mute guardian, `IddCx` virtual display + 16:9 mode control,
//! monitor/window enumeration, power/lock monitoring, and deterministic non-Windows host
//! preview & test backends.

#[cfg(any(windows, test))]
mod load_control;
pub mod mock_backends;
pub mod mute_state;
pub mod nal_annexb;
pub mod png_encode;
pub mod vdd_protocol;

#[cfg(any(windows, test))]
mod vmware;

#[cfg(windows)]
pub mod win;

use std::sync::Arc;

use quickscreen_win_kit::{
    AudioCaptureBackend, DisplayEnumeratorBackend, ScreenCaptureBackend, SessionMediaClock,
    SystemPowerMonitor, VirtualDisplayBackend, WindowEnumeratorBackend,
};

/// Platform-selected bundle of all system backends implementing `quickscreen-win-kit` traits.
pub struct PlatformSystemBackends {
    pub clock: SessionMediaClock,
    pub display_enumerator: Arc<dyn DisplayEnumeratorBackend>,
    pub window_enumerator: Arc<dyn WindowEnumeratorBackend>,
    pub screen_capture: Arc<dyn ScreenCaptureBackend>,
    pub audio_capture: Arc<dyn AudioCaptureBackend>,
    pub virtual_display: Arc<dyn VirtualDisplayBackend>,
    pub power_monitor: Arc<dyn SystemPowerMonitor>,
}

impl PlatformSystemBackends {
    /// Creates the default system backends for the current OS:
    /// - On Windows: real WGC + Media Foundation + WASAPI + MuteGuardian + IddCx VDD + Win32 power monitor.
    /// - On non-Windows hosts (macOS/Linux): deterministic preview/test backends.
    pub fn native_default(clock: SessionMediaClock) -> Self {
        #[cfg(windows)]
        {
            Self {
                display_enumerator: Arc::new(win::WinDisplayEnumerator::new()),
                window_enumerator: Arc::new(win::WinWindowEnumerator::new()),
                screen_capture: Arc::new(win::WinScreenCaptureBackend::new(clock.clone())),
                audio_capture: Arc::new(win::WinAudioCaptureBackend::new(clock.clone())),
                virtual_display: Arc::new(win::WinVirtualDisplayBackend::new()),
                power_monitor: Arc::new(win::WinPowerMonitor::new()),
                clock,
            }
        }
        #[cfg(not(windows))]
        {
            Self::mock_preview(clock)
        }
    }

    /// Creates deterministic host preview / E2E mock backends on any OS.
    pub fn mock_preview(clock: SessionMediaClock) -> Self {
        Self {
            display_enumerator: Arc::new(mock_backends::MockDisplayEnumerator::new()),
            window_enumerator: Arc::new(mock_backends::MockWindowEnumerator::new()),
            screen_capture: Arc::new(mock_backends::MockScreenCaptureBackend::new(clock.clone())),
            audio_capture: Arc::new(mock_backends::MockAudioCaptureBackend::new(clock.clone())),
            virtual_display: Arc::new(mock_backends::MockVirtualDisplayBackend::installed()),
            power_monitor: Arc::new(mock_backends::MockPowerMonitor::new()),
            clock,
        }
    }
}

/// Runs the `--restore-mute-watchdog <parent_pid>` helper mode on Windows (no-op on non-Windows).
pub fn run_mute_watchdog(parent_pid: u32) {
    #[cfg(windows)]
    {
        win::run_mute_watchdog(parent_pid);
    }
    #[cfg(not(windows))]
    {
        let _ = parent_pid;
    }
}

/// Recovers any stale `mute_guard.json` left by a crashed process on startup.
pub fn recover_stale_mute_on_startup() -> Result<mute_state::MuteRecoveryOutcome, String> {
    #[cfg(windows)]
    {
        win::recover_stale_mute_on_startup()
    }
    #[cfg(not(windows))]
    {
        let path = mute_state::default_mute_guard_path();
        mute_state::recover_stale_mute_with(&path, false, |_| false, |_| -> Result<(), &'static str> {
            Ok(())
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use quickscreen_win_kit::{
        AudioBackendError, AudioCaptureScope, CaptureTarget, EncodedAudioPacket,
        EncodedVideoFrame, StreamQualityTier, SystemPowerEvent, VddDriverStatus, VideoCaptureConfig,
        VideoCodec, VirtualDisplayError, VirtualDisplayPreset,
    };
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Mutex;
    use std::time::Duration;

    #[test]
    fn mock_displays_and_windows_provide_valid_metadata_and_png_data_urls() {
        let rt = tokio::runtime::Runtime::new().unwrap();
        let clock = SessionMediaClock::new();
        let bundle = PlatformSystemBackends::mock_preview(clock);

        let displays = bundle.display_enumerator.active_displays();
        assert!(displays.len() >= 2);
        assert!(displays.iter().any(|d| d.is_main));

        let windows = rt.block_on(bundle.window_enumerator.active_windows());
        assert!(windows.len() >= 3);
        for w in &windows {
            assert!(w.width > 0 && w.height > 0);
            assert!(w
                .thumbnail_data_url
                .as_deref()
                .unwrap_or("")
                .starts_with("data:image/png;base64,"));
            assert!(w
                .app_icon_data_url
                .as_deref()
                .unwrap_or("")
                .starts_with("data:image/png;base64,"));
        }
    }

    #[tokio::test]
    async fn mock_screen_capture_emits_csd_before_idr_and_handles_window_closed() {
        let clock = SessionMediaClock::new();
        let capture = mock_backends::MockScreenCaptureBackend::new(clock);

        let frames: Arc<Mutex<Vec<EncodedVideoFrame>>> = Arc::new(Mutex::new(Vec::new()));
        let frames_cb = frames.clone();
        let closed = Arc::new(AtomicBool::new(false));
        let closed_cb = closed.clone();

        let target = CaptureTarget::Window {
            id: 0x1234,
            on_closed: Arc::new(move || {
                closed_cb.store(true, Ordering::SeqCst);
            }),
        };
        let cfg = VideoCaptureConfig {
            width: 1920,
            height: 1080,
            fps: 60,
            codec: VideoCodec::H264,
            quality_tier: StreamQualityTier::High,
            bitrate_kbps: 16_000,
        };

        capture
            .start_capture(
                target,
                cfg,
                Arc::new(move |f| {
                    frames_cb.lock().unwrap().push(f);
                }),
            )
            .await
            .unwrap();

        tokio::time::sleep(Duration::from_millis(80)).await;
        capture.update_encoding_quality(24_000, 0.9);
        assert_eq!(capture.current_bitrate_kbps(), 24_000);
        capture.request_key_frame();
        tokio::time::sleep(Duration::from_millis(50)).await;
        capture.simulate_window_closed();
        capture.stop_capture().await;

        assert!(closed.load(Ordering::SeqCst));
        let collected = frames.lock().unwrap();
        assert!(collected.len() >= 2, "expected at least CSD + IDR frames");
        assert!(collected[0].is_codec_config && !collected[0].is_keyframe);
        assert!(!collected[1].is_codec_config && collected[1].is_keyframe);
    }

    #[tokio::test]
    async fn mock_audio_enforces_strict_process_loopback_privacy_and_mute_guardian() {
        let clock = SessionMediaClock::new();
        let audio = mock_backends::MockAudioCaptureBackend::new(clock)
            .with_process_loopback_supported(false);

        let packets: Arc<Mutex<Vec<EncodedAudioPacket>>> = Arc::new(Mutex::new(Vec::new()));
        let packets_cb = packets.clone();

        // Must fail with ProcessLoopbackUnsupported and NEVER fall back to global loopback!
        let err = audio
            .start_capture(
                AudioCaptureScope::ProcessTree {
                    pid: 1234,
                    app_name: "Chrome".to_string(),
                },
                true,
                Arc::new(move |p| packets_cb.lock().unwrap().push(p)),
            )
            .await
            .unwrap_err();
        assert_eq!(err, AudioBackendError::ProcessLoopbackUnsupported);
        assert!(packets.lock().unwrap().is_empty());

        // SystemGlobal captures 48kHz 16-bit Stereo PCM (20ms = 3840 bytes) & restores mute on stop
        let packets_cb2 = packets.clone();
        audio
            .start_capture(
                AudioCaptureScope::SystemGlobal,
                true,
                Arc::new(move |p| packets_cb2.lock().unwrap().push(p)),
            )
            .await
            .unwrap();
        assert!(audio.mute_guardian().is_system_muted());

        tokio::time::sleep(Duration::from_millis(75)).await;
        audio.stop_capture();
        assert!(!audio.mute_guardian().is_system_muted());

        let captured = packets.lock().unwrap();
        assert!(!captured.is_empty());
        assert_eq!(captured[0].sample_rate, 48_000);
        assert_eq!(captured[0].channels, 2);
        assert_eq!(captured[0].payload.len(), 3_840);
    }

    #[test]
    fn mock_mute_guardian_never_unmutes_user_pre_muted_system() {
        let guardian = mock_backends::MockMuteGuardian::new(true);
        assert!(guardian.is_system_muted());
        guardian.apply_mute(true);
        assert!(guardian.is_system_muted());
        guardian.restore();
        assert!(
            guardian.is_system_muted(),
            "must preserve user's pre-existing mute state!"
        );
    }

    #[tokio::test]
    async fn mock_vdd_handles_not_installed_installed_and_16x9_mirror() {
        let vdd = mock_backends::MockVirtualDisplayBackend::not_installed();
        assert_eq!(vdd.driver_status(), VddDriverStatus::NotInstalled);
        assert_eq!(
            vdd.create_display("tv-1", "QuickScreen", VirtualDisplayPreset::Hd1080p60)
                .unwrap_err(),
            VirtualDisplayError::DriverNotInstalled
        );

        // One-click installer launch works even when not installed
        vdd.launch_driver_installer().unwrap();
        assert!(vdd.was_installer_launched());

        // Hardware 16:9 mirror works independently of VDD installation
        let mirror_handle = vdd
            .start_hardware_mirror_16x9(1, "tv-1", "Mirror 16:9")
            .await
            .unwrap();
        assert_eq!(mirror_handle.display_id, 1);
        assert!(vdd.is_hardware_mirror_active());
        assert_eq!(vdd.mirrored_physical_display_id(), Some(1));
        vdd.destroy_display();
        assert!(!vdd.is_hardware_mirror_active());

        // Once installed, virtual display create / update / destroy succeed
        vdd.set_status(VddDriverStatus::Installed {
            version: "2.0.0".to_string(),
        });
        let ext = vdd
            .create_display("tv-1", "Extend 4K", VirtualDisplayPreset::Uhd4kHidpi)
            .unwrap();
        assert_eq!(ext.preset, VirtualDisplayPreset::Uhd4kHidpi);
        vdd.update_preset(VirtualDisplayPreset::Uhd4k60).unwrap();
        assert_eq!(
            vdd.active_display().unwrap().preset,
            VirtualDisplayPreset::Uhd4k60
        );
        vdd.destroy_display();
        assert!(vdd.active_display().is_none());
    }

    #[test]
    fn mock_power_monitor_delivers_sleep_and_lock_events() {
        let pm = mock_backends::MockPowerMonitor::new();
        let events: Arc<Mutex<Vec<SystemPowerEvent>>> = Arc::new(Mutex::new(Vec::new()));
        let events_cb = events.clone();

        pm.start(Arc::new(move |ev| {
            events_cb.lock().unwrap().push(ev);
        }))
        .unwrap();

        pm.emit(SystemPowerEvent::WillSleep);
        pm.emit(SystemPowerEvent::ScreenLocked);
        pm.stop();
        pm.emit(SystemPowerEvent::WillSleep); // ignored after stop

        assert_eq!(
            *events.lock().unwrap(),
            vec![SystemPowerEvent::WillSleep, SystemPowerEvent::ScreenLocked]
        );
    }
}
