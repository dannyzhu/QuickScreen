mod profile;
mod screens;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use tokio::runtime::Handle as TokioHandle;
use tokio::sync::broadcast;
use tokio::task::JoinHandle;
use tokio::time::timeout;

use crate::bootstrap_probe::{
    fetch_bootstrap_metadata_with_port, BootstrapProbeMetadata, DEFAULT_BOOTSTRAP_PROBE_TIMEOUT,
};
use crate::cert_store::TrustedDeviceCertStore;
use crate::clock::SessionMediaClock;
use crate::discovery::DeviceDiscoveryRegistry;
use crate::favorites::FavoritesStore;
use crate::models::{
    ActiveCastSession, AudioCaptureScope, AudioShareStatus, CastMode, CastSessionState,
    DeviceResolutionSpec, DiscoveredDevice, MirrorAspectMode, MirrorResolutionPreset,
    PendingCertVerification, PhysicalDisplayInfo, QuickConnectError, QuickConnectResolver,
    QuickConnectResult, QuickScreenDefaults, ResolvedEndpoint, ShareableWindowInfo,
    StreamQualityTier, TelemetrySnapshot, UiAppStateSnapshot, VddDriverStatus, VideoCodec,
    VirtualDisplayPreset,
};
use crate::send_queue::{ActiveCaptureToken, ActiveCaptureTokenBox, MediaSendQueue};
use crate::traits::{
    AudioCaptureBackend, CaptureTarget, CastHandshakeRequest, CastTransport, DisconnectReason,
    DirectVideoProfile, DisplayEnumeratorBackend, FrameTiming, HandshakeOutcome, ScreenCaptureBackend, SessionResumeOk,
    SessionWelcome, SystemPowerEvent, SystemPowerMonitor, TransportError, TransportEvent,
    VideoCaptureConfig, VideoRateReadback, VirtualDisplayBackend, VirtualDisplayError, VirtualDisplayHandle,
    WindowEnumeratorBackend,
};

pub const WINDOW_CLOSED_ERROR_MESSAGE: &str = "所共享的应用窗口已关闭，投屏已自动结束";
pub const HOST_TERMINATED_ERROR_MESSAGE: &str = "电视端已结束本次投屏";

#[derive(Debug, Clone, PartialEq, Eq)]
struct CaptureTargetPlan {
    mode: CastMode,
    window: Option<ShareableWindowInfo>,
    mirror_display_id: Option<u32>,
    mirror_aspect_mode: MirrorAspectMode,
    extend_preset: VirtualDisplayPreset,
    mirror_resolution_preset: MirrorResolutionPreset,
    window_resolution_preset: MirrorResolutionPreset,
    audio_enabled: bool,
}

#[derive(Debug, Clone)]
pub struct CastControllerConfig {
    pub client_id: String,
    pub client_name: String,
    pub grace_tick_interval: Duration,
    pub grace_duration_override: Option<Duration>,
    pub resume_attempt_timeout: Duration,
}

impl Default for CastControllerConfig {
    fn default() -> Self {
        let random_suffix: u32 = rand::random();
        let host_name = std::env::var("COMPUTERNAME")
            .or_else(|_| std::env::var("HOSTNAME"))
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "Windows PC".to_string());
        Self {
            client_id: format!("win-{random_suffix:08x}"),
            client_name: host_name,
            grace_tick_interval: Duration::from_secs(1),
            grace_duration_override: None,
            resume_attempt_timeout: Duration::from_secs(3),
        }
    }
}

struct ControllerState {
    screen_options: crate::DisplayOptions,
    base_quality: StreamQualityTier,
    pending_screen: Option<(String, crate::DisplayOptions)>,
    remote: Option<quickscreen_core::session::DisplayState>,
    state: CastSessionState,
    last_error: Option<String>,
    telemetry: TelemetrySnapshot,
    physical_displays: Vec<PhysicalDisplayInfo>,
    shareable_windows: Vec<ShareableWindowInfo>,
    is_submitting_pin: bool,
    audio_share_status: AudioShareStatus,
    pending_cert_verification: Option<PendingCertVerification>,
    vdd_status: VddDriverStatus,

    selected_mode: CastMode,
    selected_preset: VirtualDisplayPreset,
    selected_mirror_display_id: Option<u32>,
    has_explicit_mirror_selection: bool,
    selected_window_id: Option<u64>,
    mirror_aspect_mode: MirrorAspectMode,
    mirror_resolution_preset: MirrorResolutionPreset,
    window_resolution_preset: MirrorResolutionPreset,
    quality_tier: StreamQualityTier,
    video_profile: Option<tokio::sync::watch::Sender<DirectVideoProfile>>,
    audio_to_tv_enabled: bool,
    audio_quality_hz: u32,
    dual_audio_enabled: bool,

    active_session: Option<ActiveCastSession>,
    active_audio_scope: Option<AudioCaptureScope>,
    capture_generation: u64,
    switching_generation: Option<u64>,
    connect_operation_id: u64,
    active_connect_owner_id: Option<u64>,
    transport_owner_op_id: Option<u64>,
    virtual_display_owner_op_id: Option<u64>,
    pending_pin_plan: Option<CaptureTargetPlan>,
    pending_connect_device_awaiting_window: Option<DiscoveredDevice>,
    frame_counter: u64,
    last_fps_sample: Instant,
}

impl ControllerState {
    fn matched(
        &self,
        device: &DiscoveredDevice,
        codec: Option<VideoCodec>,
    ) -> Option<VirtualDisplayPreset> {
        if let Some(remote) = &self.remote {
            let s = remote.current.as_ref()?;
            return device.resolve_pixels(
                s.width,
                s.height,
                s.hz,
                s.logical_width,
                self.screen_options,
                codec,
            );
        }
        device.matched_display(self.screen_options, codec)
    }

    fn report_video_target(&self, kbps: u32, timing: Option<(&FrameTiming, VideoRateReadback)>) {
        let Some(tx) = &self.video_profile else { return };
        tx.send_if_modified(|current| {
            let before = *current;
            current.tier = self.quality_tier;
            current.target_kbps = kbps.max(500);
            if let Some((t, actual)) = timing {
                current.fps = t.fps;
                if let Some(kbps) = actual.target_kbps { current.target_kbps = kbps; }
                // MF_MT_AVG_BITRATE is the default. Only report CBR when the
                // MFT confirmed the rate-control property, not just a request.
                current.bitrate_mode = if let Some(mode) = actual.bitrate_mode {
                    mode
                } else if t.controls_verified & 64 != 0 {
                    "cbr"
                } else if t.controls_requested & 1 != 0
                    && (t.controls_accepted | t.controls_verified) & 1 == 0 {
                    "unknown"
                } else {
                    "abr"
                };
            }
            before != *current
        });
    }
}

#[derive(Debug, Clone)]
pub struct CastControllerSnapshot {
    pub state: CastSessionState,
    pub last_error: Option<String>,
    pub telemetry: TelemetrySnapshot,
    pub physical_displays: Vec<PhysicalDisplayInfo>,
    pub shareable_windows: Vec<ShareableWindowInfo>,
    pub is_submitting_pin: bool,
    pub audio_share_status: AudioShareStatus,
    pub pending_cert_verification: Option<PendingCertVerification>,
    pub vdd_status: VddDriverStatus,
    pub selected_mode: CastMode,
    pub selected_preset: VirtualDisplayPreset,
    pub selected_mirror_display_id: Option<u32>,
    pub is_selected_mirror_display_missing: bool,
    pub selected_window_id: Option<u64>,
    pub mirror_aspect_mode: MirrorAspectMode,
    pub mirror_resolution_preset: MirrorResolutionPreset,
    pub window_resolution_preset: MirrorResolutionPreset,
    pub quality_tier: StreamQualityTier,
    pub audio_to_tv_enabled: bool,
    pub audio_quality_hz: u32,
    pub dual_audio_enabled: bool,
}

pub struct CastController {
    config: CastControllerConfig,
    session_clock: SessionMediaClock,
    virtual_display: Arc<dyn VirtualDisplayBackend>,
    screen_capturer: Arc<dyn ScreenCaptureBackend>,
    audio_capturer: Arc<dyn AudioCaptureBackend>,
    transport: Arc<dyn CastTransport>,
    cert_store: Option<Arc<TrustedDeviceCertStore>>,
    display_enumerator: Arc<dyn DisplayEnumeratorBackend>,
    window_enumerator: Arc<dyn WindowEnumeratorBackend>,
    active_capture_token: ActiveCaptureTokenBox,
    primary_audio_gate: Arc<AtomicBool>,
    send_queue: Arc<MediaSendQueue>,
    connection_history: std::sync::OnceLock<Arc<FavoritesStore>>,
    rt_handle: Mutex<Option<TokioHandle>>,
    inner: Mutex<ControllerState>,
    grace_task: Mutex<Option<JoinHandle<()>>>,
    change_tx: broadcast::Sender<()>,
}

