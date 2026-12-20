//! Deterministic host preview and unit-test backends (`#[cfg(not(windows))]` defaults,
//! also available for deterministic testing on every platform).

use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use quickscreen_win_kit::{
    AudioBackendError, AudioCaptureBackend, AudioCaptureScope, AudioPacketCallback,
    CaptureBackendError, CaptureTarget, DisplayEnumeratorBackend, EncodedAudioPacket,
    EncodedVideoFrame, PhysicalDisplayInfo, PowerEventCallback, ScreenCaptureBackend,
    SessionMediaClock, ShareableWindowInfo, SystemPowerEvent, SystemPowerMonitor,
    VddDriverStatus, VideoCaptureConfig, VideoFrameCallback, VirtualDisplayBackend,
    VirtualDisplayError, VirtualDisplayHandle, VirtualDisplayPreset, WindowEnumeratorBackend,
};
use tokio::task::JoinHandle;

use crate::nal_annexb::{
    synthetic_h264_annexb_keyframe, synthetic_h264_annexb_pframe, AnnexBCodec,
    AnnexBStreamSplitter,
};
use crate::png_encode::solid_badge_png_data_url;

/// Deterministic mock physical display enumerator for macOS previews and tests.
pub struct MockDisplayEnumerator {
    displays: Mutex<Vec<PhysicalDisplayInfo>>,
}

impl MockDisplayEnumerator {
    pub fn new() -> Self {
        Self {
            displays: Mutex::new(vec![
                PhysicalDisplayInfo {
                    id: 1,
                    name: "Built-in Laptop Display (2560×1600)".to_string(),
                    width: 1707,
                    height: 1067,
                    pixel_width: 2560,
                    pixel_height: 1600,
                    is_main: true,
                },
                PhysicalDisplayInfo {
                    id: 2,
                    name: "Dell U2723QE 4K Display".to_string(),
                    width: 1920,
                    height: 1080,
                    pixel_width: 3840,
                    pixel_height: 2160,
                    is_main: false,
                },
            ]),
        }
    }

    pub fn with_displays(displays: Vec<PhysicalDisplayInfo>) -> Self {
        Self {
            displays: Mutex::new(displays),
        }
    }

    pub fn set_displays(&self, displays: Vec<PhysicalDisplayInfo>) {
        *self.displays.lock().unwrap() = displays;
    }
}

impl Default for MockDisplayEnumerator {
    fn default() -> Self {
        Self::new()
    }
}

impl DisplayEnumeratorBackend for MockDisplayEnumerator {
    fn active_displays(&self) -> Vec<PhysicalDisplayInfo> {
        self.displays.lock().unwrap().clone()
    }
}

/// Deterministic mock shareable window enumerator with valid PNG data-URL thumbnails and icons.
pub struct MockWindowEnumerator {
    windows: Mutex<Vec<ShareableWindowInfo>>,
}

impl MockWindowEnumerator {
    pub fn new() -> Self {
        let windows = vec![
            ShareableWindowInfo {
                id: 0x0010_0001,
                title: "QuickScreen — Visual Studio Code".to_string(),
                app_name: "Visual Studio Code".to_string(),
                exe_name: "Code.exe".to_string(),
                owning_pid: 14001,
                width: 1600,
                height: 960,
                is_on_screen: true,
                thumbnail_data_url: Some(solid_badge_png_data_url(
                    320,
                    180,
                    [30, 34, 45],
                    [20, 75, 145],
                )),
                app_icon_data_url: Some(solid_badge_png_data_url(
                    32,
                    32,
                    [0, 122, 204],
                    [0, 90, 158],
                )),
            },
            ShareableWindowInfo {
                id: 0x0010_0002,
                title: "Q4 Product Roadmap.pptx — PowerPoint".to_string(),
                app_name: "Microsoft PowerPoint".to_string(),
                exe_name: "POWERPNT.EXE".to_string(),
                owning_pid: 14002,
                width: 1920,
                height: 1080,
                is_on_screen: true,
                thumbnail_data_url: Some(solid_badge_png_data_url(
                    320,
                    180,
                    [210, 71, 38],
                    [145, 42, 20],
                )),
                app_icon_data_url: Some(solid_badge_png_data_url(
                    32,
                    32,
                    [210, 71, 38],
                    [180, 50, 25],
                )),
            },
            ShareableWindowInfo {
                id: 0x0010_0003,
                title: "QuickScreen Architecture Spec — Microsoft Edge".to_string(),
                app_name: "Microsoft Edge".to_string(),
                exe_name: "msedge.exe".to_string(),
                owning_pid: 14003,
                width: 1440,
                height: 900,
                is_on_screen: true,
                thumbnail_data_url: Some(solid_badge_png_data_url(
                    320,
                    180,
                    [14, 116, 144],
                    [37, 99, 235],
                )),
                app_icon_data_url: Some(solid_badge_png_data_url(
                    32,
                    32,
                    [14, 165, 233],
                    [37, 99, 235],
                )),
            },
        ];
        Self {
            windows: Mutex::new(windows),
        }
    }