impl CastController {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        virtual_display: Arc<dyn VirtualDisplayBackend>,
        screen_capturer: Arc<dyn ScreenCaptureBackend>,
        audio_capturer: Arc<dyn AudioCaptureBackend>,
        transport: Arc<dyn CastTransport>,
        cert_store: Option<Arc<TrustedDeviceCertStore>>,
        display_enumerator: Arc<dyn DisplayEnumeratorBackend>,
        window_enumerator: Arc<dyn WindowEnumeratorBackend>,
        session_clock: SessionMediaClock,
        config: CastControllerConfig,
    ) -> Arc<Self> {
        let active_capture_token = ActiveCaptureTokenBox::new(None);
        let capturer_for_drop = Arc::clone(&screen_capturer);
        let send_queue = MediaSendQueue::new(
            Arc::clone(&transport),
            8,
            32,
            Some(active_capture_token.clone()),
            Arc::new(move || {
                capturer_for_drop.request_key_frame();
            }),
        );
        screen_capturer.bind_send_queue(Arc::downgrade(&send_queue));

        let vdd_status = virtual_display.driver_status();
        let (change_tx, _) = broadcast::channel(128);

        let controller = Arc::new(Self {
            config,
            session_clock,
            virtual_display,
            screen_capturer,
            audio_capturer,
            transport,
            cert_store,
            display_enumerator,
            window_enumerator,
            active_capture_token,
            primary_audio_gate: Arc::new(AtomicBool::new(false)),
            send_queue,
            connection_history: Default::default(),
            rt_handle: Mutex::new(TokioHandle::try_current().ok()),
            inner: Mutex::new(ControllerState {
                screen_options: Default::default(),
                base_quality: Default::default(),
                pending_screen: None,
                remote: None,
                state: CastSessionState::Idle,
                last_error: None,
                telemetry: TelemetrySnapshot::default(),
                physical_displays: Vec::new(),
                shareable_windows: Vec::new(),
                is_submitting_pin: false,
                audio_share_status: AudioShareStatus::Off,
                pending_cert_verification: None,
                vdd_status,
                selected_mode: CastMode::Extend,
                selected_preset: VirtualDisplayPreset::Hd1080p60,
                selected_mirror_display_id: None,
                has_explicit_mirror_selection: false,
                selected_window_id: None,
                mirror_aspect_mode: MirrorAspectMode::KeepNative,
                mirror_resolution_preset: MirrorResolutionPreset::Hd1080p,
                window_resolution_preset: MirrorResolutionPreset::Hd1080p,
                quality_tier: StreamQualityTier::High,
                video_profile: None,
                audio_to_tv_enabled: false,
                audio_quality_hz: 24_000,
                dual_audio_enabled: false,
                active_session: None,
                active_audio_scope: None,
                capture_generation: 0,
                switching_generation: None,
                connect_operation_id: 0,
                active_connect_owner_id: None,
                transport_owner_op_id: None,
                virtual_display_owner_op_id: None,
                pending_pin_plan: None,
                pending_connect_device_awaiting_window: None,
                frame_counter: 0,
                last_fps_sample: Instant::now(),
            }),
            grace_task: Mutex::new(None),
            change_tx,
        });

        controller.refresh_physical_displays();
        controller
    }

    pub fn subscribe_changes(&self) -> broadcast::Receiver<()> {
        self.change_tx.subscribe()
    }

    /// Binds a Tokio runtime handle so callbacks invoked from plain OS threads (WGC/GDI capture,
    /// WASAPI audio, Win32 power monitor) never panic on missing thread-local Tokio reactor.
    pub fn bind_runtime(&self, handle: TokioHandle) {
        self.send_queue.bind_runtime(handle.clone());
        *self.rt_handle.lock().unwrap() = Some(handle);
    }

    fn capture_runtime_handle(&self) {
        if let Ok(handle) = TokioHandle::try_current() {
            self.bind_runtime(handle);
        }
    }

    fn spawn_on_runtime<F>(&self, fut: F) -> Option<JoinHandle<F::Output>>
    where
        F: std::future::Future + Send + 'static,
        F::Output: Send + 'static,
    {
        let rt = TokioHandle::try_current()
            .ok()
            .or_else(|| self.rt_handle.lock().unwrap().clone())?;
        Some(rt.spawn(fut))
    }

    fn notify_change(&self) {
        let _ = self.change_tx.send(());
    }

    pub fn session_clock(&self) -> &SessionMediaClock {
        &self.session_clock
    }

    pub fn client_id(&self) -> &str {
        &self.config.client_id
    }

    pub fn client_name(&self) -> &str {
        &self.config.client_name
    }

    pub fn snapshot(&self) -> CastControllerSnapshot {
        let g = self.inner.lock().unwrap();
        let is_missing = g.selected_mirror_display_id.is_some_and(|id| {
            !g.physical_displays.iter().any(|d| d.id == id)
        });
        CastControllerSnapshot {
            state: g.state.clone(),
            last_error: g.last_error.clone(),
            telemetry: g.telemetry.clone(),
            physical_displays: g.physical_displays.clone(),
            shareable_windows: g.shareable_windows.clone(),
            is_submitting_pin: g.is_submitting_pin,
            audio_share_status: g.audio_share_status.clone(),
            pending_cert_verification: g.pending_cert_verification.clone(),
            vdd_status: g.vdd_status.clone(),
            selected_mode: g.selected_mode,
            selected_preset: g.selected_preset,
            selected_mirror_display_id: g.selected_mirror_display_id,
            is_selected_mirror_display_missing: is_missing,
            selected_window_id: g.selected_window_id,
            mirror_aspect_mode: g.mirror_aspect_mode,
            mirror_resolution_preset: g.mirror_resolution_preset,
            window_resolution_preset: g.window_resolution_preset,
            quality_tier: g.quality_tier,
            audio_to_tv_enabled: g.audio_to_tv_enabled,
            audio_quality_hz: g.audio_quality_hz,
            dual_audio_enabled: g.dual_audio_enabled,
        }
    }

    pub fn state(&self) -> CastSessionState {
        self.inner.lock().unwrap().state.clone()
    }

    pub fn last_error(&self) -> Option<String> {
        self.inner.lock().unwrap().last_error.clone()
    }

    pub fn audio_share_status(&self) -> AudioShareStatus {
        self.inner.lock().unwrap().audio_share_status.clone()
    }

    pub fn vdd_status(&self) -> VddDriverStatus {
        self.inner.lock().unwrap().vdd_status.clone()
    }

    pub fn pending_cert_verification(&self) -> Option<PendingCertVerification> {
        self.inner.lock().unwrap().pending_cert_verification.clone()
    }

    pub fn current_connect_operation_id(&self) -> u64 {
        self.inner.lock().unwrap().connect_operation_id
    }

    pub fn is_casting(&self) -> bool {
        matches!(
            self.inner.lock().unwrap().state,
            CastSessionState::Streaming { .. } | CastSessionState::ReconnectingGrace { .. }
        )
    }

    pub fn active_target_device(&self) -> Option<DiscoveredDevice> {
        match &self.inner.lock().unwrap().state {
            CastSessionState::Streaming { session }
            | CastSessionState::ReconnectingGrace { session, .. } => Some(session.device.clone()),
            CastSessionState::Connecting { device }
            | CastSessionState::PinRequired { device, .. } => Some(device.clone()),
            CastSessionState::Idle | CastSessionState::Preempted { .. } => None,
        }
    }

    pub fn selected_mode(&self) -> CastMode {
        self.inner.lock().unwrap().selected_mode
    }

    pub fn selected_window(&self) -> Option<ShareableWindowInfo> {
        let g = self.inner.lock().unwrap();
        let id = g.selected_window_id?;
        g.shareable_windows.iter().find(|w| w.id == id).cloned()
    }

    pub fn normalized_window_resolution(
        source_width: u32,
        source_height: u32,
        max_width: u32,
        max_height: u32,
        min_width: u32,
        min_height: u32,
    ) -> (u32, u32) {
        if source_width == 0 || source_height == 0 {
            return (max_width, max_height);
        }
        let scale = 1.0_f64.min(
            (max_width as f64 / source_width as f64).min(max_height as f64 / source_height as f64),
        );
        let scaled_w = ((source_width as f64) * scale).round() as u32;
        let scaled_h = ((source_height as f64) * scale).round() as u32;
        let clamped_w = scaled_w.clamp(min_width, max_width);
        let clamped_h = scaled_h.clamp(min_height, max_height);
        if max_width >= 16 && max_height >= 16 {
            let min_w_aligned = ((min_width.max(16) + 15) / 16 * 16).min(max_width);
            let min_h_aligned = ((min_height.max(16) + 7) / 8 * 8).min(max_height);
            let aligned_w = ((clamped_w / 16) * 16).max(min_w_aligned).min(max_width);
            let aligned_h = ((clamped_h / 8) * 8).max(min_h_aligned).min(max_height);
            return (aligned_w, aligned_h);
        }
        let even_w = ((clamped_w / 2) * 2).max(min_width);
        let even_h = ((clamped_h / 2) * 2).max(min_height);
        (even_w, even_h)
    }

    pub fn refresh_vdd_status(&self) -> VddDriverStatus {
        let status = self.virtual_display.driver_status();
        self.inner.lock().unwrap().vdd_status = status.clone();
        self.notify_change();
        status
    }

    pub fn install_vdd_driver(&self) -> Result<(), VirtualDisplayError> {
        if self.virtual_display.driver_status() == VddDriverStatus::VmwareTools {
            self.refresh_vdd_status();
            return Ok(());
        }
        let res = self.virtual_display.launch_driver_installer();
        let status = self.virtual_display.driver_status();
        let res = res.and_then(|()| match &status {
            VddDriverStatus::Installed { .. } | VddDriverStatus::VmwareTools => Ok(()),
            VddDriverStatus::Error { message } => Err(VirtualDisplayError::DriverError(message.clone())),
            VddDriverStatus::NotInstalled => Err(VirtualDisplayError::DriverError(
                "控制通道尚未就绪，请稍后刷新状态。".into(),
            )),
        });
        {
            let mut g = self.inner.lock().unwrap();
            // Keep installation failures in the VDD banner so refresh replaces them
            // without clearing unrelated connection errors.
            g.vdd_status = match &res {
                Err(e) => VddDriverStatus::Error { message: e.to_string() },
                Ok(()) => status,
            };
        }
        self.notify_change();
        res
    }

    pub fn refresh_physical_displays(&self) {
        let displays = self.display_enumerator.active_displays();
        {
            let mut g = self.inner.lock().unwrap();
            g.physical_displays = displays;
            if g.selected_mirror_display_id.is_none() && !g.has_explicit_mirror_selection {
                g.selected_mirror_display_id = g
                    .physical_displays
                    .iter()
                    .find(|d| d.is_main)
                    .or_else(|| g.physical_displays.first())
                    .map(|d| d.id);
            }
        }
        self.notify_change();
    }

    pub async fn refresh_shareable_windows(&self) -> Vec<ShareableWindowInfo> {
        let windows = self.window_enumerator.active_windows().await;
        {
            let mut g = self.inner.lock().unwrap();
            g.shareable_windows = windows.clone();
            let casting = matches!(
                g.state,
                CastSessionState::Streaming { .. } | CastSessionState::ReconnectingGrace { .. }
            );
            if let Some(id) = g.selected_window_id {
                if !windows.iter().any(|w| w.id == id) && !casting {
                    g.selected_window_id = None;
                }
            }
        }
        self.notify_change();
        windows
    }

    pub async fn select_shareable_window(self: &Arc<Self>, window: ShareableWindowInfo) {
        let (should_switch, should_mutate) = {
            let mut g = self.inner.lock().unwrap();
            if !g.shareable_windows.iter().any(|w| w.id == window.id) {
                g.shareable_windows.push(window.clone());
            }
            g.selected_window_id = Some(window.id);
            g.last_error = None;
            let streaming = g.active_session.is_some()
                && g.selected_mode == CastMode::AppWindow
                && matches!(g.state, CastSessionState::Streaming { .. });
            let mutate = g.selected_mode == CastMode::AppWindow;
            (streaming, mutate)
        };
        self.notify_change();

        if should_switch {
            self.switch_mode(CastMode::AppWindow).await;
        } else if should_mutate {
            self.handle_target_mutation_while_not_streaming().await;
        }
    }

    pub async fn select_shareable_window_by_id(self: &Arc<Self>, window_id: u64) {
        let found = self
            .inner
            .lock()
            .unwrap()
            .shareable_windows
            .iter()
            .find(|w| w.id == window_id)
            .cloned();
        if let Some(window) = found {
            self.select_shareable_window(window).await;
        }
    }

    pub fn clamp_presets(&self, target_device: Option<&DiscoveredDevice>) {
        let changed = {
            let mut g = self.inner.lock().unwrap();
            let mut dirty = false;
            let clamped_extend = g.selected_preset.clamped(target_device);
            if g.selected_preset != clamped_extend {
                g.selected_preset = clamped_extend;
                dirty = true;
            }
            let clamped_mirror = g.mirror_resolution_preset.clamped(target_device);
            if g.mirror_resolution_preset != clamped_mirror {
                g.mirror_resolution_preset = clamped_mirror;
                dirty = true;
            }
            let clamped_window = g.window_resolution_preset.clamped(target_device);
            if g.window_resolution_preset != clamped_window {
                g.window_resolution_preset = clamped_window;
                dirty = true;
            }
            dirty
        };
        if changed {
            self.notify_change();
        }
    }

    pub async fn connect(self: &Arc<Self>, device: DiscoveredDevice) {
        self.capture_runtime_handle();
        let (op_id, prev_owner, prev_display_owner, had_active) = {
            let mut g = self.inner.lock().unwrap();
            let prev_owner = g.transport_owner_op_id;
            let prev_display_owner = g.virtual_display_owner_op_id;
            g.connect_operation_id = g.connect_operation_id.wrapping_add(1);
            let op_id = g.connect_operation_id;
            g.active_connect_owner_id = Some(op_id);
            g.remote = None;
            g.screen_options = g
                .pending_screen
                .as_ref()
                .filter(|(id, _)| id == &device.id)
                .map(|(_, options)| *options)
                .unwrap_or_default();
            g.pending_connect_device_awaiting_window = None;
            g.pending_pin_plan = None;
            g.last_error = None;
            g.pending_cert_verification = None;
            g.is_submitting_pin = false;
            let had_active = g.active_session.is_some();
            (op_id, prev_owner, prev_display_owner, had_active)
        };

        self.cancel_grace_task();
        self.notify_change();

        if had_active {
            self.teardown_pipeline_and_transport(
                DisconnectReason::UserDisconnect,
                prev_owner,
                prev_display_owner,
            )
            .await;
            if self.current_connect_operation_id() != op_id {
                return;
            }
        }

        self.refresh_physical_displays();
        let current_vdd_status = self.refresh_vdd_status();

        let mode = self.selected_mode();

        // Driverless graceful degradation for Extend mode
        if mode == CastMode::Extend && !current_vdd_status.can_extend() {
            {
                let mut g = self.inner.lock().unwrap();
                if g.connect_operation_id == op_id {
                    g.active_connect_owner_id = None;
                    g.last_error = Some(match current_vdd_status {
                        VddDriverStatus::Error { message } => message,
                        _ => VirtualDisplayError::DriverNotInstalled.to_string(),
                    });
                    g.state = CastSessionState::Idle;
                }
            }
            self.notify_change();
            return;
        }

        let planned_mirror_display_id = if mode == CastMode::Mirror {
            match self.require_mirror_display_id(None) {
                Ok(id) => Some(id),
                Err(err) => {
                    {
                        let mut g = self.inner.lock().unwrap();
                        if g.connect_operation_id == op_id {
                            g.active_connect_owner_id = None;
                            g.last_error = Some(err.to_string());
                            g.state = CastSessionState::Idle;
                        }
                    }
                    self.notify_change();
                    return;
                }
            }
        } else {
            None
        };

        let planned_window = if mode == CastMode::AppWindow {
            if self.selected_window().is_none() {
                self.refresh_shareable_windows().await;
                if self.current_connect_operation_id() != op_id {
                    return;
                }
            }
            match self.selected_window() {
                Some(w) => Some(w),
                None => {
                    {
                        let mut g = self.inner.lock().unwrap();
                        if g.connect_operation_id == op_id {
                            g.active_connect_owner_id = None;
                            g.last_error = Some("请先选择要共享的应用窗口".to_string());
                            g.state = CastSessionState::Idle;
                        }
                    }
                    self.notify_change();
                    return;
                }
            }
        } else {
            None
        };

        self.clamp_presets(Some(&device));
        let plan = self.make_capture_target_plan(
            mode,
            &device,
            planned_mirror_display_id,
            planned_window,
        );

        let (dims, mut request) = {
            let mut g = self.inner.lock().unwrap();
            g.state = CastSessionState::Connecting {
                device: device.clone(),
            };
            g.transport_owner_op_id = Some(op_id);
            let dims = Self::desired_resolution_locked(&g, &plan, Some(&device), None);
            let request = CastHandshakeRequest {
                client_id: self.config.client_id.clone(),
                client_name: self.config.client_name.clone(),
                supported_codecs: device.preferred_codecs(dims.0, dims.1),
                desired_mode: plan.mode,
                width: dims.0,
                height: dims.1,
                fps: dims.2,
                audio_enabled: plan.audio_enabled,
            };
            (dims, request)
        };
        self.notify_change();
        let fallback = device.sender_codecs(dims.0, dims.1, false);
        if fallback != request.supported_codecs {
            let capturer = Arc::clone(&self.screen_capturer);
            let hardware = tokio::task::spawn_blocking(move || {
                capturer.supports_hardware_hevc(dims.0, dims.1, dims.2)
            })
            .await
            .unwrap_or(false);
            if self.inner.lock().unwrap().connect_operation_id != op_id {
                return;
            }
            if !hardware {
                request.supported_codecs = fallback;
            }
        }

        let controller_weak = Arc::downgrade(self);
        let event_handler = Arc::new(move |event: TransportEvent| {
            if let Some(ctrl) = controller_weak.upgrade() {
                let owns = ctrl.inner.lock().unwrap().transport_owner_op_id == Some(op_id);
                if !owns {
                    return;
                }
                let ctrl_for_task = Arc::clone(&ctrl);
                let _ = ctrl.spawn_on_runtime(async move {
                    ctrl_for_task.handle_transport_event(op_id, event).await;
                });
            }
        });

        let connect_result = self
            .transport
            .connect(&device, &request, event_handler)
            .await;

        let still_valid = {
            let g = self.inner.lock().unwrap();
            g.connect_operation_id == op_id && Self::plan_matches_current_selection_locked(&g, &plan)
        };

        if !still_valid {
            let owns_transport = {
                let mut g = self.inner.lock().unwrap();
                if g.transport_owner_op_id == Some(op_id) {
                    g.transport_owner_op_id = None;
                    true
                } else {
                    false
                }
            };
            if owns_transport {
                self.transport
                    .disconnect(DisconnectReason::UserDisconnect)
                    .await;
            }
            {
                let mut g = self.inner.lock().unwrap();
                if g.connect_operation_id == op_id {
                    g.active_connect_owner_id = None;
                    g.state = CastSessionState::Idle;
                }
            }
            self.notify_change();
            return;
        }

        match connect_result {
            Ok(HandshakeOutcome::Welcome(welcome)) => {
                if let Err(err) = self
                    .start_streaming_pipeline(device, welcome, op_id, plan)
                    .await
                {
                    if self.current_connect_operation_id() != op_id {
                        return;
                    }
                    self.teardown_pipeline_and_transport(
                        DisconnectReason::UserDisconnect,
                        Some(op_id),
                        Some(op_id),
                    )
                    .await;
                    {
                        let mut g = self.inner.lock().unwrap();
                        if g.connect_operation_id == op_id {
                            g.active_connect_owner_id = None;
                            g.last_error = Some(err);
                            g.state = CastSessionState::Idle;
                        }
                    }
                    self.notify_change();
                }
            }
            Ok(HandshakeOutcome::PinChallenge { nonce }) => {
                {
                    let mut g = self.inner.lock().unwrap();
                    g.pending_pin_plan = Some(plan);
                    g.state = CastSessionState::PinRequired { device, nonce };
                }
                self.notify_change();
            }
            Ok(HandshakeOutcome::Rejected {
                code,
                current_caster,
            }) => {
                {
                    let mut g = self.inner.lock().unwrap();
                    if g.transport_owner_op_id == Some(op_id) {
                        g.transport_owner_op_id = None;
                    }
                    g.active_connect_owner_id = None;
                    g.last_error = Some(if code == "BUSY_LOCKED" {
                        TransportError::BusyLocked { current_caster }.to_string()
                    } else {
                        format!("连接被电视拒绝（{code}）")
                    });
                    g.state = CastSessionState::Idle;
                }
                self.notify_change();
            }
            Err(err) => {
                {
                    let mut g = self.inner.lock().unwrap();
                    if g.connect_operation_id != op_id {
                        return;
                    }
                    if g.transport_owner_op_id == Some(op_id) {
                        g.transport_owner_op_id = None;
                    }
                    g.active_connect_owner_id = None;
                    if let TransportError::UntrustedDeviceIdentity {
                        ref expected_fingerprint,
                        ref actual_fingerprint,
                        ..
                    } = err
                    {
                        g.pending_cert_verification = Some(PendingCertVerification {
                            id: format!("{}-{}", device.id, actual_fingerprint),
                            device: device.clone(),
                            expected_fingerprint: expected_fingerprint.clone(),
                            actual_fingerprint: actual_fingerprint.clone(),
                            expected_formatted: TrustedDeviceCertStore::format_fingerprint(
                                expected_fingerprint,
                            ),
                            actual_formatted: TrustedDeviceCertStore::format_fingerprint(
                                actual_fingerprint,
                            ),
                        });
                    }
                    g.last_error = Some(err.to_string());
                    g.state = CastSessionState::Idle;
                }
                self.notify_change();
            }
        }
    }

    pub async fn confirm_retrust_and_reconnect(self: &Arc<Self>) {
        let pending = {
            let mut g = self.inner.lock().unwrap();
            let p = g.pending_cert_verification.take();
            if p.is_some() {
                g.last_error = None;
            }
            p
        };
        let Some(pending) = pending else {
            return;
        };
        if let Some(store) = &self.cert_store {
            store.trust_device(&pending.actual_fingerprint, &pending.device);
        }
        self.notify_change();
        self.connect(pending.device).await;
    }

    pub fn dismiss_cert_verification(&self) {
        self.inner.lock().unwrap().pending_cert_verification = None;
        self.notify_change();
    }

    pub async fn submit_pin(self: &Arc<Self>, pin: &str) {
        let (device, op_id, plan) = {
            let mut g = self.inner.lock().unwrap();
            let device = match &g.state {
                CastSessionState::PinRequired { device, .. } if !g.is_submitting_pin => {
                    device.clone()
                }
                _ => return,
            };
            let op_id = g.connect_operation_id;
            let Some(plan) = g.pending_pin_plan.clone() else {
                drop(g);
                self.cancel_pin_entry().await;
                return;
            };
            if !Self::plan_matches_current_selection_locked(&g, &plan) {
                drop(g);
                self.cancel_pin_entry().await;
                return;
            }
            g.is_submitting_pin = true;
            g.last_error = None;
            (device, op_id, plan)
        };
        self.notify_change();

        let submit_result = self.transport.submit_pin(pin).await;

        let welcome = match submit_result {
            Ok(w) => {
                self.inner.lock().unwrap().is_submitting_pin = false;
                w
            }
            Err(err) => {
                {
                    let mut g = self.inner.lock().unwrap();
                    g.is_submitting_pin = false;
                    if g.connect_operation_id == op_id {
                        g.last_error = Some(err.to_string());
                        // Keep PinRequired state so user can re-enter PIN
                    }
                }
                self.notify_change();
                return;
            }
        };

        let still_valid = {
            let mut g = self.inner.lock().unwrap();
            if g.connect_operation_id == op_id
                && Self::plan_matches_current_selection_locked(&g, &plan)
            {
                g.pending_pin_plan = None;
                true
            } else {
                false
            }
        };

        if !still_valid {
            let owns_transport = {
                let mut g = self.inner.lock().unwrap();
                if g.transport_owner_op_id == Some(op_id) {
                    g.transport_owner_op_id = None;
                    true
                } else {
                    false
                }
            };
            if owns_transport {
                self.transport
                    .disconnect(DisconnectReason::UserDisconnect)
                    .await;
            }
            {
                let mut g = self.inner.lock().unwrap();
                if g.connect_operation_id == op_id {
                    g.pending_pin_plan = None;
                    g.active_connect_owner_id = None;
                    g.state = CastSessionState::Idle;
                }
            }
            self.notify_change();
            return;
        }

        if let Err(err) = self
            .start_streaming_pipeline(device, welcome, op_id, plan)
            .await
        {
            if self.current_connect_operation_id() != op_id {
                return;
            }
            self.teardown_pipeline_and_transport(
                DisconnectReason::UserDisconnect,
                Some(op_id),
                Some(op_id),
            )
            .await;
            {
                let mut g = self.inner.lock().unwrap();
                if g.connect_operation_id == op_id {
                    g.active_connect_owner_id = None;
                    g.last_error = Some(err);
                    g.state = CastSessionState::Idle;
                }
            }
            self.notify_change();
        }
    }

    pub async fn cancel_pin_entry(&self) {
        let should_disconnect = {
            let mut g = self.inner.lock().unwrap();
            if !matches!(g.state, CastSessionState::PinRequired { .. }) {
                return;
            }
            let prev_owner = g.transport_owner_op_id.take();
            g.connect_operation_id = g.connect_operation_id.wrapping_add(1);
            g.active_connect_owner_id = None;
            g.pending_pin_plan = None;
            g.pending_connect_device_awaiting_window = None;
            g.is_submitting_pin = false;
            g.state = CastSessionState::Idle;
            prev_owner.is_some()
        };
        self.notify_change();
        if should_disconnect {
            self.transport
                .disconnect(DisconnectReason::UserDisconnect)
                .await;
        }
    }

    pub async fn switch_mode(self: &Arc<Self>, new_mode: CastMode) {
        self.capture_runtime_handle();
        let (mut session, op_id, initial_gen) = {
            let mut g = self.inner.lock().unwrap();
            match (&g.active_session, &g.state) {
                (Some(s), CastSessionState::Streaming { .. }) => {
                    (s.clone(), g.connect_operation_id, g.capture_generation)
                }
                _ => {
                    g.selected_mode = new_mode;
                    drop(g);
                    self.notify_change();
                    self.handle_target_mutation_while_not_streaming().await;
                    return;
                }
            }
        };

        // Pre-flight checks BEFORE tearing down active stream!
        if new_mode == CastMode::Extend {
            let status = self.refresh_vdd_status();
            if !status.can_extend() {
                self.inner.lock().unwrap().last_error = Some(match status {
                    VddDriverStatus::Error { message } => message,
                    _ => VirtualDisplayError::DriverNotInstalled.to_string(),
                });
                self.notify_change();
                return;
            }
        }

        let planned_window = if new_mode == CastMode::AppWindow {
            if self.selected_window().is_none() {
                self.refresh_shareable_windows().await;
                let g = self.inner.lock().unwrap();
                if g.connect_operation_id != op_id
                    || g.capture_generation != initial_gen
                    || g.active_session.is_none()
                {
                    return;
                }
            }
            match self.selected_window() {
                Some(w) => Some(w),
                None => {
                    self.inner.lock().unwrap().last_error =
                        Some("请先选择要共享的应用窗口".to_string());
                    self.notify_change();
                    return;
                }
            }
        } else {
            None
        };

        self.clamp_presets(Some(&session.device));
        if new_mode == CastMode::Mirror {
            self.refresh_physical_displays();
        }

        let (plan, generation) = {
            let mut g = self.inner.lock().unwrap();
            g.selected_mode = new_mode;
            let mirror_id = if new_mode == CastMode::Mirror {
                g.selected_mirror_display_id
            } else {
                None
            };
            let plan = CaptureTargetPlan {
                mode: new_mode,
                window: if new_mode == CastMode::AppWindow {
                    planned_window
                } else {
                    None
                },
                mirror_display_id: mirror_id,
                mirror_aspect_mode: g.mirror_aspect_mode,
                extend_preset: g.selected_preset.clamped(Some(&session.device)),
                mirror_resolution_preset: g
                    .mirror_resolution_preset
                    .clamped(Some(&session.device)),
                window_resolution_preset: g
                    .window_resolution_preset
                    .clamped(Some(&session.device)),
                audio_enabled: g.audio_to_tv_enabled,
            };

            // Strict privacy & atomicity: STOP existing audio and screen capture FIRST before starting the new target.
            g.capture_generation = g.capture_generation.wrapping_add(1);
            let generation = g.capture_generation;
            g.switching_generation = Some(generation);
            g.active_audio_scope = None;
            g.audio_share_status = AudioShareStatus::Off;
            (plan, generation)
        };

        self.active_capture_token.set(None);
        self.primary_audio_gate.store(false, Ordering::SeqCst);
        self.send_queue.reset(false);
        self.audio_capturer.stop_capture();
        self.screen_capturer.stop_capture().await;

        if !self.check_epoch_and_plan(op_id, generation, &plan) {
            return;
        }

        let result: Result<(), String> = async {
            let driver_preset = self
                .inner
                .lock()
                .unwrap()
                .matched(&session.device, Some(session.codec))
                .unwrap_or(plan.extend_preset);
            let (capture_target, desired_audio_scope, active_display_id, active_window) =
                match plan.mode {
                    CastMode::Extend => {
                        let display_id = if self.virtual_display.is_hardware_mirror_active() {
                            self.destroy_owned_virtual_display_async(Some(op_id)).await;
                            if !self.check_epoch_and_plan(op_id, generation, &plan) {
                                return Ok(());
                            }
                            self.inner.lock().unwrap().virtual_display_owner_op_id = Some(op_id);
                            let handle = self
                                .virtual_display
                                .create_display(
                                    &session.device.id,
                                    &session.device.room_name,
                                    driver_preset,
                                )
                                .map_err(|e| e.to_string())?;
                            handle.display_id
                        } else if let Some(existing) = self.virtual_display.active_display() {
                            self.inner.lock().unwrap().virtual_display_owner_op_id = Some(op_id);
                            self.virtual_display
                                .update_preset(driver_preset)
                                .map_err(|e| e.to_string())?;
                            existing.display_id
                        } else {
                            self.inner.lock().unwrap().virtual_display_owner_op_id = Some(op_id);
                            let handle = self
                                .virtual_display
                                .create_display(
                                    &session.device.id,
                                    &session.device.room_name,
                                    driver_preset,
                                )
                                .map_err(|e| e.to_string())?;
                            handle.display_id
                        };
                        (
                            CaptureTarget::Display {
                                id: display_id,
                                preserves_aspect_ratio: true,
                                require_secondary: true,
                            },
                            AudioCaptureScope::SystemGlobal,
                            Some(display_id),
                            None,
                        )
                    }
                    CastMode::Mirror => {
                        if plan.mirror_aspect_mode == MirrorAspectMode::Fit16x9 {
                            let physical_mirror_id = self
                                .require_mirror_display_id(plan.mirror_display_id)
                                .map_err(|e| e.to_string())?;
                            let display_id = if self.virtual_display.is_hardware_mirror_active()
                                && self.virtual_display.mirrored_physical_display_id()
                                    == Some(physical_mirror_id)
                            {
                                if let Some(existing) = self.virtual_display.active_display() {
                                    self.inner.lock().unwrap().virtual_display_owner_op_id =
                                        Some(op_id);
                                    existing.display_id
                                } else {
                                    self.inner.lock().unwrap().virtual_display_owner_op_id =
                                        Some(op_id);
                                    let handle = self
                                        .virtual_display
                                        .start_hardware_mirror_16x9(
                                            physical_mirror_id,
                                            &session.device.id,
                                            &session.device.room_name,
                                        )
                                        .await
                                        .map_err(|e| e.to_string())?;
                                    if !self.check_epoch_and_plan(op_id, generation, &plan) {
                                        self.cleanup_orphaned_hardware_mirror(&handle, op_id).await;
                                        return Ok(());
                                    }
                                    handle.display_id
                                }
                            } else {
                                if self.virtual_display.active_display().is_some() {
                                    self.destroy_owned_virtual_display_async(Some(op_id)).await;
                                    if !self.check_epoch_and_plan(op_id, generation, &plan) {
                                        return Ok(());
                                    }
                                }
                                self.inner.lock().unwrap().virtual_display_owner_op_id =
                                    Some(op_id);
                                let handle = self
                                    .virtual_display
                                    .start_hardware_mirror_16x9(
                                        physical_mirror_id,
                                        &session.device.id,
                                        &session.device.room_name,
                                    )
                                    .await
                                    .map_err(|e| e.to_string())?;
                                if !self.check_epoch_and_plan(op_id, generation, &plan) {
                                    self.cleanup_orphaned_hardware_mirror(&handle, op_id).await;
                                    return Ok(());
                                }
                                handle.display_id
                            };
                            (
                                CaptureTarget::Display {
                                    id: display_id,
                                    preserves_aspect_ratio: true,
                                    require_secondary: false,
                                },
                                AudioCaptureScope::SystemGlobal,
                                Some(display_id),
                                None,
                            )
                        } else {
                            self.destroy_owned_virtual_display_async(Some(op_id)).await;
                            if !self.check_epoch_and_plan(op_id, generation, &plan) {
                                return Ok(());
                            }
                            let mirror_id = self
                                .require_mirror_display_id(plan.mirror_display_id)
                                .map_err(|e| e.to_string())?;
                            (
                                CaptureTarget::Display {
                                    id: mirror_id,
                                    preserves_aspect_ratio: true,
                                    require_secondary: false,
                                },
                                AudioCaptureScope::SystemGlobal,
                                Some(mirror_id),
                                None,
                            )
                        }
                    }
                    CastMode::AppWindow => {
                        self.destroy_owned_virtual_display_async(Some(op_id)).await;
                        if !self.check_epoch_and_plan(op_id, generation, &plan) {
                            return Ok(());
                        }
                        let window = plan
                            .window
                            .clone()
                            .ok_or_else(|| "请先选择要共享的应用窗口".to_string())?;
                        let on_closed = self.make_window_closed_callback(generation);
                        let scope = AudioCaptureScope::ProcessTree {
                            pid: window.owning_pid,
                            app_name: window.app_name.clone(),
                        };
                        (
                            CaptureTarget::Window {
                                id: window.id,
                                on_closed,
                            },
                            scope,
                            None,
                            Some(window),
                        )
                    }
                };

            let (width, height, fps) = {
                let g = self.inner.lock().unwrap();
                Self::desired_resolution_locked(
                    &g,
                    &plan,
                    Some(&session.device),
                    Some(session.codec),
                )
            };

            let (width, height, fps) = self.driver_dimensions(plan.mode, (width, height, fps));
            self.session_clock.reset();
            self.transport
                .send_switch_mode(plan.mode, width, height, fps)
                .await
                .map_err(|e| e.to_string())?;
            if !self.check_epoch_and_plan(op_id, generation, &plan) {
                return Ok(());
            }

            self.start_capture_for_target(
                capture_target,
                width,
                height,
                fps,
                session.codec,
                op_id,
                generation,
            )
            .await?;
            if !self.check_epoch_and_plan(op_id, generation, &plan) {
                return Ok(());
            }

            let audio_enabled = self.inner.lock().unwrap().audio_to_tv_enabled;
            self.configure_audio_for_active_session(
                plan.mode,
                desired_audio_scope,
                active_window.as_ref().map(|w| w.app_name.as_str()),
                audio_enabled,
                op_id,
                generation,
            )
            .await;
            if !self.check_epoch_and_plan(op_id, generation, &plan) {
                return Ok(());
            }

            {
                let mut g = self.inner.lock().unwrap();
                session.mode = plan.mode;
                session.width = width;
                session.height = height;
                session.fps = fps;
                session.display_id = active_display_id;
                session.window_id = active_window.as_ref().map(|w| w.id);
                session.window_title = active_window.as_ref().map(|w| w.display_title().to_string());
                session.window_app_name = active_window.as_ref().map(|w| w.app_name.clone());
                if g.capture_generation != generation || g.connect_operation_id != op_id {
                    return Ok(());
                }
                g.switching_generation = None;
                g.active_session = Some(session.clone());
                g.telemetry.bitrate_kbps = StreamQualityTier::recommended_bitrate_kbps(
                    width,
                    height,
                    session.codec,
                    g.quality_tier,
                );
                g.state = CastSessionState::Streaming { session };
            }
            self.notify_change();
            Ok(())
        }
        .await;

        if let Err(err) = result {
            let matches_epoch = {
                let g = self.inner.lock().unwrap();
                g.connect_operation_id == op_id && g.capture_generation == generation
            };
            if matches_epoch {
                self.teardown_pipeline_and_transport(
                    DisconnectReason::UserDisconnect,
                    Some(op_id),
                    Some(op_id),
                )
                .await;
                {
                    let mut g = self.inner.lock().unwrap();
                    if g.connect_operation_id == op_id {
                        g.active_connect_owner_id = None;
                        g.last_error = Some(err);
                        g.state = CastSessionState::Idle;
                    }
                }
                self.notify_change();
            }
        }
    }

    pub async fn update_extend_preset(self: &Arc<Self>, preset: VirtualDisplayPreset) {
        let target = self.active_target_device();
        let clamped = preset.clamped(target.as_ref());
        let (changed, should_switch, should_mutate) = {
            let mut g = self.inner.lock().unwrap();
            if g.selected_preset == clamped {
                return;
            }
            g.selected_preset = clamped;
            let streaming = g.active_session.is_some()
                && g.selected_mode == CastMode::Extend
                && matches!(g.state, CastSessionState::Streaming { .. });
            let mutate = g.selected_mode == CastMode::Extend;
            (true, streaming, mutate)
        };
        if changed {
            self.notify_change();
        }
        if should_switch {
            self.switch_mode(CastMode::Extend).await;
        } else if should_mutate {
            self.handle_target_mutation_while_not_streaming().await;
        }
    }

    pub async fn select_mirror_display(self: &Arc<Self>, display_id: u32) {
        let (should_switch, should_mutate) = {
            let mut g = self.inner.lock().unwrap();
            g.selected_mirror_display_id = Some(display_id);
            g.has_explicit_mirror_selection = true;
            g.last_error = None;
            let streaming = g.active_session.is_some()
                && g.selected_mode == CastMode::Mirror
                && matches!(g.state, CastSessionState::Streaming { .. });
            let mutate = g.selected_mode == CastMode::Mirror;
            (streaming, mutate)
        };
        self.notify_change();
        if should_switch {
            self.switch_mode(CastMode::Mirror).await;
        } else if should_mutate {
            self.handle_target_mutation_while_not_streaming().await;
        }
    }

    pub async fn update_mirror_aspect_mode(self: &Arc<Self>, aspect_mode: MirrorAspectMode) {
        let (should_switch, should_mutate) = {
            let mut g = self.inner.lock().unwrap();
            if g.mirror_aspect_mode == aspect_mode {
                return;
            }
            g.mirror_aspect_mode = aspect_mode;
            g.last_error = None;
            let streaming = g.active_session.is_some()
                && g.selected_mode == CastMode::Mirror
                && matches!(g.state, CastSessionState::Streaming { .. });
            let mutate = g.selected_mode == CastMode::Mirror;
            (streaming, mutate)
        };
        self.notify_change();
        if should_switch {
            self.switch_mode(CastMode::Mirror).await;
        } else if should_mutate {
            self.handle_target_mutation_while_not_streaming().await;
        }
    }

    pub async fn update_mirror_resolution_preset(
        self: &Arc<Self>,
        preset: MirrorResolutionPreset,
    ) {
        let target = self.active_target_device();
        let clamped = preset.clamped(target.as_ref());
        let (should_switch, should_mutate) = {
            let mut g = self.inner.lock().unwrap();
            if g.mirror_resolution_preset == clamped {
                return;
            }
            g.mirror_resolution_preset = clamped;
            g.last_error = None;
            let streaming = g.active_session.is_some()
                && g.selected_mode == CastMode::Mirror
                && matches!(g.state, CastSessionState::Streaming { .. });
            let mutate = g.selected_mode == CastMode::Mirror;
            (streaming, mutate)
        };
        self.notify_change();
        if should_switch {
            self.switch_mode(CastMode::Mirror).await;
        } else if should_mutate {
            self.handle_target_mutation_while_not_streaming().await;
        }
    }

    pub async fn update_window_resolution_preset(
        self: &Arc<Self>,
        preset: MirrorResolutionPreset,
    ) {
        let target = self.active_target_device();
        let clamped = preset.clamped(target.as_ref());
        let (should_switch, should_mutate) = {
            let mut g = self.inner.lock().unwrap();
            if g.window_resolution_preset == clamped {
                return;
            }
            g.window_resolution_preset = clamped;
            g.last_error = None;
            let streaming = g.active_session.is_some()
                && g.selected_mode == CastMode::AppWindow
                && matches!(g.state, CastSessionState::Streaming { .. });
            let mutate = g.selected_mode == CastMode::AppWindow;
            (streaming, mutate)
        };
        self.notify_change();
        if should_switch {
            self.switch_mode(CastMode::AppWindow).await;
        } else if should_mutate {
            self.handle_target_mutation_while_not_streaming().await;
        }
    }

    pub fn update_quality_tier(&self, tier: StreamQualityTier) {
        let maybe_update = {
            let mut g = self.inner.lock().unwrap();
            g.quality_tier = tier;
            if let CastSessionState::Streaming { session } = &g.state {
                let d = session.device.clone();
                if g.matched(&d, Some(session.codec)).is_some() {
                    g.screen_options.quality = Some(tier);
                    if let Err(e) = self.save_screen(&g, &d) {
                        g.last_error = Some(e);
                    }
                }
            }
            let computed = g.active_session.as_ref().map(|session| {
                (
                    StreamQualityTier::recommended_bitrate_kbps(
                        session.width,
                        session.height,
                        session.codec,
                        tier,
                    ),
                    tier.encoder_quality(),
                )
            });
            if let Some((target_kbps, _)) = computed {
                g.telemetry.bitrate_kbps = target_kbps;
                g.report_video_target(target_kbps, None);
            }
            computed
        };
        if let Some((kbps, quality)) = maybe_update {
            self.screen_capturer.update_encoding_quality(kbps, quality);
            self.screen_capturer.request_key_frame();
        }
        self.notify_change();
    }

    pub async fn set_audio_quality(&self, hz: u32) {
        if !matches!(hz, 16_000 | 24_000 | 32_000 | 48_000) {
            return;
        }
        {
            let mut g = self.inner.lock().unwrap();
            if g.audio_quality_hz == hz {
                return;
            }
            g.audio_quality_hz = hz;
        }
        self.notify_change();
        self.sync_audio_quality().await;
    }

    async fn sync_audio_quality(&self) {
        // A quality change can race a handshake or another change while
        // waiting for Opus. Apply the latest preference to this session only.
        loop {
            let (session_id, hz) = {
                let g = self.inner.lock().unwrap();
                let Some(session) = &g.active_session else { return };
                (session.session_id.clone(), g.audio_quality_hz)
            };
            self.transport.set_audio_quality(&session_id, hz).await;
            let g = self.inner.lock().unwrap();
            if g.audio_quality_hz == hz
                || !g.active_session.as_ref().is_some_and(|s| s.session_id == session_id)
            {
                return;
            }
        }
    }

    pub async fn set_audio_to_tv(&self, enabled: bool) {
        if !enabled {
            let has_active = {
                let mut g = self.inner.lock().unwrap();
                g.audio_to_tv_enabled = false;
                g.active_audio_scope = None;
                g.audio_share_status = AudioShareStatus::Off;
                g.active_session.is_some()
            };
            self.primary_audio_gate.store(false, Ordering::SeqCst);
            self.audio_capturer.stop_capture();
            self.send_queue.clear_pending_audio();
            self.notify_change();

            if has_active {
                if let Err(err) = self.transport.send_set_audio(false).await {
                    self.inner.lock().unwrap().last_error = Some(err.to_string());
                    self.notify_change();
                }
            }
            return;
        }

        let (session, op_id, generation) = {
            let mut g = self.inner.lock().unwrap();
            g.audio_to_tv_enabled = true;
            let Some(session) = g.active_session.clone() else {
                drop(g);
                self.notify_change();
                return;
            };
            (session, g.connect_operation_id, g.capture_generation)
        };
        self.notify_change();

        if let Err(err) = self.transport.send_set_audio(true).await {
            {
                let mut g = self.inner.lock().unwrap();
                g.audio_share_status = AudioShareStatus::VideoOnlySilent {
                    reason: err.to_string(),
                };
                g.last_error = Some(err.to_string());
            }
            self.notify_change();
            return;
        }

        let scope = {
            let g = self.inner.lock().unwrap();
            if g.connect_operation_id != op_id
                || g.capture_generation != generation
                || g.switching_generation == Some(generation)
                || g.active_session.is_none()
                || !g.audio_to_tv_enabled
            {
                return;
            }
            Self::resolved_audio_scope_locked(&g, &session)
        };

        let Some(scope) = scope else {
            self.inner.lock().unwrap().audio_share_status = AudioShareStatus::VideoOnlySilent {
                reason: "未找到目标应用音频范围".to_string(),
            };
            self.notify_change();
            return;
        };

        self.configure_audio_for_active_session(
            session.mode,
            scope,
            session.window_app_name.as_deref(),
            true,
            op_id,
            generation,
        )
        .await;
    }

    pub fn set_dual_audio(&self, enabled: bool) {
        let should_update = {
            let mut g = self.inner.lock().unwrap();
            g.dual_audio_enabled = enabled;
            g.active_session.is_some() && g.audio_to_tv_enabled
        };

        if should_update {
            match self.audio_capturer.update_mute_local_output(!enabled) {
                Ok(()) => {
                    let mut g = self.inner.lock().unwrap();
                    match g.audio_share_status.clone() {
                        AudioShareStatus::SystemAudioActive { .. } => {
                            g.audio_share_status = AudioShareStatus::SystemAudioActive {
                                local_muted: !enabled,
                            };
                        }
                        AudioShareStatus::AppAudioActive { app_name, .. } => {
                            g.audio_share_status = AudioShareStatus::AppAudioActive {
                                app_name,
                                local_muted: !enabled,
                            };
                        }
                        _ => {}
                    }
                }
                Err(err) => {
                    self.inner.lock().unwrap().last_error = Some(err.to_string());
                }
            }
        }
        self.notify_change();
    }

    pub async fn disconnect(&self) {
        let (prev_owner, prev_display_owner, teardown_epoch) = {
            let mut g = self.inner.lock().unwrap();
            let prev_owner = g.transport_owner_op_id;
            let prev_display_owner = g.virtual_display_owner_op_id;
            g.active_connect_owner_id = None;
            g.pending_pin_plan = None;
            g.pending_connect_device_awaiting_window = None;
            g.connect_operation_id = g.connect_operation_id.wrapping_add(1);
            let epoch = g.connect_operation_id;
            g.pending_cert_verification = None;
            g.is_submitting_pin = false;
            g.state = CastSessionState::Idle;
            (prev_owner, prev_display_owner, epoch)
        };
        self.cancel_grace_task();
        self.notify_change();

        self.teardown_pipeline_and_transport(
            DisconnectReason::UserDisconnect,
            prev_owner,
            prev_display_owner,
        )
        .await;

        {
            let mut g = self.inner.lock().unwrap();
            if g.connect_operation_id == teardown_epoch {
                g.state = CastSessionState::Idle;
            }
        }
        self.notify_change();
    }

    pub async fn handle_system_sleep_or_screen_lock(&self) {
        let (should_teardown, prev_owner, prev_display_owner, teardown_epoch) = {
            let mut g = self.inner.lock().unwrap();
            let prev_owner = g.transport_owner_op_id;
            let prev_display_owner = g.virtual_display_owner_op_id;
            let has_grace = self.grace_task.lock().unwrap().is_some();
            let should_teardown = match g.state {
                CastSessionState::Connecting { .. }
                | CastSessionState::PinRequired { .. }
                | CastSessionState::Streaming { .. }
                | CastSessionState::ReconnectingGrace { .. } => true,
                CastSessionState::Idle | CastSessionState::Preempted { .. } => {
                    g.active_session.is_some()
                        || has_grace
                        || prev_owner.is_some()
                        || prev_display_owner.is_some()
                }
            };

            g.connect_operation_id = g.connect_operation_id.wrapping_add(1);
            let epoch = g.connect_operation_id;
            g.active_connect_owner_id = None;
            g.pending_pin_plan = None;
            g.pending_connect_device_awaiting_window = None;
            g.pending_cert_verification = None;
            g.is_submitting_pin = false;
            if should_teardown {
                g.state = CastSessionState::Idle;
            }
            (should_teardown, prev_owner, prev_display_owner, epoch)
        };

        if !should_teardown {
            self.notify_change();
            return;
        }

        self.cancel_grace_task();
        self.notify_change();

        self.teardown_pipeline_and_transport(
            DisconnectReason::HostSleep,
            prev_owner,
            prev_display_owner,
        )
        .await;

        {
            let mut g = self.inner.lock().unwrap();
            if g.connect_operation_id == teardown_epoch {
                g.state = CastSessionState::Idle;
            }
        }
        self.notify_change();
    }

    pub fn clear_preempted_notice(&self) {
        let mut g = self.inner.lock().unwrap();
        if matches!(g.state, CastSessionState::Preempted { .. }) {
            g.state = CastSessionState::Idle;
            drop(g);
            self.notify_change();
        }
    }

    // --- Internal Pipeline ---

    fn make_capture_target_plan(
        &self,
        mode: CastMode,
        device: &DiscoveredDevice,
        mirror_display_id: Option<u32>,
        window: Option<ShareableWindowInfo>,
    ) -> CaptureTargetPlan {
        let g = self.inner.lock().unwrap();
        CaptureTargetPlan {
            mode,
            window: if mode == CastMode::AppWindow {
                window
            } else {
                None
            },
            mirror_display_id: if mode == CastMode::Mirror {
                mirror_display_id
            } else {
                None
            },
            mirror_aspect_mode: g.mirror_aspect_mode,
            extend_preset: g.selected_preset.clamped(Some(device)),
            mirror_resolution_preset: g.mirror_resolution_preset.clamped(Some(device)),
            window_resolution_preset: g.window_resolution_preset.clamped(Some(device)),
            audio_enabled: g.audio_to_tv_enabled,
        }
    }

    fn plan_matches_current_selection_locked(
        g: &ControllerState,
        plan: &CaptureTargetPlan,
    ) -> bool {
        if g.selected_mode != plan.mode {
            return false;
        }
        match plan.mode {
            CastMode::Extend => g.selected_preset == plan.extend_preset,
            CastMode::Mirror => {
                if g.mirror_aspect_mode != plan.mirror_aspect_mode {
                    return false;
                }
                if g.mirror_resolution_preset != plan.mirror_resolution_preset {
                    return false;
                }
                if let (Some(planned), Some(current)) =
                    (plan.mirror_display_id, g.selected_mirror_display_id)
                {
                    if planned != current {
                        return false;
                    }
                }
                true
            }
            CastMode::AppWindow => {
                if g.window_resolution_preset != plan.window_resolution_preset {
                    return false;
                }
                plan.window
                    .as_ref()
                    .is_some_and(|w| g.selected_window_id == Some(w.id))
            }
        }
    }

    fn check_epoch_and_plan(&self, op_id: u64, generation: u64, plan: &CaptureTargetPlan) -> bool {
        let g = self.inner.lock().unwrap();
        g.connect_operation_id == op_id
            && g.capture_generation == generation
            && g.active_session.is_some()
            && Self::plan_matches_current_selection_locked(&g, plan)
    }

    fn handle_target_mutation_while_not_streaming<'a>(
        self: &'a Arc<Self>,
    ) -> std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send + 'a>> {
        Box::pin(async move {
            let (target_device, should_teardown) = {
                let g = self.inner.lock().unwrap();
                match &g.state {
                    CastSessionState::Connecting { device }
                    | CastSessionState::PinRequired { device, .. } => (device.clone(), true),
                    CastSessionState::Idle => {
                        let Some(parked) = g.pending_connect_device_awaiting_window.clone() else {
                            return;
                        };
                        (parked, false)
                    }
                    CastSessionState::Streaming { .. }
                    | CastSessionState::ReconnectingGrace { .. }
                    | CastSessionState::Preempted { .. } => return,
                }
            };

            if should_teardown {
                let (prev_transport, prev_display, mutation_epoch, needs_window) = {
                    let mut g = self.inner.lock().unwrap();
                    let prev_t = g.transport_owner_op_id;
                    let prev_d = g.virtual_display_owner_op_id;
                    g.connect_operation_id = g.connect_operation_id.wrapping_add(1);
                    let epoch = g.connect_operation_id;
                    g.active_connect_owner_id = None;
                    g.pending_pin_plan = None;
                    g.is_submitting_pin = false;
                    let needs_window = g.selected_mode == CastMode::AppWindow
                        && g.selected_window_id
                            .and_then(|id| g.shareable_windows.iter().find(|w| w.id == id))
                            .is_none();
                    if needs_window {
                        g.pending_connect_device_awaiting_window = Some(target_device.clone());
                    } else {
                        g.pending_connect_device_awaiting_window = None;
                    }
                    g.state = CastSessionState::Idle;
                    (prev_t, prev_d, epoch, needs_window)
                };
                self.cancel_grace_task();
                self.teardown_pipeline_and_transport(
                    DisconnectReason::UserDisconnect,
                    prev_transport,
                    prev_display,
                )
                .await;
                if needs_window {
                    self.notify_change();
                    return;
                }
                if self.current_connect_operation_id() != mutation_epoch {
                    return;
                }
                self.connect(target_device).await;
            } else {
                let needs_window = self.selected_mode() == CastMode::AppWindow
                    && self.selected_window().is_none();
                if needs_window {
                    return;
                }
                self.inner
                    .lock()
                    .unwrap()
                    .pending_connect_device_awaiting_window = None;
                self.connect(target_device).await;
            }
        })
    }

    async fn start_streaming_pipeline(
        self: &Arc<Self>,
        device: DiscoveredDevice,
        welcome: SessionWelcome,
        op_id: u64,
        plan: CaptureTargetPlan,
    ) -> Result<(), String> {
        self.capture_runtime_handle();
        let remote = self.transport.display_state(&welcome.session_id).await;
        let (width, height, fps, generation, driver_preset) = {
            let mut g = self.inner.lock().unwrap();
            if g.connect_operation_id != op_id
                || !Self::plan_matches_current_selection_locked(&g, &plan)
            {
                return Ok(());
            }
            if remote.as_ref().is_some_and(|r| r.current.is_none()) {
                return Err("目标显示器已断开，请在接收端重新选择".into());
            }
            g.remote = remote;
            g.base_quality = g.quality_tier;
            if let Some((_, options)) = g.pending_screen.take().filter(|(id, _)| id == &device.id) {
                g.screen_options = options;
                if let Err(error) = self.save_screen(&g, &device) {
                    g.last_error = Some(error)
                }
            } else {
                g.screen_options = self.load_screen(&g, &device);
                g.quality_tier = g.screen_options.quality.unwrap_or(g.base_quality);
            }
            let dims = Self::desired_resolution_locked(
                &g,
                &plan,
                Some(&device),
                Some(welcome.selected_codec),
            );
            g.capture_generation = g.capture_generation.wrapping_add(1);
            (
                dims.0,
                dims.1,
                dims.2,
                g.capture_generation,
                g.matched(&device, Some(welcome.selected_codec))
                    .unwrap_or(plan.extend_preset),
            )
        };

        let (capture_target, desired_audio_scope, active_display_id, active_window) =
            match plan.mode {
                CastMode::Extend => {
                    if self.virtual_display.is_hardware_mirror_active() {
                        self.inner.lock().unwrap().virtual_display_owner_op_id = None;
                        self.virtual_display.stop_and_destroy_display().await;
                        if !self.check_pre_session_epoch(op_id, generation, &plan) {
                            return Ok(());
                        }
                    }
                    self.inner.lock().unwrap().virtual_display_owner_op_id = Some(op_id);
                    let handle = self
                        .virtual_display
                        .create_display(&device.id, &device.room_name, driver_preset)
                        .map_err(|e| e.to_string())?;
                    (
                        CaptureTarget::Display {
                            id: handle.display_id,
                            preserves_aspect_ratio: true,
                            require_secondary: true,
                        },
                        AudioCaptureScope::SystemGlobal,
                        Some(handle.display_id),
                        None,
                    )
                }
                CastMode::Mirror => {
                    let mirror_id = self
                        .require_mirror_display_id(plan.mirror_display_id)
                        .map_err(|e| e.to_string())?;
                    if plan.mirror_aspect_mode == MirrorAspectMode::Fit16x9 {
                        self.inner.lock().unwrap().virtual_display_owner_op_id = Some(op_id);
                        let handle = self
                            .virtual_display
                            .start_hardware_mirror_16x9(mirror_id, &device.id, &device.room_name)
                            .await
                            .map_err(|e| e.to_string())?;
                        if !self.check_pre_session_epoch(op_id, generation, &plan) {
                            self.cleanup_orphaned_hardware_mirror(&handle, op_id).await;
                            return Ok(());
                        }
                        (
                            CaptureTarget::Display {
                                id: handle.display_id,
                                preserves_aspect_ratio: true,
                                require_secondary: false,
                            },
                            AudioCaptureScope::SystemGlobal,
                            Some(handle.display_id),
                            None,
                        )
                    } else {
                        if self.inner.lock().unwrap().virtual_display_owner_op_id.is_some() {
                            self.inner.lock().unwrap().virtual_display_owner_op_id = None;
                            self.virtual_display.stop_and_destroy_display().await;
                            if !self.check_pre_session_epoch(op_id, generation, &plan) {
                                return Ok(());
                            }
                        }
                        (
                            CaptureTarget::Display {
                                id: mirror_id,
                                preserves_aspect_ratio: true,
                                require_secondary: false,
                            },
                            AudioCaptureScope::SystemGlobal,
                            Some(mirror_id),
                            None,
                        )
                    }
                }
                CastMode::AppWindow => {
                    if self.virtual_display.active_display().is_some() {
                        self.inner.lock().unwrap().virtual_display_owner_op_id = None;
                        self.virtual_display.stop_and_destroy_display().await;
                        if !self.check_pre_session_epoch(op_id, generation, &plan) {
                            return Ok(());
                        }
                    }
                    let window = plan
                        .window
                        .clone()
                        .ok_or_else(|| "未选择要共享的应用窗口".to_string())?;
                    let on_closed = self.make_window_closed_callback(generation);
                    let scope = AudioCaptureScope::ProcessTree {
                        pid: window.owning_pid,
                        app_name: window.app_name.clone(),
                    };
                    (
                        CaptureTarget::Window {
                            id: window.id,
                            on_closed,
                        },
                        scope,
                        None,
                        Some(window),
                    )
                }
            };

        let (width, height, fps) = self.driver_dimensions(plan.mode, (width, height, fps));
        if plan.mode == CastMode::Extend
            && matches!(driver_preset, VirtualDisplayPreset::Matched { .. })
        {
            self.transport
                .send_switch_mode(plan.mode, width, height, fps)
                .await
                .map_err(|e| e.to_string())?;
            if !self.check_pre_session_epoch(op_id, generation, &plan) {
                return Ok(());
            }
        }
        let session = ActiveCastSession {
            device,
            session_id: welcome.session_id,
            session_token: welcome.session_token,
            codec: welcome.selected_codec,
            grace_period_seconds: welcome.grace_period_seconds,
            mode: plan.mode,
            width,
            height,
            fps,
            display_id: active_display_id,
            window_id: active_window.as_ref().map(|w| w.id),
            window_title: active_window.as_ref().map(|w| w.display_title().to_string()),
            window_app_name: active_window.as_ref().map(|w| w.app_name.clone()),
        };

        {
            let mut g = self.inner.lock().unwrap();
            g.active_session = Some(session.clone());
            g.telemetry.bitrate_kbps = StreamQualityTier::recommended_bitrate_kbps(
                width,
                height,
                welcome.selected_codec,
                g.quality_tier,
            );
        }

        self.sync_audio_quality().await;
        if !self.check_epoch_and_plan(op_id, generation, &plan) {
            return Ok(());
        }
        self.session_clock.reset();
        self.send_queue.reset(true);

        self.start_capture_for_target(
            capture_target,
            width,
            height,
            fps,
            welcome.selected_codec,
            op_id,
            generation,
        )
        .await?;

        if !self.check_epoch_and_plan(op_id, generation, &plan) {
            return Ok(());
        }

        self.configure_audio_for_active_session(
            plan.mode,
            desired_audio_scope,
            active_window.as_ref().map(|w| w.app_name.as_str()),
            plan.audio_enabled,
            op_id,
            generation,
        )
        .await;

        if !self.check_epoch_and_plan(op_id, generation, &plan) {
            return Ok(());
        }

        if let Some(history) = self.connection_history.get() {
            history.remember_connection(&session.device);
        }
        let id = session.session_id.clone();
        self.inner.lock().unwrap().state = CastSessionState::Streaming { session };
        self.watch_display(op_id, id);
        self.notify_change();
        Ok(())
    }

    fn check_pre_session_epoch(
        &self,
        op_id: u64,
        generation: u64,
        plan: &CaptureTargetPlan,
    ) -> bool {
        let g = self.inner.lock().unwrap();
        g.connect_operation_id == op_id
            && g.capture_generation == generation
            && Self::plan_matches_current_selection_locked(&g, plan)
    }

    async fn configure_audio_for_active_session(
        &self,
        mode: CastMode,
        scope: AudioCaptureScope,
        app_name: Option<&str>,
        audio_enabled: bool,
        op_id: u64,
        generation: u64,
    ) {
        let (should_capture, dual_audio) = {
            let g = self.inner.lock().unwrap();
            (audio_enabled && g.audio_to_tv_enabled, g.dual_audio_enabled)
        };

        if !should_capture {
            self.primary_audio_gate.store(false, Ordering::SeqCst);
            self.audio_capturer.stop_capture();
            self.send_queue.clear_pending_audio();
            {
                let mut g = self.inner.lock().unwrap();
                g.active_audio_scope = None;
                g.audio_share_status = AudioShareStatus::Off;
            }
            self.notify_change();
            return;
        }

        // Strict privacy invariant: AppWindow MUST ONLY ever use ProcessTree scope, NEVER SystemGlobal!
        if mode == CastMode::AppWindow && matches!(scope, AudioCaptureScope::SystemGlobal) {
            self.primary_audio_gate.store(false, Ordering::SeqCst);
            self.audio_capturer.stop_capture();
            self.send_queue.clear_pending_audio();
            {
                let mut g = self.inner.lock().unwrap();
                g.active_audio_scope = None;
                g.audio_share_status = AudioShareStatus::VideoOnlySilent {
                    reason: "应用窗口共享不允许捕获系统全局音频，已保持静音以保护隐私".to_string(),
                };
            }
            self.notify_change();
            return;
        }

        let token = ActiveCaptureToken { op_id, generation };
        let token_box = self.active_capture_token.clone();
        let gate = Arc::clone(&self.primary_audio_gate);
        let queue_ref = Arc::clone(&self.send_queue);
        gate.store(true, Ordering::SeqCst);

        let callback = Arc::new(move |packet| {
            if token_box.matches(token) && gate.load(Ordering::SeqCst) {
                queue_ref.enqueue_audio(packet, Some(token));
            }
        });

        match self
            .audio_capturer
            .start_capture(scope.clone(), !dual_audio, callback)
            .await
        {
            Ok(()) => {
                let valid = {
                    let g = self.inner.lock().unwrap();
                    g.connect_operation_id == op_id
                        && g.capture_generation == generation
                        && g.audio_to_tv_enabled
                };
                if !valid {
                    self.primary_audio_gate.store(false, Ordering::SeqCst);
                    self.audio_capturer.stop_capture();
                    self.send_queue.clear_pending_audio();
                    self.inner.lock().unwrap().active_audio_scope = None;
                    return;
                }

                let is_primary_active = self.audio_capturer.is_primary_tap_active();
                {
                    let mut g = self.inner.lock().unwrap();
                    g.active_audio_scope = Some(scope);
                    if mode == CastMode::AppWindow {
                        let label = app_name
                            .filter(|s| !s.trim().is_empty())
                            .unwrap_or("所选应用")
                            .to_string();
                        if is_primary_active {
                            g.audio_share_status = AudioShareStatus::AppAudioActive {
                                app_name: label,
                                local_muted: !g.dual_audio_enabled,
                            };
                        } else {
                            g.audio_share_status =
                                AudioShareStatus::WaitingForAppAudio { app_name: label };
                        }
                    } else {
                        g.audio_share_status = AudioShareStatus::SystemAudioActive {
                            local_muted: !g.dual_audio_enabled,
                        };
                    }
                }
                self.notify_change();
            }
            Err(err) => {
                // Privacy + resilience invariant: audio error NEVER tears down video,
                // and NEVER falls back to SystemGlobal!
                self.primary_audio_gate.store(false, Ordering::SeqCst);
                self.send_queue.clear_pending_audio();
                {
                    let mut g = self.inner.lock().unwrap();
                    if g.connect_operation_id != op_id {
                        return;
                    }
                    g.active_audio_scope = None;
                    g.audio_share_status = AudioShareStatus::VideoOnlySilent {
                        reason: err.to_string(),
                    };
                    g.last_error = Some(format!("音频捕获未启用（画面投屏正常）：{err}"));
                }
                self.notify_change();
            }
        }
    }

    #[allow(clippy::too_many_arguments)]
    async fn start_capture_for_target(
        self: &Arc<Self>,
        target: CaptureTarget,
        width: u32,
        height: u32,
        fps: u32,
        codec: VideoCodec,
        op_id: u64,
        generation: u64,
    ) -> Result<(), String> {
        self.capture_runtime_handle();
        let quality_tier = {
            let g = self.inner.lock().unwrap();
            if g.connect_operation_id != op_id || g.capture_generation != generation {
                return Err("已取消".to_string());
            }
            g.quality_tier
        };

        let token = ActiveCaptureToken { op_id, generation };
        self.active_capture_token.set(Some(token));

        let token_box = self.active_capture_token.clone();
        let queue_ref = Arc::clone(&self.send_queue);
        let ctrl_weak = Arc::downgrade(self);

        let on_frame = Arc::new(move |frame: crate::traits::EncodedVideoFrame| {
            if !token_box.matches(token) {
                return;
            }
            let timing = frame.timing;
            queue_ref.enqueue_video(frame, Some(token));
            if let Some(ctrl) = ctrl_weak.upgrade() {
                ctrl.record_encoded_frame(token, timing);
            }
        });

        let config = VideoCaptureConfig {
            width,
            height,
            fps,
            codec,
            quality_tier,
            bitrate_kbps: StreamQualityTier::recommended_bitrate_kbps(
                width,
                height,
                codec,
                quality_tier,
            ),
        };

        // A single-slot channel coalesces updates from the WGC thread. The
        // control writer never runs in either media drain.
        let (tx, mut rx) = tokio::sync::watch::channel(DirectVideoProfile {
            tier: quality_tier, bitrate_mode: "abr", target_kbps: config.bitrate_kbps, fps,
        });
        let session_id = {
            let mut g = self.inner.lock().unwrap();
            if g.connect_operation_id != op_id || g.capture_generation != generation {
                return Err("已取消".into());
            }
            let id = g.active_session.as_ref().ok_or("已取消")?.session_id.clone();
            g.video_profile = Some(tx);
            id
        };
        let tokens = self.active_capture_token.clone();
        let transport = self.transport.clone();
        rx.mark_changed();
        self.spawn_on_runtime(async move {
            while rx.changed().await.is_ok() && tokens.matches(token) {
                let profile = *rx.borrow_and_update();
                transport.send_video_profile(&session_id, profile).await;
            }
        });

        if let Err(err) = self
            .screen_capturer
            .start_capture(target, config, on_frame)
            .await
        {
            let g = self.inner.lock().unwrap();
            if g.connect_operation_id == op_id && g.capture_generation == generation {
                self.active_capture_token.set(None);
            }
            return Err(err.to_string());
        }
        Ok(())
    }

    fn record_encoded_frame(&self, token: ActiveCaptureToken, timing: FrameTiming) {
        if !self.active_capture_token.matches(token) {
            return;
        }
        let stats = self.send_queue.stats();
        let is_primary_active = self.audio_capturer.is_primary_tap_active();
        let actual = self.screen_capturer.video_rate_readback().unwrap_or_default();
        let mut should_notify = false;
        {
            let mut g = self.inner.lock().unwrap();
            if g.connect_operation_id != token.op_id || g.capture_generation != token.generation {
                return;
            }
            if timing.fps > 0 && timing.target_kbps > 0 {
                g.report_video_target(timing.target_kbps, Some((&timing, actual)));
            }
            g.frame_counter += 1;
            if let AudioShareStatus::WaitingForAppAudio { ref app_name } = g.audio_share_status {
                if g.audio_to_tv_enabled && is_primary_active {
                    let name = app_name.clone();
                    let local_muted = !g.dual_audio_enabled;
                    g.audio_share_status = AudioShareStatus::AppAudioActive {
                        app_name: name,
                        local_muted,
                    };
                    should_notify = true;
                }
            }
            g.telemetry.dropped_video_frames = stats.dropped_video_frames;
            g.telemetry.dropped_audio_packets = stats.dropped_audio_packets;
            let elapsed = g.last_fps_sample.elapsed().as_secs_f64();
            if elapsed >= 1.0 {
                g.telemetry.fps = (g.frame_counter as f64) / elapsed;
                g.frame_counter = 0;
                g.last_fps_sample = Instant::now();
                should_notify = true;
            }
        }
        if should_notify {
            self.notify_change();
        }
    }

    fn make_window_closed_callback(
        self: &Arc<Self>,
        generation: u64,
    ) -> Arc<dyn Fn() + Send + Sync> {
        let ctrl_weak = Arc::downgrade(self);
        Arc::new(move || {
            if let Some(ctrl) = ctrl_weak.upgrade() {
                let ctrl_for_task = Arc::clone(&ctrl);
                let _ = ctrl.spawn_on_runtime(async move {
                    ctrl_for_task.handle_active_window_closed(generation).await;
                });
            }
        })
    }

    async fn handle_active_window_closed(&self, generation: u64) {
        let (prev_owner, prev_display_owner, teardown_epoch) = {
            let mut g = self.inner.lock().unwrap();
            if g.capture_generation != generation || g.active_session.is_none() {
                return;
            }
            let prev_owner = g.transport_owner_op_id;
            let prev_display_owner = g.virtual_display_owner_op_id;
            g.connect_operation_id = g.connect_operation_id.wrapping_add(1);
            let epoch = g.connect_operation_id;
            g.active_connect_owner_id = None;
            g.pending_pin_plan = None;
            g.pending_connect_device_awaiting_window = None;
            (prev_owner, prev_display_owner, epoch)
        };
        self.cancel_grace_task();
        self.teardown_pipeline_and_transport(
            DisconnectReason::WindowClosed,
            prev_owner,
            prev_display_owner,
        )
        .await;
        {
            let mut g = self.inner.lock().unwrap();
            if g.connect_operation_id == teardown_epoch {
                g.last_error = Some(WINDOW_CLOSED_ERROR_MESSAGE.to_string());
                g.state = CastSessionState::Idle;
            }
        }
        self.notify_change();
    }

    async fn handle_transport_event(self: &Arc<Self>, expected_op_id: u64, event: TransportEvent) {
        if self.inner.lock().unwrap().transport_owner_op_id != Some(expected_op_id) {
            return;
        }
        match event {
            TransportEvent::ForceKeyFrameRequested => {
                self.screen_capturer.request_key_frame();
            }
            TransportEvent::BitrateHint { target_kbps } => {
                let quality = {
                    let mut g = self.inner.lock().unwrap();
                    if target_kbps == 0 || g.active_session.is_none() { return; }
                    g.telemetry.bitrate_kbps = target_kbps;
                    g.report_video_target(target_kbps, None);
                    g.quality_tier.encoder_quality()
                };
                self.screen_capturer.update_encoding_quality(target_kbps, quality);
                self.notify_change();
            }
            TransportEvent::RttUpdated { rtt_ms } => {
                self.inner.lock().unwrap().telemetry.rtt_ms = Some(rtt_ms);
                self.notify_change();
            }
            TransportEvent::TransportModeChanged(mode) => {
                self.inner.lock().unwrap().telemetry.transport = mode;
                self.notify_change();
            }
            TransportEvent::Preempted { by_client_name } => {
                self.finish_host_session(expected_op_id, Some(by_client_name)).await;
            }
            TransportEvent::TerminatedByHost { .. } => {
                self.finish_host_session(expected_op_id, None).await;
            }
            TransportEvent::ConnectionDropped => {
                self.begin_reconnect_grace_window().await;
            }
        }
    }

    async fn finish_host_session(&self, owner: u64, preempted_by: Option<String>) {
        let display_owner = {
            let mut g = self.inner.lock().unwrap();
            if g.transport_owner_op_id != Some(owner) { return; }
            g.connect_operation_id = g.connect_operation_id.wrapping_add(1);
            g.active_connect_owner_id = None;
            g.transport_owner_op_id = None;
            g.pending_pin_plan = None;
            g.pending_connect_device_awaiting_window = None;
            g.capture_generation = g.capture_generation.wrapping_add(1);
            g.active_session = None;
            g.switching_generation = None;
            g.remote = None;
            g.video_profile = None;
            g.active_audio_scope = None;
            g.audio_share_status = AudioShareStatus::Off;
            g.telemetry = TelemetrySnapshot::default();
            g.state = match preempted_by {
                Some(by) => CastSessionState::Preempted { by },
                None => {
                    g.last_error = Some(HOST_TERMINATED_ERROR_MESSAGE.to_string());
                    CastSessionState::Idle
                }
            };
            g.virtual_display_owner_op_id
        };
        self.cancel_grace_task();
        self.active_capture_token.set(None);
        self.primary_audio_gate.store(false, Ordering::SeqCst);
        self.send_queue.reset(false);
        self.audio_capturer.stop_capture();
        self.destroy_owned_virtual_display_sync(display_owner);
        self.notify_change();
        self.screen_capturer.stop_capture().await;
    }

    async fn begin_reconnect_grace_window(self: &Arc<Self>) {
        if self.grace_task.lock().unwrap().is_some() {
            return;
        }
        let (session, op_id) = {
            let mut g = self.inner.lock().unwrap();
            let Some(session) = g.active_session.clone() else {
                return;
            };
            let op_id = g.connect_operation_id;
            g.capture_generation = g.capture_generation.wrapping_add(1);
            (session, op_id)
        };

        self.active_capture_token.set(None);
        self.send_queue.reset(false);
        // Pause screen capture while preserving VDD and window selection!
        self.screen_capturer.stop_capture().await;

        {
            let mut g = self.inner.lock().unwrap();
            if g.connect_operation_id != op_id || g.active_session.is_none() {
                return;
            }
            let total_seconds = session.grace_period_seconds.max(1);
            g.state = CastSessionState::ReconnectingGrace {
                session: session.clone(),
                remaining_seconds: total_seconds,
            };
        }
        self.notify_change();

        let ctrl = Arc::clone(self);
        let handle = self
            .spawn_on_runtime(async move {
            let total_seconds = session.grace_period_seconds.max(1);
            let tick = ctrl.config.grace_tick_interval;
            let total_duration = ctrl
                .config
                .grace_duration_override
                .unwrap_or_else(|| tick.saturating_mul(total_seconds));
            let deadline = Instant::now() + total_duration;

            while ctrl.current_connect_operation_id() == op_id {
                if let Some(fatal_err) = ctrl.validate_preserved_reconnect_target(&session) {
                    *ctrl.grace_task.lock().unwrap() = None;
                    ctrl.teardown_pipeline_and_transport(
                        DisconnectReason::GraceExpired,
                        Some(op_id),
                        Some(op_id),
                    )
                    .await;
                    {
                        let mut g = ctrl.inner.lock().unwrap();
                        if g.connect_operation_id == op_id {
                            g.active_connect_owner_id = None;
                            g.last_error = Some(fatal_err.to_string());
                            g.state = CastSessionState::Idle;
                        }
                    }
                    ctrl.notify_change();
                    return;
                }

                let now = Instant::now();
                if now >= deadline {
                    break;
                }
                let remaining = deadline.saturating_duration_since(now);
                let remaining_secs = ((remaining.as_secs_f64() / tick.as_secs_f64()).ceil() as u32)
                    .clamp(1, total_seconds);
                {
                    let mut g = ctrl.inner.lock().unwrap();
                    if g.connect_operation_id != op_id {
                        return;
                    }
                    g.state = CastSessionState::ReconnectingGrace {
                        session: session.clone(),
                        remaining_seconds: remaining_secs,
                    };
                }
                ctrl.notify_change();

                let attempt_timeout = ctrl.config.resume_attempt_timeout.min(remaining);
                let resume_res = ctrl
                    .resume_session_with_timeout(
                        &session.device,
                        &session.session_id,
                        &session.session_token,
                        attempt_timeout,
                    )
                    .await;

                if ctrl.current_connect_operation_id() != op_id {
                    return;
                }

                if resume_res.is_ok() {
                    ctrl.sync_audio_quality().await;
                    if ctrl.current_connect_operation_id() != op_id {
                        return;
                    }
                    if let Some(fatal_err) = ctrl.validate_preserved_reconnect_target(&session) {
                        *ctrl.grace_task.lock().unwrap() = None;
                        ctrl.teardown_pipeline_and_transport(
                            DisconnectReason::GraceExpired,
                            Some(op_id),
                            Some(op_id),
                        )
                        .await;
                        {
                            let mut g = ctrl.inner.lock().unwrap();
                            if g.connect_operation_id == op_id {
                                g.active_connect_owner_id = None;
                                g.last_error = Some(fatal_err.to_string());
                                g.state = CastSessionState::Idle;
                            }
                        }
                        ctrl.notify_change();
                        return;
                    }

                    let generation = {
                        let mut g = ctrl.inner.lock().unwrap();
                        g.capture_generation = g.capture_generation.wrapping_add(1);
                        g.capture_generation
                    };

                    let target_res: Result<CaptureTarget, TransportError> = match session.mode {
                        CastMode::Extend => match ctrl.virtual_display.active_display() {
                            Some(disp) => Ok(CaptureTarget::Display {
                                id: disp.display_id,
                                preserves_aspect_ratio: true,
                                require_secondary: true,
                            }),
                            None => Err(TransportError::TargetDisplayUnavailable(
                                session.display_id.unwrap_or(0),
                            )),
                        },
                        CastMode::Mirror => match session.display_id {
                            Some(id) => Ok(CaptureTarget::Display {
                                id,
                                preserves_aspect_ratio: true,
                                require_secondary: false,
                            }),
                            None => Err(TransportError::TargetDisplayUnavailable(0)),
                        },
                        CastMode::AppWindow => {
                            let window_id = session
                                .window_id
                                .or_else(|| ctrl.inner.lock().unwrap().selected_window_id);
                            match window_id {
                                Some(wid) => {
                                    ctrl.inner.lock().unwrap().selected_window_id = Some(wid);
                                    Ok(CaptureTarget::Window {
                                        id: wid,
                                        on_closed: ctrl.make_window_closed_callback(generation),
                                    })
                                }
                                None => Err(TransportError::ProtocolError(
                                    "未找到原共享窗口".to_string(),
                                )),
                            }
                        }
                    };

                    match target_res {
                        Ok(target) => {
                            ctrl.session_clock.reset();
                            ctrl.send_queue.reset(false);
                            if ctrl
                                .start_capture_for_target(
                                    target,
                                    session.width,
                                    session.height,
                                    session.fps,
                                    session.codec,
                                    op_id,
                                    generation,
                                )
                                .await
                                .is_ok()
                            {
                                // Request immediate CSD + IDR keyframe on reconnect resume!
                                ctrl.screen_capturer.request_key_frame();

                                let audio_plan = {
                                    let g = ctrl.inner.lock().unwrap();
                                    if g.connect_operation_id != op_id {
                                        None
                                    } else if g.audio_to_tv_enabled {
                                        g.active_audio_scope
                                            .clone()
                                            .or_else(|| Self::resolved_audio_scope_locked(&g, &session))
                                    } else {
                                        None
                                    }
                                };
                                if let Some(scope) = audio_plan {
                                    ctrl.configure_audio_for_active_session(
                                        session.mode,
                                        scope,
                                        session.window_app_name.as_deref(),
                                        true,
                                        op_id,
                                        generation,
                                    )
                                    .await;
                                }

                                *ctrl.grace_task.lock().unwrap() = None;
                                {
                                    let mut g = ctrl.inner.lock().unwrap();
                                    if g.connect_operation_id == op_id {
                                        g.state = CastSessionState::Streaming {
                                            session: session.clone(),
                                        };
                                    }
                                }
                                ctrl.notify_change();
                                return;
                            }
                        }
                        Err(TransportError::TargetDisplayUnavailable(id)) => {
                            *ctrl.grace_task.lock().unwrap() = None;
                            ctrl.teardown_pipeline_and_transport(
                                DisconnectReason::GraceExpired,
                                Some(op_id),
                                Some(op_id),
                            )
                            .await;
                            {
                                let mut g = ctrl.inner.lock().unwrap();
                                if g.connect_operation_id == op_id {
                                    g.active_connect_owner_id = None;
                                    g.last_error = Some(
                                        TransportError::TargetDisplayUnavailable(id).to_string(),
                                    );
                                    g.state = CastSessionState::Idle;
                                }
                            }
                            ctrl.notify_change();
                            return;
                        }
                        Err(_) => {}
                    }
                }

                let post_remaining = deadline.saturating_duration_since(Instant::now());
                if post_remaining.is_zero() {
                    break;
                }
                tokio::time::sleep(tick.min(post_remaining)).await;
            }

            if ctrl.current_connect_operation_id() == op_id {
                *ctrl.grace_task.lock().unwrap() = None;
                ctrl.teardown_pipeline_and_transport(
                    DisconnectReason::GraceExpired,
                    Some(op_id),
                    Some(op_id),
                )
                .await;
                {
                    let mut g = ctrl.inner.lock().unwrap();
                    if g.connect_operation_id == op_id {
                        g.active_connect_owner_id = None;
                        g.last_error = Some(format!(
                            "网络中断超过 {total_seconds} 秒，已结束投屏"
                        ));
                        g.state = CastSessionState::Idle;
                    }
                }
                ctrl.notify_change();
            }
        });

        *self.grace_task.lock().unwrap() = handle;
    }

    fn validate_preserved_reconnect_target(
        &self,
        session: &ActiveCastSession,
    ) -> Option<TransportError> {
        match session.mode {
            CastMode::Extend => {
                if self.virtual_display.active_display().is_none() {
                    Some(TransportError::TargetDisplayUnavailable(
                        session.display_id.unwrap_or(0),
                    ))
                } else {
                    None
                }
            }
            CastMode::Mirror => {
                let Some(display_id) = session.display_id else {
                    return Some(TransportError::TargetDisplayUnavailable(0));
                };
                if self.virtual_display.is_hardware_mirror_active()
                    && self
                        .virtual_display
                        .active_display()
                        .is_some_and(|d| d.display_id == display_id)
                {
                    return None;
                }
                let displays = self.display_enumerator.active_displays();
                self.inner.lock().unwrap().physical_displays = displays.clone();
                if !displays.iter().any(|d| d.id == display_id) {
                    Some(TransportError::TargetDisplayUnavailable(display_id))
                } else {
                    None
                }
            }
            CastMode::AppWindow => None,
        }
    }

    async fn resume_session_with_timeout(
        &self,
        device: &DiscoveredDevice,
        session_id: &str,
        session_token: &str,
        attempt_timeout: Duration,
    ) -> Result<SessionResumeOk, TransportError> {
        timeout(
            attempt_timeout,
            self.transport
                .resume_session(device, session_id, session_token),
        )
        .await
        .map_err(|_| TransportError::ConnectionLost)?
    }

    fn cancel_grace_task(&self) {
        if let Some(handle) = self.grace_task.lock().unwrap().take() {
            handle.abort();
        }
    }

    async fn destroy_owned_virtual_display_async(&self, expected_owner: Option<u64>) {
        let should_destroy = {
            let mut g = self.inner.lock().unwrap();
            if expected_owner.is_some() && g.virtual_display_owner_op_id == expected_owner {
                g.virtual_display_owner_op_id = None;
                true
            } else {
                false
            }
        };
        if should_destroy {
            self.virtual_display.stop_and_destroy_display().await;
        }
    }

    fn destroy_owned_virtual_display_sync(&self, expected_owner: Option<u64>) {
        let should_destroy = {
            let mut g = self.inner.lock().unwrap();
            if expected_owner.is_some() && g.virtual_display_owner_op_id == expected_owner {
                g.virtual_display_owner_op_id = None;
                true
            } else {
                false
            }
        };
        if should_destroy {
            self.virtual_display.destroy_display();
        }
    }

    async fn cleanup_orphaned_hardware_mirror(&self, handle: &VirtualDisplayHandle, op_id: u64) {
        let should_destroy = {
            let mut g = self.inner.lock().unwrap();
            if g.virtual_display_owner_op_id == Some(op_id) {
                g.virtual_display_owner_op_id = None;
                true
            } else {
                g.virtual_display_owner_op_id.is_none()
                    && self
                        .virtual_display
                        .active_display()
                        .is_some_and(|d| d.display_id == handle.display_id)
            }
        };
        if should_destroy {
            self.virtual_display.stop_and_destroy_display().await;
        }
    }

    async fn teardown_pipeline_and_transport(
        &self,
        reason: DisconnectReason,
        expected_op_id: Option<u64>,
        expected_display_op_id: Option<u64>,
    ) {
        let (teardown_epoch, target_transport_owner, target_display_owner) = {
            let mut g = self.inner.lock().unwrap();
            let epoch = g.connect_operation_id;
            let t_owner = expected_op_id.or(g.transport_owner_op_id);
            let d_owner = expected_display_op_id.or(g.virtual_display_owner_op_id);
            g.capture_generation = g.capture_generation.wrapping_add(1);
            g.active_session = None;
            g.switching_generation = None;
            g.remote = None;
            g.video_profile = None;
            g.active_audio_scope = None;
            g.audio_share_status = AudioShareStatus::Off;
            (epoch, t_owner, d_owner)
        };

        self.active_capture_token.set(None);
        self.primary_audio_gate.store(false, Ordering::SeqCst);
        self.send_queue.reset(false);
        self.audio_capturer.stop_capture();
        self.screen_capturer.stop_capture().await;

        let disconnect_transport = {
            let mut g = self.inner.lock().unwrap();
            if target_transport_owner.is_some()
                && g.transport_owner_op_id == target_transport_owner
            {
                g.transport_owner_op_id = None;
                true
            } else {
                false
            }
        };
        if disconnect_transport {
            self.transport.disconnect(reason).await;
        }

        self.destroy_owned_virtual_display_async(target_display_owner)
            .await;

        {
            let mut g = self.inner.lock().unwrap();
            if g.connect_operation_id == teardown_epoch {
                g.telemetry = TelemetrySnapshot::default();
            }
        }
    }

    fn resolved_audio_scope_locked(
        g: &ControllerState,
        session: &ActiveCastSession,
    ) -> Option<AudioCaptureScope> {
        match session.mode {
            CastMode::Mirror | CastMode::Extend => Some(AudioCaptureScope::SystemGlobal),
            CastMode::AppWindow => {
                let target_window_id = session.window_id.or(g.selected_window_id)?;
                let window = g
                    .shareable_windows
                    .iter()
                    .find(|w| w.id == target_window_id)?;
                Some(AudioCaptureScope::ProcessTree {
                    pid: window.owning_pid,
                    app_name: window.app_name.clone(),
                })
            }
        }
    }

    fn driver_dimensions(&self, mode: CastMode, requested: (u32, u32, u32)) -> (u32, u32, u32) {
        if mode == CastMode::Extend {
            if let Some(VirtualDisplayPreset::Matched {
                width, height, hz, ..
            }) = self.virtual_display.active_display().map(|d| d.preset)
            {
                return (
                    width.min(requested.0),
                    height.min(requested.1),
                    hz.min(requested.2),
                );
            }
        }
        requested
    }

    fn desired_resolution_locked(
        g: &ControllerState,
        plan: &CaptureTargetPlan,
        target_device: Option<&DiscoveredDevice>,
        preferred_codec: Option<VideoCodec>,
    ) -> (u32, u32, u32) {
        let cap_spec: Option<DeviceResolutionSpec> = target_device.map(|dev| match preferred_codec {
            Some(codec) => dev.resolution_spec_for_codec(codec),
            None => dev.resolution_spec(),
        });
        let max_cap_w = cap_spec.map(|s| s.width).unwrap_or(u32::MAX);
        let max_cap_h = cap_spec.map(|s| s.height).unwrap_or(u32::MAX);
        let cap_fps = |desired: u32| -> u32 {
            cap_spec
                .map(|s| desired.min(s.refresh_rate_hz).max(1))
                .unwrap_or(desired)
        };

        match plan.mode {
            CastMode::Extend => {
                if let Some(preset) = target_device.and_then(|d| g.matched(d, preferred_codec)) {
                    return (
                        preset.pixel_width(),
                        preset.pixel_height(),
                        preset.refresh_rate_hz(),
                    );
                }
                let preset = plan.extend_preset.clamped(target_device);
                let desired_w = preset.pixel_width();
                let desired_h = preset.pixel_height();
                let fps = cap_fps(preset.refresh_rate_hz());
                if desired_w > max_cap_w || desired_h > max_cap_h {
                    let (w, h) = Self::normalized_window_resolution(
                        desired_w,
                        desired_h,
                        max_cap_w,
                        max_cap_h,
                        320.min(max_cap_w),
                        240.min(max_cap_h),
                    );
                    (w, h, fps)
                } else {
                    (desired_w, desired_h, fps)
                }
            }
            CastMode::Mirror => {
                let preset = plan.mirror_resolution_preset.clamped(target_device);
                if preset == MirrorResolutionPreset::Native {
                    if let Some(output) = target_device.and_then(|d| g.matched(d, preferred_codec)) {
                        let (w, h) = (output.pixel_width(), output.pixel_height());
                        let source = g.physical_displays.iter()
                            .find(|d| Some(d.id) == plan.mirror_display_id)
                            .or_else(|| g.physical_displays.first());
                        let (sw, sh) = if plan.mirror_aspect_mode == MirrorAspectMode::Fit16x9 {
                            (8192, 4608)
                        } else {
                            source.map(|d| (d.pixel_width, d.pixel_height)).unwrap_or((w, h))
                        };
                        let (width, height) = Self::normalized_window_resolution(sw, sh, w, h, 240, 240);
                        return (width, height, output.refresh_rate_hz());
                    }
                }
                let max_w = preset.max_width().min(max_cap_w);
                let max_h = preset.max_height().min(max_cap_h);
                let fps = cap_fps(60);
                if plan.mirror_aspect_mode == MirrorAspectMode::Fit16x9 {
                    let (w, h) = Self::normalized_window_resolution(
                        preset.max_width(),
                        preset.max_height(),
                        max_w,
                        max_h,
                        320.min(max_w),
                        240.min(max_h),
                    );
                    return (w, h, fps);
                }
                if let Some(disp) = g
                    .physical_displays
                    .iter()
                    .find(|d| Some(d.id) == plan.mirror_display_id)
                    .or_else(|| g.physical_displays.first())
                {
                    let (src_w, src_h) = if preset == MirrorResolutionPreset::Uhd4k {
                        (disp.pixel_width, disp.pixel_height)
                    } else {
                        (disp.width, disp.height)
                    };
                    let (w, h) = Self::normalized_window_resolution(
                        src_w,
                        src_h,
                        max_w,
                        max_h,
                        320.min(max_w),
                        240.min(max_h),
                    );
                    return (w, h, fps);
                }
                let (w, h) = Self::normalized_window_resolution(
                    preset.max_width(),
                    preset.max_height(),
                    max_w,
                    max_h,
                    320.min(max_w),
                    240.min(max_h),
                );
                (w, h, fps)
            }
            CastMode::AppWindow => {
                let preset = plan.window_resolution_preset.clamped(target_device);
                let max_w = preset.max_width().min(max_cap_w);
                let max_h = preset.max_height().min(max_cap_h);
                let fps = cap_fps(60);
                if let Some(window) = &plan.window {
                    let (src_w, src_h) = if preset == MirrorResolutionPreset::Uhd4k {
                        (window.width.saturating_mul(2), window.height.saturating_mul(2))
                    } else {
                        (window.width, window.height)
                    };
                    let (w, h) = Self::normalized_window_resolution(
                        src_w,
                        src_h,
                        max_w,
                        max_h,
                        320.min(max_w),
                        240.min(max_h),
                    );
                    return (w, h, fps);
                }
                let (w, h) = Self::normalized_window_resolution(
                    preset.max_width(),
                    preset.max_height(),
                    max_w,
                    max_h,
                    320.min(max_w),
                    240.min(max_h),
                );
                (w, h, fps)
            }
        }
    }

    fn require_mirror_display_id(&self, preferred_id: Option<u32>) -> Result<u32, TransportError> {
        let displays = self.display_enumerator.active_displays();
        let mut g = self.inner.lock().unwrap();
        g.physical_displays = displays;
        if let Some(pref) = preferred_id {
            if g.physical_displays.iter().any(|d| d.id == pref) {
                return Ok(pref);
            }
            return Err(TransportError::TargetDisplayUnavailable(pref));
        }
        if let Some(selected) = g.selected_mirror_display_id {
            if g.physical_displays.iter().any(|d| d.id == selected) {
                return Ok(selected);
            }
            return Err(TransportError::TargetDisplayUnavailable(selected));
        }
        if !g.has_explicit_mirror_selection {
            if let Some(main_or_first) = g
                .physical_displays
                .iter()
                .find(|d| d.is_main)
                .or_else(|| g.physical_displays.first())
                .map(|d| d.id)
            {
                g.selected_mirror_display_id = Some(main_or_first);
                return Ok(main_or_first);
            }
        }
        Err(TransportError::TargetDisplayUnavailable(0))
    }
}

/// High-level coordinator matching `AppContainer.swift` + `ConnectIntentCoordinator.swift`.
/// Unites `DeviceDiscoveryRegistry`, `FavoritesStore`, `TrustedDeviceCertStore`, `CastController`,
/// and power monitoring, and builds the complete `UiAppStateSnapshot` for the Tauri frontend.
pub struct AppCoordinator {
    pub discovery: Arc<DeviceDiscoveryRegistry>,
    pub favorites: Arc<FavoritesStore>,
    pub cert_store: Arc<TrustedDeviceCertStore>,
    pub controller: Arc<CastController>,
    power_monitor: Option<Arc<dyn SystemPowerMonitor>>,
    bootstrap_port: u16,
    app_version: String,
    selected_device_id: Mutex<Option<String>>,
    profiles: Mutex<profile::Profiles>,
    diagnostic_target: Mutex<Option<DiscoveredDevice>>,
    pub suspend_callback: std::sync::OnceLock<fn()>,
    intent_generation: Mutex<u64>,
    change_tx: broadcast::Sender<()>,
}

impl AppCoordinator {
    pub fn new(
        favorites: Arc<FavoritesStore>,
        cert_store: Arc<TrustedDeviceCertStore>,
        discovery: Arc<DeviceDiscoveryRegistry>,
        controller: Arc<CastController>,
        power_monitor: Option<Arc<dyn SystemPowerMonitor>>,
    ) -> Arc<Self> {
        let rt_handle = TokioHandle::try_current().ok();
        if let Some(ref h) = rt_handle {
            controller.bind_runtime(h.clone());
        }

        let (change_tx, _) = broadcast::channel(128);
        controller
            .screen_capturer
            .set_auto_reduce_resolution(favorites.auto_reduce_resolution());
        controller.screen_capturer.set_fixed_fps(favorites.fixed_fps());
        let _ = controller.connection_history.set(favorites.clone());
        let coordinator = Arc::new(Self {
            profiles: Mutex::new(profile::Profiles::new(&favorites)),
            diagnostic_target: Mutex::new(None),
            discovery,
            favorites,
            cert_store,
            controller,
            power_monitor,
            bootstrap_port: QuickScreenDefaults::BOOTSTRAP_HTTP_PORT,
            app_version: env!("CARGO_PKG_VERSION").to_string(),
            selected_device_id: Mutex::new(None),
            suspend_callback: std::sync::OnceLock::new(),
            intent_generation: Mutex::new(0),
            change_tx,
        });

        // Forward discovery and controller state changes to unified subscribers
        if let Some(ref h) = rt_handle {
            let mut disc_rx = coordinator.discovery.subscribe_changes();
            let tx = coordinator.change_tx.clone();
            h.spawn(async move {
                while disc_rx.recv().await.is_ok() {
                    let _ = tx.send(());
                }
            });
        }
        if let Some(ref h) = rt_handle {
            let mut ctrl_rx = coordinator.controller.subscribe_changes();
            let tx = coordinator.change_tx.clone();
            h.spawn(async move {
                while ctrl_rx.recv().await.is_ok() {
                    let _ = tx.send(());
                }
            });
        }

        if let Some(pm) = &coordinator.power_monitor {
            let weak = Arc::downgrade(&coordinator);
            let pm_rt = rt_handle.clone();
            let _ = pm.start(Arc::new(move |ev: SystemPowerEvent| {
                match ev {
                    SystemPowerEvent::WillSleep | SystemPowerEvent::ScreenLocked => {
                        if let Some(coord) = weak.upgrade() {
                            if let Some(rt) =
                                TokioHandle::try_current().ok().or_else(|| pm_rt.clone())
                            {
                                rt.spawn(async move {
                                    coord.handle_system_sleep_or_screen_lock().await;
                                });
                            }
                        }
                    }
                }
            }));
        }

        coordinator
    }