    pub fn with_windows(windows: Vec<ShareableWindowInfo>) -> Self {
        Self {
            windows: Mutex::new(windows),
        }
    }
}

impl Default for MockWindowEnumerator {
    fn default() -> Self {
        Self::new()
    }
}

#[async_trait]
impl WindowEnumeratorBackend for MockWindowEnumerator {
    async fn active_windows(&self) -> Vec<ShareableWindowInfo> {
        self.windows.lock().unwrap().clone()
    }
}

/// Synthetic Annex-B video capture backend for host previews and tests.
pub struct MockScreenCaptureBackend {
    clock: SessionMediaClock,
    running: Arc<AtomicBool>,
    force_keyframe: Arc<AtomicBool>,
    bitrate_kbps: Arc<AtomicU32>,
    task: Mutex<Option<JoinHandle<()>>>,
    window_closed_cb: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
}

impl MockScreenCaptureBackend {
    pub fn new(clock: SessionMediaClock) -> Self {
        Self {
            clock,
            running: Arc::new(AtomicBool::new(false)),
            force_keyframe: Arc::new(AtomicBool::new(true)),
            bitrate_kbps: Arc::new(AtomicU32::new(16_000)),
            task: Mutex::new(None),
            window_closed_cb: Mutex::new(None),
        }
    }

    pub fn current_bitrate_kbps(&self) -> u32 {
        self.bitrate_kbps.load(Ordering::Relaxed)
    }

    /// Simulates target window closure (fires the `CaptureTarget::Window::on_closed` callback).
    pub fn simulate_window_closed(&self) {
        let cb = self.window_closed_cb.lock().unwrap().take();
        if let Some(cb) = cb {
            cb();
        }
    }
}