    pub fn subscribe_state_updates(&self) -> broadcast::Receiver<()> {
        self.change_tx.subscribe()
    }

    fn notify_change(&self) {
        let _ = self.change_tx.send(());
    }

    pub fn advance_intent(&self) -> u64 {
        let mut g = self.intent_generation.lock().unwrap();
        *g = g.wrapping_add(1);
        *g
    }

    pub fn select_device(&self, device_id: Option<String>) {
        let resolved = self
            .discovery
            .resolved_target_device(device_id.as_deref());
        self.advance_intent();
        if self.controller.active_target_device().is_none() {
            self.apply_target(device_id, resolved.as_ref(), false);
        }
    }

    pub fn selected_device_id(&self) -> Option<String> {
        self.selected_device_id.lock().unwrap().clone()
    }

    pub fn set_fixed_fps(&self, value: u32) {
        let mut profiles = self.profiles.lock().unwrap();
        profiles.fps = match value { 15 | 20 | 24 | 30 => value, _ => 0 };
        if !profiles.target_selected() { self.favorites.set_fixed_fps(value); }
        self.controller.screen_capturer.set_fixed_fps(profiles.fps);
        self.notify_change();
    }

    pub fn set_auto_reduce_resolution(&self, enabled: bool) {
        self.controller.screen_capturer.set_auto_reduce_resolution(enabled);
        let mut profiles = self.profiles.lock().unwrap();
        profiles.adaptive = enabled;
        if !profiles.target_selected() { self.favorites.set_auto_reduce_resolution(enabled); }
        self.notify_change();
    }

    pub fn set_tray_only_mode(&self, enabled: bool) {
        self.favorites.set_tray_only_mode(enabled);
        self.notify_change();
    }

    pub fn toggle_favorite(&self, device_id: &str) -> bool {
        let starred = self.discovery.toggle_favorite(device_id);
        self.notify_change();
        starred
    }

    pub async fn connect_to_device(&self, device: DiscoveredDevice) {
        self.advance_intent();
        self.apply_target(Some(device.id.clone()), Some(&device), false);

        self.controller.connect(device.clone()).await;

        if self
            .controller
            .active_target_device()
            .is_some_and(|d| d.id == device.id)
            && self.discovery.resolve_locked_device(Some(&device.id)).is_none()
        {
            self.discovery.upsert_unicast_probed_device(device);
        }
    }

    pub async fn connect_device_by_id(&self, device_id: &str) {
        if let Some(device) = self.discovery.resolve_locked_device(Some(device_id)) {
            self.connect_to_device(device).await;
            return;
        }
        if let Some(fav) = self.favorites.record(device_id) {
            self.connect_to_device(fav.to_discovered_device()).await;
        }
    }

    pub async fn disconnect(&self) {
        self.advance_intent();
        self.controller.disconnect().await;
        self.restore_after_cast();
    }

    pub async fn handle_system_sleep_or_screen_lock(&self) {
        self.advance_intent();
        if let Some(callback) = self.suspend_callback.get() { callback(); }
        self.controller.handle_system_sleep_or_screen_lock().await;
        self.restore_after_cast();
    }