#[async_trait]
impl ScreenCaptureBackend for MockScreenCaptureBackend {
    async fn start_capture(
        &self,
        target: CaptureTarget,
        config: VideoCaptureConfig,
        on_frame: VideoFrameCallback,
    ) -> Result<(), CaptureBackendError> {
        self.stop_capture().await;

        if let CaptureTarget::Window { on_closed, .. } = target {
            *self.window_closed_cb.lock().unwrap() = Some(on_closed);
        } else {
            *self.window_closed_cb.lock().unwrap() = None;
        }

        self.bitrate_kbps
            .store(config.bitrate_kbps.max(500), Ordering::Relaxed);
        self.force_keyframe.store(true, Ordering::SeqCst);
        self.running.store(true, Ordering::SeqCst);

        let running = self.running.clone();
        let force_keyframe = self.force_keyframe.clone();
        let clock = self.clock.clone();
        let codec = config.codec;
        let interval_ms = (1000 / config.fps.clamp(1, 120)) as u64;

        let handle = tokio::spawn(async move {
            let mut splitter = AnnexBStreamSplitter::new(AnnexBCodec::H264);
            let mut frame_id = 0u32;
            let mut tick_idx = 0u32;
            let mut ticker = tokio::time::interval(Duration::from_millis(interval_ms.max(10)));

            while running.load(Ordering::SeqCst) {
                ticker.tick().await;
                if !running.load(Ordering::SeqCst) {
                    break;
                }

                let is_kf = force_keyframe.swap(false, Ordering::SeqCst) || tick_idx % 120 == 0;
                let raw = if is_kf {
                    let (csd, idr) = synthetic_h264_annexb_keyframe(tick_idx);
                    let mut combined = csd;
                    combined.extend_from_slice(&idr);
                    combined
                } else {
                    synthetic_h264_annexb_pframe(tick_idx)
                };

                let pts_ms = clock.pts_ms();
                for part in splitter.process_annexb(&raw, is_kf) {
                    let id = frame_id;
                    frame_id = frame_id.wrapping_add(1);
                    on_frame(EncodedVideoFrame {
                        frame_id: id,
                        pts_ms,
                        is_keyframe: part.is_keyframe,
                        is_codec_config: part.is_codec_config,
                        encoder: quickscreen_win_kit::EncoderKind::Unknown,
                        timing: Default::default(),
                        encoded_at: None,
                        codec,
                        annex_b_data: part.annexb_data,
                    });
                }

                tick_idx = tick_idx.wrapping_add(1);
            }
        });

        *self.task.lock().unwrap() = Some(handle);
        Ok(())
    }

    fn update_encoding_quality(&self, bitrate_kbps: u32, _quality: f32) {
        self.bitrate_kbps
            .store(bitrate_kbps.max(500), Ordering::Relaxed);
    }

    fn request_key_frame(&self) {
        self.force_keyframe.store(true, Ordering::SeqCst);
    }

    async fn stop_capture(&self) {
        self.running.store(false, Ordering::SeqCst);
        let handle = self.task.lock().unwrap().take();
        if let Some(handle) = handle {
            handle.abort();
            let _ = handle.await;
        }
    }
}

/// Deterministic mock MuteGuardian state tracker for host tests.
#[derive(Debug, Default)]
pub struct MockMuteGuardian {
    state: Mutex<MockMuteState>,
}

#[derive(Debug, Default, Clone)]
struct MockMuteState {
    user_originally_muted: bool,
    current_system_muted: bool,
    active_guard: bool,
}

impl MockMuteGuardian {
    pub fn new(initially_muted: bool) -> Self {
        Self {
            state: Mutex::new(MockMuteState {
                user_originally_muted: initially_muted,
                current_system_muted: initially_muted,
                active_guard: false,
            }),
        }
    }

    pub fn is_system_muted(&self) -> bool {
        self.state.lock().unwrap().current_system_muted
    }

    pub fn is_guard_active(&self) -> bool {
        self.state.lock().unwrap().active_guard
    }

    pub fn apply_mute(&self, mute: bool) {
        let mut s = self.state.lock().unwrap();
        if mute {
            if !s.active_guard {
                s.user_originally_muted = s.current_system_muted;
                s.active_guard = true;
            }
            s.current_system_muted = true;
        } else {
            self.restore_locked(&mut s);
        }
    }

    pub fn restore(&self) {
        let mut s = self.state.lock().unwrap();
        self.restore_locked(&mut s);
    }

    fn restore_locked(&self, s: &mut MockMuteState) {
        if s.active_guard {
            if !s.user_originally_muted {
                s.current_system_muted = false;
            }
            s.active_guard = false;
        }
    }
}

/// Synthetic 48kHz 16-bit Stereo PCM audio backend with privacy-safe ProcessLoopback control.
pub struct MockAudioCaptureBackend {
    clock: SessionMediaClock,
    process_loopback_supported: AtomicBool,
    mute_guardian: Arc<MockMuteGuardian>,
    running: Arc<AtomicBool>,
    task: Mutex<Option<JoinHandle<()>>>,
}

impl MockAudioCaptureBackend {
    pub fn new(clock: SessionMediaClock) -> Self {
        Self {
            clock,
            process_loopback_supported: AtomicBool::new(true),
            mute_guardian: Arc::new(MockMuteGuardian::new(false)),
            running: Arc::new(AtomicBool::new(false)),
            task: Mutex::new(None),
        }
    }