    pub fn quality_target(&self, id: &str) -> Option<DiscoveredDevice> {
        if self.selected_device_id().as_deref() != Some(id) { return None; }
        self.diagnostic_target.lock().unwrap().clone()
            .or_else(|| self.discovery.resolve_locked_device(Some(id)))
    }

    // A diagnostic desktop must never become an ordinary cast destination.
    fn select_diagnostic(&self, device: DiscoveredDevice) {
        self.apply_target(None, None, false);
        *self.diagnostic_target.lock().unwrap() = Some(device.clone());
        *self.selected_device_id.lock().unwrap() = Some(device.id);
        self.notify_change();
    }

    async fn metadata_for_target(&self, endpoint: &ResolvedEndpoint) -> Option<BootstrapProbeMetadata> {
        if endpoint.port == 9970 && self.bootstrap_port == 9980 {
            let fallback = fetch_bootstrap_metadata_with_port(
                &endpoint.host, 10080, DEFAULT_BOOTSTRAP_PROBE_TIMEOUT,
            ).await;
            if fallback.as_ref().is_some_and(|m| m.diagnostics_only) { return fallback; }
        }
        fetch_bootstrap_metadata_with_port(
            &endpoint.host, self.bootstrap_port, DEFAULT_BOOTSTRAP_PROBE_TIMEOUT,
        ).await
    }

    /// Resolve without opening a cast or requesting screen permissions.
    pub async fn resolve_target(&self, input: &str) -> Result<(), String> {
        let endpoint = QuickConnectResolver::resolve(input).map_err(|e| e.to_string())?;
        let intent = self.advance_intent();
        let metadata = self.metadata_for_target(&endpoint).await;
        let diagnostic = metadata.as_ref().is_some_and(|m| m.diagnostics_only);
        let device = metadata.map(|m| m.resolve_probed_device(&endpoint))
            .unwrap_or_else(|| DiscoveredDevice::manual(&endpoint, None, None));
        if *self.intent_generation.lock().unwrap() != intent || self.controller.active_target_device().is_some() {
            return Err("已取消检测".into());
        }
        if diagnostic {
            self.select_diagnostic(device);
        } else {
            self.discovery.upsert(device.clone());
            self.select_device(Some(device.id));
        }
        Ok(())
    }

    pub async fn connect_using_quick_code_or_address(
        &self,
        input: &str,
    ) -> Result<QuickConnectResult, QuickConnectError> {
        self.connect_using_quick_code_with_probe(input, |ep| async move {
            self.metadata_for_target(&ep).await
        })
        .await
    }

    pub async fn connect_using_quick_code_with_probe<F, Fut>(
        &self,
        input: &str,
        probe: F,
    ) -> Result<QuickConnectResult, QuickConnectError>
    where
        F: FnOnce(ResolvedEndpoint) -> Fut,
        Fut: std::future::Future<Output = Option<BootstrapProbeMetadata>>,
    {
        let endpoint = QuickConnectResolver::resolve(input)?;
        let my_intent = self.advance_intent();
        let controller_op = self.controller.current_connect_operation_id();

        // Re-resolve the address before consulting history: IPs can be reused.
        let metadata = probe(endpoint.clone()).await;
        let diagnostic = metadata.as_ref().is_some_and(|m| m.diagnostics_only);
        let device = metadata.map(|m| m.resolve_probed_device(&endpoint))
            .or_else(|| self.discovery.snapshot().devices.into_iter()
                .find(|d| d.host == endpoint.host && d.port == endpoint.port))
            .unwrap_or_else(|| DiscoveredDevice::manual(&endpoint, None, None));

        let intent_matches = *self.intent_generation.lock().unwrap() == my_intent;
        if !intent_matches || self.controller.current_connect_operation_id() != controller_op {
            return Ok(QuickConnectResult::Cancelled);
        }

        if diagnostic {
            if self.controller.active_target_device().is_some() { return Ok(QuickConnectResult::Cancelled); }
            self.select_diagnostic(device.clone());
            return Ok(QuickConnectResult::Diagnostic { device });
        }
        self.discovery.upsert_manual_device(device.clone());
        self.apply_target(Some(device.id.clone()), Some(&device), false);

        if self.controller.selected_mode() == CastMode::AppWindow
            && self.controller.selected_window().is_none()
        {
            Ok(QuickConnectResult::NeedsWindowPicker { device })
        } else {
            self.controller.connect(device.clone()).await;
            Ok(QuickConnectResult::Connected { device })
        }
    }