    pub fn with_process_loopback_supported(self, supported: bool) -> Self {
        self.process_loopback_supported
            .store(supported, Ordering::SeqCst);
        self
    }

    pub fn set_process_loopback_supported(&self, supported: bool) {
        self.process_loopback_supported
            .store(supported, Ordering::SeqCst);
    }

    pub fn mute_guardian(&self) -> Arc<MockMuteGuardian> {
        self.mute_guardian.clone()
    }
}

#[async_trait]
impl AudioCaptureBackend for MockAudioCaptureBackend {
    fn is_primary_tap_active(&self) -> bool {
        self.running.load(Ordering::SeqCst)
    }

    async fn start_capture(
        &self,
        scope: AudioCaptureScope,
        mute_local_output: bool,
        on_packet: AudioPacketCallback,
    ) -> Result<(), AudioBackendError> {
        self.stop_capture();

        if matches!(scope, AudioCaptureScope::ProcessTree { .. })
            && !self.process_loopback_supported.load(Ordering::SeqCst)
        {
            // Strict privacy guarantee: NEVER fall back to global system loopback!
            return Err(AudioBackendError::ProcessLoopbackUnsupported);
        }

        if mute_local_output {
            self.mute_guardian.apply_mute(true);
        }

        self.running.store(true, Ordering::SeqCst);
        let running = self.running.clone();
        let clock = self.clock.clone();

        let handle = tokio::spawn(async move {
            // 48kHz * 20ms = 960 stereo frames * 4 bytes/frame = 3840 bytes
            const SAMPLES_PER_PACKET: usize = 960;
            const CHANNELS: usize = 2;
            const BYTES_PER_PACKET: usize = SAMPLES_PER_PACKET * CHANNELS * 2;

            let mut phase = 0.0f64;
            let phase_step = 2.0 * std::f64::consts::PI * 440.0 / 48_000.0;
            let mut ticker = tokio::time::interval(Duration::from_millis(20));

            while running.load(Ordering::SeqCst) {
                ticker.tick().await;
                if !running.load(Ordering::SeqCst) {
                    break;
                }

                let mut payload = Vec::with_capacity(BYTES_PER_PACKET);
                for _ in 0..SAMPLES_PER_PACKET {
                    let sample = (phase.sin() * 1200.0) as i16;
                    phase = (phase + phase_step) % (2.0 * std::f64::consts::PI);
                    payload.extend_from_slice(&sample.to_le_bytes());
                    payload.extend_from_slice(&sample.to_le_bytes());
                }

                on_packet(EncodedAudioPacket {
                    pts_ms: clock.pts_ms(),
                    sample_rate: 48_000,
                    channels: 2,
                    payload,
                });
            }
        });

        *self.task.lock().unwrap() = Some(handle);
        Ok(())
    }

    fn update_mute_local_output(&self, muted: bool) -> Result<(), AudioBackendError> {
        self.mute_guardian.apply_mute(muted);
        Ok(())
    }

    fn stop_capture(&self) {
        self.running.store(false, Ordering::SeqCst);
        if let Some(handle) = self.task.lock().unwrap().take() {
            handle.abort();
        }
        self.mute_guardian.restore();
    }
}

/// Deterministic mock IddCx Virtual Display Driver backend with toggleable driver status.
pub struct MockVirtualDisplayBackend {
    status: Mutex<VddDriverStatus>,
    active: Mutex<Option<VirtualDisplayHandle>>,
    mirror_physical_id: Mutex<Option<u32>>,
    installer_launched: AtomicBool,
}

impl MockVirtualDisplayBackend {
    pub fn new(status: VddDriverStatus) -> Self {
        Self {
            status: Mutex::new(status),
            active: Mutex::new(None),
            mirror_physical_id: Mutex::new(None),
            installer_launched: AtomicBool::new(false),
        }
    }