    pub fn build_ui_snapshot(&self) -> UiAppStateSnapshot {
        let profiles = self.profiles.lock().unwrap();
        let disc = self.discovery.snapshot();
        let ctrl = self.controller.snapshot();
        let selected_device_id = self.selected_device_id();

        let locked_device = self
            .discovery
            .resolve_locked_device(selected_device_id.as_deref());
        let resolved_target = self
            .discovery
            .resolved_target_device(selected_device_id.as_deref());
        let is_selected_device_offline = selected_device_id.is_some() && locked_device.is_none();

        let active_or_target = self.controller.active_target_device().or(resolved_target.clone());
        let mut supported_extend = VirtualDisplayPreset::supported_presets(active_or_target.as_ref());
        if ctrl.vdd_status == VddDriverStatus::VmwareTools {
            supported_extend.retain(|p| matches!(p, VirtualDisplayPreset::Hd1080p60 | VirtualDisplayPreset::Uhd4k60));
        }
        let supported_mirror = MirrorResolutionPreset::supported_presets(active_or_target.as_ref());
        let mut supported_window = supported_mirror.clone();
        supported_window.retain(|p| *p != MirrorResolutionPreset::Native);

        let (max_w, max_h) = match &active_or_target {
            Some(dev) => {
                let spec = dev.resolution_spec();
                (spec.width, spec.height)
            }
            None => (3840, 2160),
        };
        let quality_detail_description = ctrl.quality_tier.detail_description(max_w, max_h).to_string();

        let target_fingerprint = selected_device_id.as_deref()
            .and_then(|id| self.cert_store.expected_fingerprint(id, None)).unwrap_or_default();
        UiAppStateSnapshot {
            display_match: active_or_target
                .as_ref()
                .and_then(|device| self.controller.display_match(device)),
            diagnostic_target: self.diagnostic_target.lock().unwrap().clone(),
            profile_status: profiles.status(selected_device_id.as_deref().unwrap_or_default(), &target_fingerprint).into(),
            profile_notice: profiles.notice.clone(),
            target_fingerprint,
            devices: disc.devices,
            offline_favorites: disc.offline_favorites,
            starred_device_ids: disc.starred_device_ids,
            is_scanning: disc.is_scanning,
            selected_device_id,
            resolved_target_device_id: resolved_target.map(|d| d.id),
            is_selected_device_offline,
            session_state: ctrl.state,
            selected_mode: ctrl.selected_mode,
            selected_preset: ctrl.selected_preset,
            supported_extend_presets: supported_extend,
            mirror_aspect_mode: ctrl.mirror_aspect_mode,
            mirror_resolution_preset: ctrl.mirror_resolution_preset,
            supported_mirror_presets: supported_mirror,
            window_resolution_preset: ctrl.window_resolution_preset,
            supported_window_presets: supported_window,
            quality_tier: ctrl.quality_tier,
            quality_detail_description,
            audio_to_tv_enabled: ctrl.audio_to_tv_enabled,
            audio_quality_hz: ctrl.audio_quality_hz,
            dual_audio_enabled: ctrl.dual_audio_enabled,
            audio_share_status: ctrl.audio_share_status,
            vdd_status: ctrl.vdd_status,
            physical_displays: ctrl.physical_displays,
            selected_mirror_display_id: ctrl.selected_mirror_display_id,
            is_selected_mirror_display_missing: ctrl.is_selected_mirror_display_missing,
            shareable_windows: ctrl.shareable_windows,
            selected_window_id: ctrl.selected_window_id,
            telemetry: ctrl.telemetry,
            is_submitting_pin: ctrl.is_submitting_pin,
            pending_cert_verification: ctrl.pending_cert_verification,
            last_error: ctrl.last_error,
            tray_only_mode: self.favorites.tray_only_mode(),
            fixed_fps: profiles.fps,
            auto_reduce_resolution: profiles.adaptive,
            app_version: self.app_version.clone(),
        }
    }
}