    pub fn installed() -> Self {
        Self::new(VddDriverStatus::Installed {
            version: "1.0.0-mock".to_string(),
        })
    }

    pub fn not_installed() -> Self {
        Self::new(VddDriverStatus::NotInstalled)
    }

    pub fn set_status(&self, status: VddDriverStatus) {
        *self.status.lock().unwrap() = status;
    }

    pub fn was_installer_launched(&self) -> bool {
        self.installer_launched.load(Ordering::SeqCst)
    }
}

impl Default for MockVirtualDisplayBackend {
    fn default() -> Self {
        Self::installed()
    }
}

#[async_trait]
impl VirtualDisplayBackend for MockVirtualDisplayBackend {
    fn driver_status(&self) -> VddDriverStatus {
        self.status.lock().unwrap().clone()
    }

    fn active_display(&self) -> Option<VirtualDisplayHandle> {
        self.active.lock().unwrap().clone()
    }

    fn is_hardware_mirror_active(&self) -> bool {
        self.mirror_physical_id.lock().unwrap().is_some()
    }

    fn mirrored_physical_display_id(&self) -> Option<u32> {
        *self.mirror_physical_id.lock().unwrap()
    }

    fn create_display(
        &self,
        device_id: &str,
        _name: &str,
        preset: VirtualDisplayPreset,
    ) -> Result<VirtualDisplayHandle, VirtualDisplayError> {
        match self.driver_status() {
            VddDriverStatus::NotInstalled => return Err(VirtualDisplayError::DriverNotInstalled),
            VddDriverStatus::Error { message } => {
                return Err(VirtualDisplayError::DriverError(message))
            }
            VddDriverStatus::Installed { .. } | VddDriverStatus::VmwareTools => {}
        }

        let handle = VirtualDisplayHandle {
            display_id: 9001,
            serial_number: 1,
            device_id: device_id.to_string(),
            preset,
        };
        *self.active.lock().unwrap() = Some(handle.clone());
        *self.mirror_physical_id.lock().unwrap() = None;
        Ok(handle)
    }

    async fn start_hardware_mirror_16x9(
        &self,
        physical_display_id: u32,
        device_id: &str,
        _name: &str,
    ) -> Result<VirtualDisplayHandle, VirtualDisplayError> {
        let handle = VirtualDisplayHandle {
            display_id: physical_display_id,
            serial_number: physical_display_id,
            device_id: device_id.to_string(),
            preset: VirtualDisplayPreset::Hd1080p60,
        };
        *self.active.lock().unwrap() = Some(handle.clone());
        *self.mirror_physical_id.lock().unwrap() = Some(physical_display_id);
        Ok(handle)
    }

    fn update_preset(&self, preset: VirtualDisplayPreset) -> Result<(), VirtualDisplayError> {
        let mut active = self.active.lock().unwrap();
        let Some(handle) = active.as_mut() else {
            return Err(VirtualDisplayError::DriverError(
                "当前没有活动的虚拟副屏".to_string(),
            ));
        };
        handle.preset = preset;
        Ok(())
    }

    fn destroy_display(&self) {
        *self.active.lock().unwrap() = None;
        *self.mirror_physical_id.lock().unwrap() = None;
    }

    fn launch_driver_installer(&self) -> Result<(), VirtualDisplayError> {
        self.installer_launched.store(true, Ordering::SeqCst);
        Ok(())
    }
}

/// Deterministic mock system power/lock monitor.
#[derive(Default)]
pub struct MockPowerMonitor {
    callback: Mutex<Option<PowerEventCallback>>,
}

impl MockPowerMonitor {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn emit(&self, event: SystemPowerEvent) {
        if let Some(cb) = self.callback.lock().unwrap().clone() {
            cb(event);
        }
    }
}

impl SystemPowerMonitor for MockPowerMonitor {
    fn start(&self, on_event: PowerEventCallback) -> Result<(), String> {
        *self.callback.lock().unwrap() = Some(on_event);
        Ok(())
    }

    fn stop(&self) {
        *self.callback.lock().unwrap() = None;
    }
}
