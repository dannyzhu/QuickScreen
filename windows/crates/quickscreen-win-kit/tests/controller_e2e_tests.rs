use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use quickscreen_core::discovery::PreemptionPolicy as CorePreemptionPolicy;
use quickscreen_core::session::{ReceiverConfig, ReceiverEvent, ReceiverServer};
use quickscreen_core::tls::DeviceTlsIdentity;
use quickscreen_win_kit::{
    AppCoordinator, AudioBackendError, AudioCaptureBackend, AudioCaptureScope, AudioPacketCallback,
    AudioShareStatus, CaptureBackendError, CaptureTarget, CastController, CastControllerConfig,
    CastMode, CastSessionState, CoreSenderTransport, DeviceDiscoveryRegistry,
    DisplayEnumeratorBackend, DiscoveredDevice, EncodedAudioPacket, EncodedVideoFrame,
    FavoritesStore, MirrorAspectMode, MirrorResolutionPreset, PhysicalDisplayInfo,
    PowerEventCallback, ScreenCaptureBackend, SessionMediaClock, ShareableWindowInfo,
    StreamQualityTier, SystemPowerEvent, SystemPowerMonitor, TrustedDeviceCertStore,
    VddDriverStatus, VideoCaptureConfig, VideoCodec, VideoFrameCallback, VirtualDisplayBackend,
    VirtualDisplayError, VirtualDisplayHandle, VirtualDisplayPreset, WindowEnumeratorBackend,
};
use tempfile::TempDir;

struct MockVdd {
    status: Mutex<VddDriverStatus>,
    active: Mutex<Option<VirtualDisplayHandle>>,
    hw_mirror_display: Mutex<Option<u32>>,
    create_count: AtomicUsize,
    destroy_count: AtomicUsize,
}

impl MockVdd {
    fn installed() -> Arc<Self> {
        Arc::new(Self {
            status: Mutex::new(VddDriverStatus::Installed {
                version: "1.0.0".into(),
            }),
            active: Mutex::new(None),
            hw_mirror_display: Mutex::new(None),
            create_count: AtomicUsize::new(0),
            destroy_count: AtomicUsize::new(0),
        })
    }

    fn not_installed() -> Arc<Self> {
        Arc::new(Self {
            status: Mutex::new(VddDriverStatus::NotInstalled),
            active: Mutex::new(None),
            hw_mirror_display: Mutex::new(None),
            create_count: AtomicUsize::new(0),
            destroy_count: AtomicUsize::new(0),
        })
    }
}

#[async_trait]
impl VirtualDisplayBackend for MockVdd {
    fn launch_driver_installer(&self) -> Result<(), VirtualDisplayError> {
        // A successful process exit alone does not prove that the pipe is ready.
        Ok(())
    }

    fn driver_status(&self) -> VddDriverStatus {
        self.status.lock().unwrap().clone()
    }

    fn active_display(&self) -> Option<VirtualDisplayHandle> {
        self.active.lock().unwrap().clone()
    }

    fn is_hardware_mirror_active(&self) -> bool {
        self.hw_mirror_display.lock().unwrap().is_some()
    }

    fn mirrored_physical_display_id(&self) -> Option<u32> {
        *self.hw_mirror_display.lock().unwrap()
    }

    fn create_display(
        &self,
        device_id: &str,
        _name: &str,
        preset: VirtualDisplayPreset,
    ) -> Result<VirtualDisplayHandle, VirtualDisplayError> {
        if matches!(*self.status.lock().unwrap(), VddDriverStatus::NotInstalled) {
            return Err(VirtualDisplayError::DriverNotInstalled);
        }
        self.create_count.fetch_add(1, Ordering::SeqCst);
        let handle = VirtualDisplayHandle {
            display_id: 900,
            serial_number: 1,
            device_id: device_id.to_string(),
            preset,
        };
        *self.hw_mirror_display.lock().unwrap() = None;
        *self.active.lock().unwrap() = Some(handle.clone());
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
            serial_number: 2,
            device_id: device_id.to_string(),
            preset: VirtualDisplayPreset::Hd1080p60,
        };
        *self.hw_mirror_display.lock().unwrap() = Some(physical_display_id);
        *self.active.lock().unwrap() = Some(handle.clone());
        Ok(handle)
    }

    fn update_preset(&self, preset: VirtualDisplayPreset) -> Result<(), VirtualDisplayError> {
        if let Some(ref mut disp) = *self.active.lock().unwrap() {
            disp.preset = preset;
        }
        Ok(())
    }

    fn destroy_display(&self) {
        if self.active.lock().unwrap().take().is_some() {
            self.destroy_count.fetch_add(1, Ordering::SeqCst);
        }
        *self.hw_mirror_display.lock().unwrap() = None;
    }
}

struct MockCapture {
    rate_readback: Mutex<Option<quickscreen_win_kit::VideoRateReadback>>,
    review_pause: AtomicBool,
    review_started: tokio::sync::Notify,
    review_resume: tokio::sync::Notify,
    starts: Mutex<Vec<VideoCaptureConfig>>,
    stop_count: AtomicUsize,
    keyframe_requests: AtomicUsize,
    window_closed_cb: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    last_on_frame: Mutex<Option<VideoFrameCallback>>,
}

impl MockCapture {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            rate_readback: Mutex::default(),
            review_pause: AtomicBool::new(false),
            review_started: tokio::sync::Notify::new(),
            review_resume: tokio::sync::Notify::new(),
            starts: Mutex::new(Vec::new()),
            stop_count: AtomicUsize::new(0),
            keyframe_requests: AtomicUsize::new(0),
            window_closed_cb: Mutex::new(None),
            last_on_frame: Mutex::new(None),
        })
    }
}

#[async_trait]
impl ScreenCaptureBackend for MockCapture {
    fn video_rate_readback(&self) -> Option<quickscreen_win_kit::VideoRateReadback> {
        *self.rate_readback.lock().unwrap()
    }

    async fn start_capture(
        &self,
        target: CaptureTarget,
        config: VideoCaptureConfig,
        on_frame: VideoFrameCallback,
    ) -> Result<(), CaptureBackendError> {
        if let CaptureTarget::Window { on_closed, .. } = target {
            if self.review_pause.load(Ordering::SeqCst) {
                self.review_started.notify_one();
                self.review_resume.notified().await;
            }
            *self.window_closed_cb.lock().unwrap() = Some(on_closed);
        } else {
            *self.window_closed_cb.lock().unwrap() = None;
        }
        self.starts.lock().unwrap().push(config.clone());
        // Emit an initial CSD + IDR frame
        (on_frame)(EncodedVideoFrame {
            frame_id: 1,
            pts_ms: 0,
            is_keyframe: false,
            is_codec_config: true,
            encoder: quickscreen_win_kit::EncoderKind::Hardware,
            timing: Default::default(),
            encoded_at: None,
            codec: config.codec,
            annex_b_data: vec![0, 0, 0, 1, 0x67, 0x42, 0x00, 0x1E],
        });
        (on_frame)(EncodedVideoFrame {
            frame_id: 2,
            pts_ms: 16,
            is_keyframe: true,
            is_codec_config: false,
            encoder: quickscreen_win_kit::EncoderKind::Hardware,
            timing: Default::default(),
            encoded_at: None,
            codec: config.codec,
            annex_b_data: vec![0, 0, 0, 1, 0x65, 0x88, 0x84],
        });
        *self.last_on_frame.lock().unwrap() = Some(on_frame);
        Ok(())
    }

    fn update_encoding_quality(&self, _bitrate_kbps: u32, _quality: f32) {}

    fn request_key_frame(&self) {
        self.keyframe_requests.fetch_add(1, Ordering::SeqCst);
    }

    async fn stop_capture(&self) {
        self.stop_count.fetch_add(1, Ordering::SeqCst);
    }
}

struct MockAudio {
    fail_process_loopback: AtomicBool,
    started_scopes: Mutex<Vec<AudioCaptureScope>>,
    stop_count: AtomicUsize,
    last_muted: Mutex<Option<bool>>,
}

impl MockAudio {
    fn new(fail_process_loopback: bool) -> Arc<Self> {
        Arc::new(Self {
            fail_process_loopback: AtomicBool::new(fail_process_loopback),
            started_scopes: Mutex::new(Vec::new()),
            stop_count: AtomicUsize::new(0),
            last_muted: Mutex::new(None),
        })
    }
}

#[async_trait]
impl AudioCaptureBackend for MockAudio {
    async fn start_capture(
        &self,
        scope: AudioCaptureScope,
        mute_local_output: bool,
        _on_packet: AudioPacketCallback,
    ) -> Result<(), AudioBackendError> {
        self.started_scopes.lock().unwrap().push(scope.clone());
        if matches!(scope, AudioCaptureScope::ProcessTree { .. })
            && self.fail_process_loopback.load(Ordering::SeqCst)
        {
            return Err(AudioBackendError::ProcessLoopbackUnsupported);
        }
        *self.last_muted.lock().unwrap() = Some(mute_local_output);
        Ok(())
    }

    fn update_mute_local_output(&self, muted: bool) -> Result<(), AudioBackendError> {
        *self.last_muted.lock().unwrap() = Some(muted);
        Ok(())
    }

    fn stop_capture(&self) {
        self.stop_count.fetch_add(1, Ordering::SeqCst);
    }
}

struct MockDisplays(Mutex<Vec<PhysicalDisplayInfo>>);
impl DisplayEnumeratorBackend for MockDisplays {
    fn active_displays(&self) -> Vec<PhysicalDisplayInfo> {
        self.0.lock().unwrap().clone()
    }
}

struct MockWindows(Mutex<Vec<ShareableWindowInfo>>);
#[async_trait]
impl WindowEnumeratorBackend for MockWindows {
    async fn active_windows(&self) -> Vec<ShareableWindowInfo> {
        self.0.lock().unwrap().clone()
    }
}

async fn start_receiver(
    pin: Option<&str>,
    preemption: CorePreemptionPolicy,
    grace: Duration,
    identity: Option<DeviceTlsIdentity>,
) -> ReceiverServer {
    ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        pin: pin.map(str::to_string),
        preemption_policy: preemption,
        supported_codecs: vec!["h265".into(), "h264".into()],
        grace_period: grace,
        max_bitrate_kbps: 40_000,
        disable_udp_probe_reply: false,
        tls_identity: identity,
    })
    .await
    .expect("receiver server must start")
}

fn device_for_server(id: &str, server: &ReceiverServer, max_res: &str) -> DiscoveredDevice {
    let mut dev = DiscoveredDevice::new(id, "测试会议室", "127.0.0.1");
    dev.port = server.tcp_addr().port();
    dev.max_resolution = max_res.to_string();
    dev
}

fn make_displays() -> Arc<MockDisplays> {
    Arc::new(MockDisplays(Mutex::new(vec![PhysicalDisplayInfo {
        id: 10,
        name: "DELL U2723QE".into(),
        width: 2560,
        height: 1440,
        pixel_width: 3840,
        pixel_height: 2160,
        is_main: true,
    }])))
}

fn make_windows() -> Arc<MockWindows> {
    Arc::new(MockWindows(Mutex::new(vec![ShareableWindowInfo {
        id: 777,
        title: "季度汇报.pptx".into(),
        app_name: "PowerPoint".into(),
        exe_name: "POWERPNT.EXE".into(),
        owning_pid: 4321,
        width: 1920,
        height: 1080,
        is_on_screen: true,
        thumbnail_data_url: None,
        app_icon_data_url: None,
    }])))
}

#[tokio::test]
async fn test_e2e_connect_defaults_video_frames_and_mode_switch() {
    let dir = TempDir::new().unwrap();
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let server = start_receiver(None, CorePreemptionPolicy::LastWins, Duration::from_secs(5), None).await;
    let mut rx_events = server.subscribe_events();
    let mut rx_ctrl = server.subscribe_control_events();

    let vdd = MockVdd::installed();
    let cap = MockCapture::new();
    let audio = MockAudio::new(false);
    let transport = Arc::new(CoreSenderTransport::with_options(
        Arc::clone(&cert_store),
        Duration::from_millis(200),
        Duration::from_secs(3),
        Duration::from_millis(300),
        false,
    ));

    let ctrl = CastController::new(
        vdd.clone(),
        cap.clone(),
        audio.clone(),
        transport,
        Some(Arc::clone(&cert_store)),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );

    // Check defaults: audio OFF, dual audio OFF, KeepNative, High
    let snap = ctrl.snapshot();
    assert!(!snap.audio_to_tv_enabled);
    assert!(!snap.dual_audio_enabled);
    assert_eq!(snap.mirror_aspect_mode, MirrorAspectMode::KeepNative);
    assert_eq!(snap.quality_tier, StreamQualityTier::High);

    let dev = device_for_server("tv-e2e-1", &server, "3840x2160@60");
    ctrl.connect(dev).await;

    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));
    assert!(vdd.active_display().is_some());
    // Audio remained OFF by default
    assert!(audio.started_scopes.lock().unwrap().is_empty());

    // Receiver should receive SessionConnected & VideoFrame (CSD + IDR)
    let mut got_connected = false;
    let mut got_video = false;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    while tokio::time::Instant::now() < deadline && (!got_connected || !got_video) {
        if let Ok(Ok(ev)) = tokio::time::timeout(Duration::from_millis(200), rx_events.recv()).await {
            match ev {
                ReceiverEvent::SessionConnected { .. } => got_connected = true,
                ReceiverEvent::VideoFrame(frame) if !frame.is_codec_config => {
                    assert_eq!(frame.encoder, quickscreen_win_kit::EncoderKind::Hardware);
                    got_video = true;
                }
                _ => {}
            }
        }
    }
    assert!(got_connected);
    assert!(got_video);
    assert_eq!(
        server.session_stats().await.unwrap().encoder,
        quickscreen_win_kit::EncoderKind::Hardware
    );

    // Atomic mode switch: Extend -> Mirror -> destroys VDD, stops old capture first, notifies server!
    let stops_before = cap.stop_count.load(Ordering::SeqCst);
    ctrl.switch_mode(CastMode::Mirror).await;
    assert!(cap.stop_count.load(Ordering::SeqCst) > stops_before);
    assert!(vdd.active_display().is_none());
    assert!(matches!(
        ctrl.state(),
        CastSessionState::Streaming { ref session } if session.mode == CastMode::Mirror
    ));

    let mut saw_mode_switch = false;
    for _ in 0..10 {
        if let Ok(Ok(ev)) = tokio::time::timeout(Duration::from_millis(150), rx_ctrl.recv()).await {
            if matches!(ev, ReceiverEvent::ModeSwitched { mode: quickscreen_core::session::CastMode::Mirror, .. }) {
                saw_mode_switch = true;
                break;
            }
        }
    }
    assert!(saw_mode_switch);

    // RTT ping telemetry updates within 500ms
    tokio::time::sleep(Duration::from_millis(350)).await;
    assert!(ctrl.snapshot().telemetry.rtt_ms.is_some());

    ctrl.disconnect().await;
    assert_eq!(ctrl.state(), CastSessionState::Idle);
    server.shutdown().await;
}

#[tokio::test]
async fn test_e2e_pin_challenge_wrong_pin_then_retry_success() {
    let dir = TempDir::new().unwrap();
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let server = start_receiver(
        Some("2468"),
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(5),
        None,
    )
    .await;

    let ctrl = CastController::new(
        MockVdd::installed(),
        MockCapture::new(),
        MockAudio::new(false),
        Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store))),
        Some(Arc::clone(&cert_store)),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );

    let dev = device_for_server("tv-pin-1", &server, "1920x1080@60");
    ctrl.connect(dev.clone()).await;

    assert!(matches!(ctrl.state(), CastSessionState::PinRequired { .. }));
    // TOFU cert already verified & pinned during PIN challenge!
    assert_eq!(
        cert_store.expected_fingerprint_for_device(&dev).as_deref(),
        Some(server.cert_sha256())
    );

    // Wrong PIN keeps PinRequired state with error
    ctrl.submit_pin("0000").await;
    assert!(matches!(ctrl.state(), CastSessionState::PinRequired { .. }));
    assert!(ctrl.last_error().is_some());

    // Correct PIN succeeds & streams
    ctrl.submit_pin("2468").await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));
    assert!(ctrl.last_error().is_none());

    ctrl.disconnect().await;
    server.shutdown().await;
}

#[tokio::test]
async fn test_e2e_tofu_mismatch_pending_verification_and_retrust() {
    let dir = TempDir::new().unwrap();
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));

    let id1 = DeviceTlsIdentity::generate().unwrap();
    let id2 = DeviceTlsIdentity::generate().unwrap();

    // Pre-pin id1 for this device
    cert_store.trust(&id1.cert_sha256, "tv-tofu-1", Some("127.0.0.1"));

    // Start receiver with a DIFFERENT certificate (id2)
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(5),
        Some(id2.clone()),
    )
    .await;

    let ctrl = CastController::new(
        MockVdd::installed(),
        MockCapture::new(),
        MockAudio::new(false),
        Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store))),
        Some(Arc::clone(&cert_store)),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );

    let dev = device_for_server("tv-tofu-1", &server, "1920x1080@60");
    ctrl.connect(dev).await;

    assert_eq!(ctrl.state(), CastSessionState::Idle);
    let pending = ctrl
        .pending_cert_verification()
        .expect("must expose PendingCertVerification on TOFU mismatch");
    assert_eq!(pending.expected_fingerprint, id1.cert_sha256);
    assert_eq!(pending.actual_fingerprint, id2.cert_sha256);
    assert!(pending.actual_formatted.contains(':'));

    // User confirms re-trust -> updates cert store & connects cleanly
    ctrl.confirm_retrust_and_reconnect().await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));
    assert!(ctrl.pending_cert_verification().is_none());

    ctrl.disconnect().await;
    server.shutdown().await;
}

#[tokio::test]
async fn test_e2e_15s_grace_reconnect_preserves_vdd_and_requests_keyframe() {
    let dir = TempDir::new().unwrap();
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(15),
        None,
    )
    .await;
    let mut rx_ctrl = server.subscribe_control_events();

    let vdd = MockVdd::installed();
    let cap = MockCapture::new();
    let transport = Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store)));

    let mut cfg = CastControllerConfig::default();
    cfg.grace_tick_interval = Duration::from_millis(100);
    cfg.grace_duration_override = Some(Duration::from_secs(3));
    cfg.resume_attempt_timeout = Duration::from_secs(1);

    let ctrl = CastController::new(
        vdd.clone(),
        cap.clone(),
        MockAudio::new(false),
        transport.clone(),
        Some(Arc::clone(&cert_store)),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        cfg,
    );

    let dev = device_for_server("tv-grace-1", &server, "1920x1080@60");
    ctrl.connect(dev).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));
    assert_eq!(vdd.create_count.load(Ordering::SeqCst), 1);
    assert_eq!(vdd.destroy_count.load(Ordering::SeqCst), 0);

    // Abruptly drop TCP connection (no BYE) -> triggers grace window & automatic resume
    let kf_before = cap.keyframe_requests.load(Ordering::SeqCst);
    transport.drop_connection_abruptly_for_test().await;

    // Wait for automatic resume back to Streaming
    let deadline = tokio::time::Instant::now() + Duration::from_secs(3);
    let mut saw_resumed = false;
    while tokio::time::Instant::now() < deadline {
        if let Ok(Ok(ev)) = tokio::time::timeout(Duration::from_millis(100), rx_ctrl.recv()).await {
            if matches!(ev, ReceiverEvent::SessionResumed { .. }) {
                saw_resumed = true;
                break;
            }
        }
    }
    assert!(saw_resumed, "receiver should report SessionResumed");

    tokio::time::sleep(Duration::from_millis(150)).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));
    // VDD was preserved across reconnect (never destroyed or recreated!)
    assert_eq!(vdd.create_count.load(Ordering::SeqCst), 1);
    assert_eq!(vdd.destroy_count.load(Ordering::SeqCst), 0);
    // Keyframe (CSD + IDR) was explicitly requested on resume
    assert!(cap.keyframe_requests.load(Ordering::SeqCst) > kf_before);

    ctrl.disconnect().await;
    server.shutdown().await;
}

#[tokio::test]
async fn test_e2e_preemption_and_host_termination() {
    let dir = TempDir::new().unwrap();
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(5),
        None,
    )
    .await;

    let vdd = MockVdd::installed();
    let ctrl = CastController::new(
        vdd.clone(),
        MockCapture::new(),
        MockAudio::new(false),
        Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store))),
        Some(Arc::clone(&cert_store)),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );

    let dev = device_for_server("tv-preempt-1", &server, "1920x1080@60");
    ctrl.connect(dev).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));

    // Server preempts active client
    assert!(server.preempt_active("同事的笔记本").await);

    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    while tokio::time::Instant::now() < deadline {
        if matches!(ctrl.state(), CastSessionState::Preempted { .. }) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(30)).await;
    }

    assert_eq!(
        ctrl.state(),
        CastSessionState::Preempted {
            by: "同事的笔记本".to_string()
        }
    );
    assert!(vdd.active_display().is_none());

    ctrl.clear_preempted_notice();
    assert_eq!(ctrl.state(), CastSessionState::Idle);
    server.shutdown().await;
}

#[tokio::test]
async fn review_switch_then_audio() {
    let dir = TempDir::new().unwrap();
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(5),
        None,
    )
    .await;

    let cap = MockCapture::new();
    let audio = MockAudio::new(false);

    let ctrl = CastController::new(
        MockVdd::installed(),
        cap.clone(),
        audio.clone(),
        Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store))),
        Some(Arc::clone(&cert_store)),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );


    ctrl.refresh_shareable_windows().await;
    ctrl.select_shareable_window_by_id(777).await;
    ctrl.switch_mode(CastMode::Mirror).await;
    ctrl.connect(device_for_server("tv-test", &server, "1920x1080@60")).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));
    assert!(audio.started_scopes.lock().unwrap().is_empty());
    cap.review_pause.store(true, Ordering::SeqCst);
    let switch = ctrl.switch_mode(CastMode::AppWindow);
    let toggle = async {
        tokio::time::timeout(Duration::from_secs(2), cap.review_started.notified()).await.unwrap();
        ctrl.set_audio_to_tv(true).await;
        cap.review_resume.notify_one();
    };
    tokio::join!(switch, toggle);
    let scopes = audio.started_scopes.lock().unwrap().clone();
    assert!(!scopes.contains(&AudioCaptureScope::SystemGlobal), "captured {scopes:?}");
}

#[tokio::test]
async fn test_e2e_resolution_capping_and_app_window_audio_privacy() {
    let dir = TempDir::new().unwrap();
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(5),
        None,
    )
    .await;

    let cap = MockCapture::new();
    // Simulate older Windows build where ProcessLoopback is unsupported!
    let audio = MockAudio::new(true);

    let ctrl = CastController::new(
        MockVdd::installed(),
        cap.clone(),
        audio.clone(),
        Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store))),
        Some(Arc::clone(&cert_store)),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );

    // Try setting 4K presets before connecting to a 1080p TV
    ctrl.update_window_resolution_preset(MirrorResolutionPreset::Uhd4k)
        .await;
    ctrl.refresh_shareable_windows().await;
    ctrl.select_shareable_window_by_id(777).await;
    ctrl.switch_mode(CastMode::AppWindow).await;
    ctrl.set_audio_to_tv(true).await;

    let tv_1080 = device_for_server("tv-1080-priv", &server, "1920x1080@60");
    ctrl.connect(tv_1080).await;

    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));

    // Resolution was strictly capped to 1080p (never exceeded TV max_res!)
    let started_cap = cap.starts.lock().unwrap().last().cloned().unwrap();
    assert!(started_cap.width <= 1920 && started_cap.height <= 1080);

    // Audio privacy invariant: ONLY ProcessTree was attempted, NEVER SystemGlobal!
    let scopes = audio.started_scopes.lock().unwrap().clone();
    assert_eq!(scopes.len(), 1);
    assert!(matches!(
        scopes[0],
        AudioCaptureScope::ProcessTree { pid: 4321, .. }
    ));
    assert!(!scopes
        .iter()
        .any(|s| matches!(s, AudioCaptureScope::SystemGlobal)));

    // Video stays streaming while audio cleanly reports VideoOnlySilent
    assert!(matches!(
        ctrl.audio_share_status(),
        AudioShareStatus::VideoOnlySilent { .. }
    ));
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));

    // Sleep / screen lock tears down cleanly
    ctrl.handle_system_sleep_or_screen_lock().await;
    assert_eq!(ctrl.state(), CastSessionState::Idle);
    server.shutdown().await;
}

#[tokio::test]
async fn vdd_install_checks_readiness_and_refresh_clears_error() {
    let dir = TempDir::new().unwrap();
    let store = Arc::new(TrustedDeviceCertStore::with_path(dir.path().join("certs.json")));
    let vdd = MockVdd::not_installed();
    let ctrl = CastController::new(
        vdd.clone(),
        MockCapture::new(),
        MockAudio::new(false),
        Arc::new(CoreSenderTransport::new(store)),
        None,
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );
    assert!(ctrl.install_vdd_driver().is_err());
    assert!(matches!(ctrl.vdd_status(), VddDriverStatus::Error { .. }));
    *vdd.status.lock().unwrap() = VddDriverStatus::Installed { version: "test".into() };
    assert!(matches!(ctrl.refresh_vdd_status(), VddDriverStatus::Installed { .. }));
    assert!(ctrl.last_error().is_none());
    ctrl.install_vdd_driver().unwrap();
}

#[tokio::test]
async fn test_driverless_graceful_degradation_and_coordinator_snapshot() {
    let dir = TempDir::new().unwrap();
    let favorites = Arc::new(FavoritesStore::with_path(dir.path().join("favs.json")));
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let discovery = Arc::new(DeviceDiscoveryRegistry::new(Arc::clone(&favorites)));
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(5),
        None,
    )
    .await;

    let vdd = MockVdd::not_installed();
    let ctrl = CastController::new(
        vdd.clone(),
        MockCapture::new(),
        MockAudio::new(false),
        Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store))),
        Some(Arc::clone(&cert_store)),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );

    let coord = AppCoordinator::new(favorites, cert_store, discovery, Arc::clone(&ctrl), None);
    let dev = device_for_server("tv-novdd", &server, "1920x1080@60");
    coord.discovery.upsert(dev.clone());

    // Extend mode gracefully refuses without crashing when VDD is NotInstalled
    coord.connect_to_device(dev.clone()).await;
    assert_eq!(ctrl.state(), CastSessionState::Idle);
    assert!(ctrl
        .last_error()
        .unwrap_or_default()
        .contains("虚拟副屏驱动"));

    // Mirror mode works 100% seamlessly even without VDD!
    ctrl.switch_mode(CastMode::Mirror).await;
    coord.connect_to_device(dev).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));

    let ui_snap = coord.build_ui_snapshot();
    assert!(!ui_snap.auto_reduce_resolution);
    coord.set_auto_reduce_resolution(true);
    assert!(coord.build_ui_snapshot().auto_reduce_resolution);
    coord.set_auto_reduce_resolution(false);
    assert!(!coord.build_ui_snapshot().auto_reduce_resolution);
    assert_eq!(ui_snap.vdd_status, VddDriverStatus::NotInstalled);
    assert_eq!(ui_snap.selected_mode, CastMode::Mirror);
    assert_eq!(ui_snap.resolved_target_device_id.as_deref(), Some("tv-novdd"));

    coord.disconnect().await;

    // A VMware guest can extend via Tools even when no IddCx pipe exists.
    *vdd.status.lock().unwrap() = VddDriverStatus::VmwareTools;
    ctrl.switch_mode(CastMode::Extend).await;
    let guest = device_for_server("tv-novdd", &server, "3840x2160@60");
    coord.connect_to_device(guest).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));
    let snap = coord.build_ui_snapshot();
    assert_eq!(serde_json::to_value(snap.vdd_status).unwrap()["kind"], "vmware_tools");
    assert!(!snap.supported_extend_presets.contains(&VirtualDisplayPreset::Uhd4kHidpi));
    coord.disconnect().await;
    assert!(vdd.active_display().is_none());
    server.shutdown().await;
}

#[tokio::test]
async fn test_e2e_host_termination_and_window_closed_teardown() {
    let dir = TempDir::new().unwrap();
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(5),
        None,
    )
    .await;

    let vdd = MockVdd::installed();
    let cap = MockCapture::new();
    let ctrl = CastController::new(
        vdd.clone(),
        cap.clone(),
        MockAudio::new(false),
        Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store))),
        Some(Arc::clone(&cert_store)),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );

    let dev = device_for_server("tv-host-bye", &server, "192.168.1.20");
    ctrl.connect(dev.clone()).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));

    // Host/TV intentionally terminates -> immediately Idle with zero reconnect grace
    assert!(server.force_disconnect("tv_admin_stop").await);
    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    while tokio::time::Instant::now() < deadline {
        if ctrl.state() == CastSessionState::Idle && ctrl.last_error().is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert_eq!(ctrl.state(), CastSessionState::Idle);
    assert_eq!(
        ctrl.last_error().as_deref(),
        Some(quickscreen_win_kit::HOST_TERMINATED_ERROR_MESSAGE)
    );
    assert!(vdd.active_display().is_none());

    // Now test AppWindow close callback tears down with WINDOW_CLOSED_ERROR_MESSAGE
    ctrl.refresh_shareable_windows().await;
    ctrl.select_shareable_window_by_id(777).await;
    ctrl.switch_mode(CastMode::AppWindow).await;
    ctrl.connect(dev).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));

    let on_closed = cap.window_closed_cb.lock().unwrap().clone().unwrap();
    (on_closed)();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    while tokio::time::Instant::now() < deadline {
        if ctrl.state() == CastSessionState::Idle {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert_eq!(ctrl.state(), CastSessionState::Idle);
    assert_eq!(
        ctrl.last_error().as_deref(),
        Some(quickscreen_win_kit::WINDOW_CLOSED_ERROR_MESSAGE)
    );
    server.shutdown().await;
}

#[tokio::test]
async fn test_e2e_dual_audio_and_busy_locked_rejection() {
    let dir = TempDir::new().unwrap();
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let server = start_receiver(
        None,
        CorePreemptionPolicy::FirstLocked,
        Duration::from_secs(5),
        None,
    )
    .await;

    let audio = MockAudio::new(false);
    let ctrl = CastController::new(
        MockVdd::installed(),
        MockCapture::new(),
        audio.clone(),
        Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store))),
        Some(Arc::clone(&cert_store)),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );

    let dev = device_for_server("tv-locked", &server, "192.168.1.21");
    ctrl.connect(dev.clone()).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));

    // Enable system audio -> local muted by default (dual_audio = false)
    ctrl.set_audio_to_tv(true).await;
    assert_eq!(
        ctrl.audio_share_status(),
        AudioShareStatus::SystemAudioActive { local_muted: true }
    );
    assert_eq!(*audio.last_muted.lock().unwrap(), Some(true));

    // Enable dual audio -> unmutes local output
    ctrl.set_dual_audio(true);
    assert_eq!(
        ctrl.audio_share_status(),
        AudioShareStatus::SystemAudioActive { local_muted: false }
    );
    assert_eq!(*audio.last_muted.lock().unwrap(), Some(false));

    // Second client connecting while FirstLocked is active gets rejected with BUSY_LOCKED
    let cert_store_2 = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs2.json"),
    ));
    let ctrl2 = CastController::new(
        MockVdd::installed(),
        MockCapture::new(),
        MockAudio::new(false),
        Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store_2))),
        Some(cert_store_2),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );
    ctrl2.connect(dev).await;
    assert_eq!(ctrl2.state(), CastSessionState::Idle);
    assert!(ctrl2.last_error().unwrap_or_default().contains("先到先得锁定"));

    ctrl.disconnect().await;
    server.shutdown().await;
}

#[tokio::test]
async fn test_e2e_grace_expiration_tears_down_vdd() {
    let dir = TempDir::new().unwrap();
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(1),
        None,
    )
    .await;

    let vdd = MockVdd::installed();
    let transport = Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store)));
    let mut cfg = CastControllerConfig::default();
    cfg.grace_tick_interval = Duration::from_millis(80);
    cfg.grace_duration_override = Some(Duration::from_millis(350));
    cfg.resume_attempt_timeout = Duration::from_millis(120);

    let ctrl = CastController::new(
        vdd.clone(),
        MockCapture::new(),
        MockAudio::new(false),
        transport.clone(),
        Some(cert_store),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        cfg,
    );

    let dev = device_for_server("tv-grace-exp", &server, "1920x1080@60");
    ctrl.connect(dev).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));
    assert!(vdd.active_display().is_some());

    // Shut down server completely BEFORE dropping sender so resume cannot succeed
    server.shutdown().await;
    transport.drop_connection_abruptly_for_test().await;

    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    while tokio::time::Instant::now() < deadline {
        if ctrl.state() == CastSessionState::Idle && ctrl.last_error().is_some() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(30)).await;
    }

    assert_eq!(ctrl.state(), CastSessionState::Idle);
    assert!(vdd.active_display().is_none());
    assert!(ctrl.last_error().unwrap_or_default().contains("网络中断超过"));
}

struct OsThreadCapture {
    window_closed_cb: Mutex<Option<Arc<dyn Fn() + Send + Sync>>>,
    panicked: Arc<AtomicBool>,
}

impl OsThreadCapture {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            window_closed_cb: Mutex::new(None),
            panicked: Arc::new(AtomicBool::new(false)),
        })
    }
}

#[async_trait]
impl ScreenCaptureBackend for OsThreadCapture {
    async fn start_capture(
        &self,
        target: CaptureTarget,
        config: VideoCaptureConfig,
        on_frame: VideoFrameCallback,
    ) -> Result<(), CaptureBackendError> {
        if let CaptureTarget::Window { on_closed, .. } = target {
            *self.window_closed_cb.lock().unwrap() = Some(on_closed);
        } else {
            *self.window_closed_cb.lock().unwrap() = None;
        }
        let panicked = Arc::clone(&self.panicked);
        // Intentionally emit from a plain OS thread strictly outside Tokio runtime context
        // (matching WinScreenCaptureBackend's std::thread::Builder worker).
        let join = std::thread::spawn(move || {
            let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                (on_frame)(EncodedVideoFrame {
                    frame_id: 1,
                    pts_ms: 0,
                    is_keyframe: false,
                    is_codec_config: true,
                    encoder: quickscreen_win_kit::EncoderKind::Unknown,
                    timing: Default::default(),
                    encoded_at: None,
                    codec: config.codec,
                    annex_b_data: vec![0, 0, 0, 1, 0x67, 0x42, 0x00, 0x28, 0, 0, 0, 1, 0x68, 0xCE],
                });
                (on_frame)(EncodedVideoFrame {
                    frame_id: 2,
                    pts_ms: 16,
                    is_keyframe: true,
                    is_codec_config: false,
                    encoder: quickscreen_win_kit::EncoderKind::Unknown,
                    timing: Default::default(),
                    encoded_at: None,
                    codec: config.codec,
                    annex_b_data: vec![0, 0, 0, 1, 0x65, 0x88, 0x84, 0x21, 0xFF],
                });
            }));
            if res.is_err() {
                panicked.store(true, Ordering::SeqCst);
            }
        });
        let _ = join.join();
        Ok(())
    }

    fn update_encoding_quality(&self, _bitrate_kbps: u32, _quality: f32) {}
    fn request_key_frame(&self) {}
    async fn stop_capture(&self) {}
}

struct OsThreadAudio {
    panicked: Arc<AtomicBool>,
}

impl OsThreadAudio {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            panicked: Arc::new(AtomicBool::new(false)),
        })
    }
}

#[async_trait]
impl AudioCaptureBackend for OsThreadAudio {
    fn is_primary_tap_active(&self) -> bool {
        true
    }

    async fn start_capture(
        &self,
        _scope: AudioCaptureScope,
        _mute_local_output: bool,
        on_packet: AudioPacketCallback,
    ) -> Result<(), AudioBackendError> {
        let panicked = Arc::clone(&self.panicked);
        let join = std::thread::spawn(move || {
            let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                (on_packet)(EncodedAudioPacket {
                    pts_ms: 10,
                    sample_rate: 48_000,
                    channels: 2,
                    payload: vec![0x11; 3840],
                });
            }));
            if res.is_err() {
                panicked.store(true, Ordering::SeqCst);
            }
        });
        let _ = join.join();
        Ok(())
    }

    fn update_mute_local_output(&self, _muted: bool) -> Result<(), AudioBackendError> {
        Ok(())
    }

    fn stop_capture(&self) {}
}

struct OsThreadPowerMonitor {
    cb: Mutex<Option<PowerEventCallback>>,
}

impl OsThreadPowerMonitor {
    fn new() -> Arc<Self> {
        Arc::new(Self {
            cb: Mutex::new(None),
        })
    }

    fn emit_from_os_thread(&self, ev: SystemPowerEvent) -> bool {
        let cb = self.cb.lock().unwrap().clone();
        let join = std::thread::spawn(move || {
            std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                if let Some(cb) = cb {
                    cb(ev);
                }
            }))
            .is_ok()
        });
        join.join().unwrap_or(false)
    }
}

impl SystemPowerMonitor for OsThreadPowerMonitor {
    fn start(&self, on_event: PowerEventCallback) -> Result<(), String> {
        *self.cb.lock().unwrap() = Some(on_event);
        Ok(())
    }

    fn stop(&self) {
        *self.cb.lock().unwrap() = None;
    }
}

#[tokio::test]
async fn test_e2e_non_tokio_os_threads_emit_video_audio_window_close_and_power_events_without_panic() {
    let dir = TempDir::new().unwrap();
    let favorites = Arc::new(FavoritesStore::with_path(dir.path().join("favs.json")));
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let discovery = Arc::new(DeviceDiscoveryRegistry::new(Arc::clone(&favorites)));
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(5),
        None,
    )
    .await;
    let mut rx_events = server.subscribe_events();

    let cap = OsThreadCapture::new();
    let audio = OsThreadAudio::new();
    let power = OsThreadPowerMonitor::new();

    let ctrl = CastController::new(
        MockVdd::installed(),
        cap.clone(),
        audio.clone(),
        Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store))),
        Some(Arc::clone(&cert_store)),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );
    let coord = AppCoordinator::new(
        favorites,
        cert_store,
        discovery,
        Arc::clone(&ctrl),
        Some(power.clone()),
    );

    ctrl.switch_mode(CastMode::Mirror).await;
    ctrl.set_audio_to_tv(true).await;

    let dev = device_for_server("tv-os-thread", &server, "1920x1080@60");
    coord.connect_to_device(dev.clone()).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));
    assert!(!cap.panicked.load(Ordering::SeqCst), "capture OS thread panicked!");
    assert!(!audio.panicked.load(Ordering::SeqCst), "audio OS thread panicked!");

    // Verify ReceiverServer actually receives both video frames and audio packet emitted by plain OS threads!
    let mut video_frames = 0usize;
    let mut audio_frames = 0usize;
    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    while tokio::time::Instant::now() < deadline && (video_frames < 2 || audio_frames < 1) {
        if let Ok(Ok(ev)) = tokio::time::timeout(Duration::from_millis(100), rx_events.recv()).await {
            match ev {
                ReceiverEvent::VideoFrame(_) => video_frames += 1,
                ReceiverEvent::AudioFrame(_) => audio_frames += 1,
                _ => {}
            }
        }
    }
    assert!(video_frames >= 2, "expected >=2 video frames from OS thread, got {video_frames}");
    assert!(audio_frames >= 1, "expected >=1 audio frame from OS thread, got {audio_frames}");

    // Verify window-closed callback invoked from plain OS thread does not panic and tears down cleanly.
    ctrl.refresh_shareable_windows().await;
    ctrl.select_shareable_window_by_id(777).await;
    ctrl.switch_mode(CastMode::AppWindow).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));

    let close_cb = cap.window_closed_cb.lock().unwrap().clone().expect("window on_closed callback");
    let close_ok = std::thread::spawn(move || {
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
            close_cb();
        }))
        .is_ok()
    })
    .join()
    .unwrap_or(false);
    assert!(close_ok, "window on_closed callback panicked on OS thread!");

    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    while tokio::time::Instant::now() < deadline {
        if ctrl.state() == CastSessionState::Idle
            && ctrl.last_error().as_deref() == Some(quickscreen_win_kit::WINDOW_CLOSED_ERROR_MESSAGE)
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert_eq!(ctrl.state(), CastSessionState::Idle);
    assert_eq!(
        ctrl.last_error().as_deref(),
        Some(quickscreen_win_kit::WINDOW_CLOSED_ERROR_MESSAGE)
    );

    // Reconnect and verify power monitor ScreenLocked invoked from plain OS thread tears down cleanly.
    ctrl.switch_mode(CastMode::Mirror).await;
    coord.connect_to_device(dev).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));
    assert!(
        power.emit_from_os_thread(SystemPowerEvent::ScreenLocked),
        "power monitor callback panicked on OS thread!"
    );

    let deadline = tokio::time::Instant::now() + Duration::from_secs(2);
    while tokio::time::Instant::now() < deadline {
        if ctrl.state() == CastSessionState::Idle {
            break;
        }
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
    assert_eq!(ctrl.state(), CastSessionState::Idle);
    let _ = VideoCodec::H264;
    server.shutdown().await;
}

#[tokio::test]
async fn test_e2e_user_disconnect_immediately_ends_tv_session_without_grace_or_leak() {
    let dir = TempDir::new().unwrap();
    let cert_store = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(15),
        None,
    )
    .await;
    let mut rx_events = server.subscribe_events();

    let ctrl = CastController::new(
        MockVdd::installed(),
        OsThreadCapture::new(),
        OsThreadAudio::new(),
        Arc::new(CoreSenderTransport::new(Arc::clone(&cert_store))),
        Some(cert_store),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );

    ctrl.switch_mode(CastMode::Mirror).await;
    let dev = device_for_server("tv-disconnect-bye", &server, "1920x1080@60");
    ctrl.connect(dev).await;
    assert!(matches!(ctrl.state(), CastSessionState::Streaming { .. }));
    assert!(server.session_stats().await.is_some());

    // Drain connect events before testing user disconnect
    while tokio::time::timeout(Duration::from_millis(20), rx_events.recv())
        .await
        .is_ok()
    {}

    // User clicks "停止投屏": TV MUST receive explicit BYE and immediately emit SessionEnded
    // (NOT wait 15 seconds in ReconnectGraceStarted and NOT leak the TCP socket).
    ctrl.disconnect().await;
    assert_eq!(ctrl.state(), CastSessionState::Idle);

    let mut saw_ended = false;
    let mut saw_grace = false;
    let deadline = tokio::time::Instant::now() + Duration::from_millis(500);
    while tokio::time::Instant::now() < deadline {
        if let Ok(Ok(ev)) = tokio::time::timeout(Duration::from_millis(50), rx_events.recv()).await {
            match ev {
                ReceiverEvent::ReconnectGraceStarted { .. } => saw_grace = true,
                ReceiverEvent::SessionEnded { .. } => {
                    saw_ended = true;
                    break;
                }
                _ => {}
            }
        }
    }

    assert!(saw_ended, "TV ReceiverServer did not immediately end session after user disconnect!");
    assert!(!saw_grace, "User disconnect must send BYE and skip 15s reconnect grace!");
    assert!(server.session_stats().await.is_none());
    server.shutdown().await;
}

fn profile_coordinator(dir: &TempDir) -> Arc<AppCoordinator> {
    let favorites = Arc::new(FavoritesStore::with_path(
        dir.path().join("profiles-test.json"),
    ));
    let certs = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let discovery = Arc::new(DeviceDiscoveryRegistry::new(favorites.clone()));
    let controller = CastController::new(
        MockVdd::installed(),
        MockCapture::new(),
        MockAudio::new(false),
        Arc::new(CoreSenderTransport::new(certs.clone())),
        Some(certs.clone()),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );
    AppCoordinator::new(favorites, certs, discovery, controller, None)
}

#[tokio::test]
async fn profile_round_trip_drives_real_session_and_one_shot_does_not_stick() {
    let dir = TempDir::new().unwrap();
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(5),
        None,
    )
    .await;
    let a = device_for_server("stable-a", &server, "3840x2160@60");
    let coord = profile_coordinator(&dir);
    coord.discovery.upsert(a.clone());
    coord.select_device(Some(a.id.clone()));
    assert!(coord.device_profile(&a.id, "save", 0, 0).is_err());
    coord.connect_to_device(a.clone()).await;
    assert!(matches!(
        coord.controller.state(),
        CastSessionState::Streaming { .. }
    ));
    coord.disconnect().await;
    coord.controller.switch_mode(CastMode::Mirror).await;
    coord
        .controller
        .update_mirror_resolution_preset(MirrorResolutionPreset::Uhd4k)
        .await;
    coord
        .controller
        .update_quality_tier(StreamQualityTier::Smooth);
    coord.controller.set_audio_to_tv(true).await;
    coord.controller.set_dual_audio(true);
    coord.set_fixed_fps(24);
    coord.set_auto_reduce_resolution(false);
    coord.device_profile(&a.id, "save", 0, 0).unwrap();
    coord.toggle_favorite(&a.id);
    coord.toggle_favorite(&a.id);
    drop(coord);

    let coord = profile_coordinator(&dir);
    coord.set_auto_reduce_resolution(true);
    let mut moved = a.clone();
    moved.host = "192.168.0.31".into();
    moved.room_name = "renamed".into();
    coord.discovery.upsert(moved);
    coord.select_device(Some(a.id.clone()));
    let snap = coord.build_ui_snapshot();
    assert_eq!(snap.profile_status, "enabled");
    assert_eq!(snap.selected_mode, CastMode::Mirror);
    assert_eq!(snap.quality_tier, StreamQualityTier::Smooth);
    assert!(snap.audio_to_tv_enabled && snap.dual_audio_enabled);
    assert_eq!(snap.fixed_fps, 24);
    assert!(!snap.auto_reduce_resolution);
    coord.device_profile(&a.id, "once", 1080, 30).unwrap();
    let snap = coord.build_ui_snapshot();
    assert_eq!(
        snap.mirror_resolution_preset,
        MirrorResolutionPreset::Hd1080p
    );
    assert_eq!(snap.fixed_fps, 30);
    assert_eq!(snap.session_state, CastSessionState::Idle);
    coord.discovery.upsert(a.clone());
    coord.connect_device_by_id(&a.id).await;
    assert!(
        matches!(coord.controller.state(),CastSessionState::Streaming{session} if session.mode == CastMode::Mirror && session.height <= 1080)
    );
    coord.disconnect().await;
    let snap = coord.build_ui_snapshot();
    assert_eq!(snap.mirror_resolution_preset, MirrorResolutionPreset::Uhd4k);
    assert_eq!(snap.fixed_fps, 24);
    coord.device_profile(&a.id, "disable", 0, 0).unwrap();
    assert!(coord.build_ui_snapshot().auto_reduce_resolution);
    coord.device_profile(&a.id, "enable", 0, 0).unwrap();
    assert!(!coord.build_ui_snapshot().auto_reduce_resolution);
    coord.device_profile(&a.id, "reset", 0, 0).unwrap();
    assert_eq!(coord.build_ui_snapshot().profile_status, "none");
    server.shutdown().await;
}

#[tokio::test]
async fn profiles_separate_targets_avoid_private_window_and_pause_on_certificate_rotation() {
    let dir = TempDir::new().unwrap();
    let c = profile_coordinator(&dir);
    for id in ["stable-a", "stable-b", "manual-192.168.1.20-9870"] {
        let device = DiscoveredDevice::new(id, "Same room", "192.168.1.20");
        c.cert_store.trust_device(&"a".repeat(64), &device);
        c.discovery.upsert(device);
    }
    let select = |id: &str| c.select_device(Some(id.into()));
    select("stable-a");
    c.controller.switch_mode(CastMode::AppWindow).await;
    c.controller.refresh_shareable_windows().await;
    c.controller.select_shareable_window_by_id(777).await;
    assert!(c.controller.selected_window().is_some());
    c.device_profile("stable-a", "save", 0, 0).unwrap();
    let disk = std::fs::read_to_string(dir.path().join("profiles-test.profiles.json")).unwrap();
    for secret in ["季度汇报", "PowerPoint", "777", "192.168.1.20", "Same room"] {
        assert!(!disk.contains(secret));
    }
    select("stable-b");
    assert_eq!(c.build_ui_snapshot().selected_mode, CastMode::Extend);
    c.device_profile("stable-b", "recommend", 1080, 20).unwrap();
    select("manual-192.168.1.20-9870");
    assert!(c
        .device_profile("manual-192.168.1.20-9870", "save", 0, 0)
        .is_err());
    select("stable-a");
    assert_eq!(c.build_ui_snapshot().selected_mode, CastMode::AppWindow);
    assert!(c.controller.selected_window().is_none());
    assert!(c.device_profile("stable-b", "reset", 0, 0).is_err());
    c.cert_store.trust(&"b".repeat(64), "stable-a", None);
    select("stable-a");
    let snap = c.build_ui_snapshot();
    assert_eq!(snap.profile_status, "changed");
    assert_eq!(snap.selected_mode, CastMode::Extend);
    assert!(c.device_profile("stable-a", "enable", 0, 0).is_err());
    c.device_profile("stable-a", "reset", 0, 0).unwrap();
    select("stable-b");
    assert_eq!(c.build_ui_snapshot().fixed_fps, 20);
}

#[tokio::test]
async fn profile_corruption_and_write_failure_preserve_existing_settings() {
    let dir = TempDir::new().unwrap();
    let file = dir.path().join("profiles-test.profiles.json");
    let c = profile_coordinator(&dir);
    let device = DiscoveredDevice::new("stable-test", "TV", "192.168.1.10");
    c.cert_store.trust_device(&"a".repeat(64), &device);
    c.discovery.upsert(device.clone());
    c.select_device(Some(device.id.clone()));
    c.device_profile(&device.id, "save", 0, 0).unwrap();
    std::fs::remove_file(&file).unwrap();
    std::fs::create_dir(&file).unwrap();
    assert!(c.device_profile(&device.id, "disable", 0, 0).is_err());
    assert_eq!(c.build_ui_snapshot().profile_status, "enabled");
    std::fs::remove_dir(&file).unwrap();
    std::fs::write(&file, "invalid").unwrap();
    let c = profile_coordinator(&dir);
    c.discovery.upsert(device.clone());
    c.select_device(Some(device.id.clone()));
    assert!(!c.build_ui_snapshot().profile_notice.is_empty());
    assert!(c.device_profile(&device.id, "save", 0, 0).is_err());
    assert_eq!(std::fs::read_to_string(file).unwrap(), "invalid");
}

#[tokio::test]
async fn diagnostic_only_target_cannot_become_a_cast_or_a_favorite() {
    use quickscreen_win_kit::{BootstrapProbeMetadata, QuickConnectResult};
    let dir = TempDir::new().unwrap();
    let c = profile_coordinator(&dir);
    let result = c
        .connect_using_quick_code_with_probe("192.168.1.44", |_| async {
            Some(BootstrapProbeMetadata {
                device_id: Some("desktop-diagnostic".into()),
                diagnostics_only: true,
                ..Default::default()
            })
        })
        .await
        .unwrap();
    assert!(matches!(result, QuickConnectResult::Diagnostic { .. }));
    let snap = c.build_ui_snapshot();
    assert!(snap.devices.is_empty() && snap.offline_favorites.is_empty());
    assert!(snap.resolved_target_device_id.is_none());
    assert_eq!(snap.diagnostic_target.unwrap().id, "desktop-diagnostic");
    assert!(c.quality_target("desktop-diagnostic").is_some());
    assert!(c.favorites.record("desktop-diagnostic").is_none());
    c.connect_device_by_id("desktop-diagnostic").await;
    assert_eq!(c.controller.state(), CastSessionState::Idle);
    c.select_device(None);
    assert!(c.build_ui_snapshot().diagnostic_target.is_none());
}

#[tokio::test]
async fn probe_identity_mismatch_suspends_without_replacing_pin_or_preferences() {
    let dir = TempDir::new().unwrap();
    let c = profile_coordinator(&dir);
    let a = DiscoveredDevice::new("device-a", "Room", "192.168.8.11");
    c.discovery.upsert(a.clone());
    c.select_device(Some(a.id.clone()));
    let fingerprint = "b".repeat(64);
    c.record_probe_identity(&a, Some(&fingerprint), false);
    c.set_fixed_fps(20);
    c.device_profile(&a.id, "save", 0, 0).unwrap();
    c.record_probe_identity(&a, None, true);
    assert_eq!(c.build_ui_snapshot().fixed_fps, 0);
    assert_eq!(c.build_ui_snapshot().profile_status, "blocked");
    assert!(c.device_profile(&a.id, "save", 0, 0).is_err());
    c.record_probe_identity(&a, Some(&"c".repeat(64)), false);
    assert_eq!(
        c.cert_store.expected_fingerprint_for_device(&a).unwrap(),
        fingerprint
    );
    assert_eq!(c.build_ui_snapshot().profile_status, "blocked");
    c.record_probe_identity(&a, Some(&fingerprint), false);
    assert_eq!(c.build_ui_snapshot().fixed_fps, 20);
    c.select_device(None);
    c.record_probe_identity(&a, None, true);
    c.select_device(Some(a.id.clone()));
    assert_eq!(c.build_ui_snapshot().profile_status, "enabled");
}

#[tokio::test]
async fn audio_quality_defaults_and_persists_only_for_selected_profile() {
    let dir = TempDir::new().unwrap();
    let coord = profile_coordinator(&dir);
    let device = DiscoveredDevice::new("audio-room", "Room", "192.0.2.10");
    coord.discovery.upsert(device.clone());
    coord.select_device(Some(device.id.clone()));
    coord.record_probe_identity(&device, Some(&"ab".repeat(32)), false);
    assert_eq!(coord.build_ui_snapshot().audio_quality_hz, 24_000);
    for hz in [16_000, 24_000, 32_000, 48_000] {
        coord.controller.set_audio_quality(hz).await;
        assert_eq!(coord.build_ui_snapshot().audio_quality_hz, hz);
    }
    coord.controller.set_audio_quality(44_100).await;
    assert_eq!(coord.build_ui_snapshot().audio_quality_hz, 48_000);
    coord.device_profile(&device.id, "save", 0, 0).unwrap();
    drop(coord);
    let coord = profile_coordinator(&dir);
    assert_eq!(coord.build_ui_snapshot().audio_quality_hz, 24_000);
    coord.discovery.upsert(device.clone());
    coord.select_device(Some(device.id.clone()));
    assert_eq!(coord.build_ui_snapshot().audio_quality_hz, 48_000);
    assert!(!coord.build_ui_snapshot().audio_to_tv_enabled);
    coord.select_device(None);
    assert_eq!(coord.build_ui_snapshot().audio_quality_hz, 24_000);
}

#[tokio::test]
async fn video_profile_tracks_encoder_updates_and_resume_without_new_pictures() {
    async fn expect(server: &ReceiverServer, quality: &str, mode: &str, kbps: u32, fps: u32) {
        let last = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let v = serde_json::to_value(server.session_stats().await.unwrap()).unwrap();
                if v["video_quality"] == quality && v["video_bitrate_mode"] == mode
                    && v["video_target_kbps"] == kbps && v["video_fps"] == fps { break }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        }).await;
        assert!(last.is_ok(), "Expected {quality} {mode} {kbps} kbps at {fps} fps");
    }
    let dir = TempDir::new().unwrap();
    let certs = Arc::new(TrustedDeviceCertStore::with_path(dir.path().join("certs.json")));
    let server = start_receiver(None, CorePreemptionPolicy::LastWins, Duration::from_secs(5), None).await;
    let transport = Arc::new(CoreSenderTransport::new(certs.clone()));
    let capture = MockCapture::new();
    let controller = CastController::new(
        MockVdd::installed(), capture.clone(), MockAudio::new(false), transport.clone(), Some(certs),
        make_displays(), make_windows(), SessionMediaClock::new(),
        CastControllerConfig { grace_tick_interval: Duration::from_millis(80), ..Default::default() },
    );
    controller.connect(device_for_server("profile", &server, "1920x1080@60")).await;
    let config = capture.starts.lock().unwrap()[0].clone();
    expect(&server, "hd", "abr", config.bitrate_kbps, config.fps).await;
    let send = capture.last_on_frame.lock().unwrap().clone().unwrap();
    let frame = EncodedVideoFrame {
        frame_id: 3, pts_ms: 32, is_keyframe: false, is_codec_config: false,
        encoder: quickscreen_win_kit::EncoderKind::Software,
        timing: quickscreen_win_kit::FrameTiming {
            target_kbps: 4567, fps: 24, controls_requested: 65, controls_verified: 65,
            ..Default::default()
        },
        encoded_at: None, codec: config.codec, annex_b_data: vec![0, 0, 0, 1, 0x41],
    };
    send(frame.clone());
    expect(&server, "hd", "cbr", 4567, 24).await;
    *capture.rate_readback.lock().unwrap() = Some(quickscreen_win_kit::VideoRateReadback {
        bitrate_mode: Some("vbr"), target_kbps: Some(4350),
    });
    send(frame);
    expect(&server, "hd", "vbr", 4350, 24).await;
    controller.update_quality_tier(StreamQualityTier::Ultra);
    let requested = controller.snapshot().telemetry.bitrate_kbps;
    expect(&server, "original", "vbr", requested, 24).await;
    controller.update_quality_tier(StreamQualityTier::Smooth);
    let smooth = controller.snapshot().telemetry.bitrate_kbps;
    expect(&server, "smooth", "vbr", smooth, 24).await;
    let mut events = server.subscribe_control_events();
    transport.drop_connection_abruptly_for_test().await;
    tokio::time::timeout(Duration::from_secs(4), async {
        while !matches!(events.recv().await, Ok(ReceiverEvent::SessionResumed { .. })) {}
    }).await.unwrap();
    expect(&server, "smooth", "abr", smooth, config.fps).await;
    controller.disconnect().await;
    server.shutdown().await;
}

#[tokio::test]
async fn audio_quality_applies_before_first_packet_live_and_after_resume() {
    use quickscreen_win_kit::CastTransport;
    let dir = TempDir::new().unwrap();
    let certs = Arc::new(TrustedDeviceCertStore::with_path(dir.path().join("certs.json")));
    let server = start_receiver(None, CorePreemptionPolicy::LastWins, Duration::from_secs(5), None).await;
    let transport = Arc::new(CoreSenderTransport::new(certs.clone()));
    let audio = MockAudio::new(false);
    let controller = CastController::new(
        MockVdd::installed(), MockCapture::new(), audio.clone(), transport.clone(), Some(certs),
        make_displays(), make_windows(), SessionMediaClock::new(),
        CastControllerConfig { grace_tick_interval: Duration::from_millis(80), ..Default::default() },
    );
    controller.set_audio_to_tv(true).await;
    controller.set_audio_quality(16_000).await;
    controller.connect(device_for_server("audio-tier", &server, "1920x1080@60")).await;
    let session = server.session_stats().await.unwrap().session_id;
    for (i, (hz, kbps)) in [(16_000, 48), (24_000, 80), (32_000, 112), (48_000, 160), (48_000, 160)]
        .into_iter().enumerate()
    {
        if i == 4 {
            let mut events = server.subscribe_control_events();
            transport.drop_connection_abruptly_for_test().await;
            tokio::time::timeout(Duration::from_secs(4), async {
                while !matches!(events.recv().await, Ok(ReceiverEvent::SessionResumed { .. })) {}
                while !matches!(controller.state(), CastSessionState::Streaming { .. }) {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
            }).await.unwrap();
        } else if i != 0 {
            controller.set_audio_quality(hz).await;
            assert_eq!(audio.started_scopes.lock().unwrap().len(), 1);
        }
        let before = server.session_stats().await.unwrap().audio.rx_audio_wire_frames;
        transport.send_audio_packet(&EncodedAudioPacket {
            pts_ms: i as u32 * 10,
            sample_rate: 48_000,
            channels: 2,
            payload: vec![0x11; 1920],
        }).await;
        let stats = tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let stats = server.session_stats().await.unwrap();
                if stats.audio.rx_audio_wire_frames > before { break stats; }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        }).await.unwrap();
        assert_eq!(stats.session_id, session);
        assert_eq!(stats.audio.audio_sample_rate, hz, "round {i}");
        assert_eq!(stats.audio.audio_target_kbps, kbps);
        assert_eq!(stats.audio.audio_codec, "opus");
    }
    controller.disconnect().await;
    server.shutdown().await;
}

#[tokio::test]
async fn physical_target_sets_both_virtual_driver_and_encoder_without_scaling_to_window() {
    let dir = TempDir::new().unwrap();
    let certs = Arc::new(TrustedDeviceCertStore::with_path(
        dir.path().join("certs.json"),
    ));
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(1),
        None,
    )
    .await;
    let mut device = device_for_server("physical", &server, "3840x2160@60");
    device.display_px = Some("3440x1440@60".into());
    let vdd = MockVdd::installed();
    let capture = MockCapture::new();
    let controller = CastController::new(
        vdd.clone(),
        capture.clone(),
        MockAudio::new(false),
        Arc::new(CoreSenderTransport::new(certs.clone())),
        Some(certs),
        make_displays(),
        make_windows(),
        SessionMediaClock::new(),
        CastControllerConfig::default(),
    );
    controller.connect(device).await;
    let preset = vdd.active_display().unwrap().preset;
    assert_eq!((preset.pixel_width(), preset.pixel_height()), (3440, 1440));
    let config = capture.starts.lock().unwrap()[0].clone();
    assert_eq!((config.width, config.height), (3440, 1440));
}

#[tokio::test]
async fn authenticated_display_overrides_stale_discovery_and_tracks_rotation() {
    use quickscreen_core::session::{DisplayState, DisplayTarget};
    let dir = TempDir::new().unwrap();
    let c = profile_coordinator(&dir);
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(1),
        None,
    )
    .await;
    let mut device = device_for_server("trusted-screen", &server, "3840x2160@60");
    device.display_px = Some("1920x1080@60".into());
    let wide = DisplayTarget {
        id: "wide".into(),
        width: 5120,
        height: 2880,
        logical_width: 2560,
        logical_height: 1440,
        hz: 60,
    };
    let vertical = DisplayTarget {
        id: "portrait".into(),
        width: 2160,
        height: 3840,
        logical_width: 1080,
        logical_height: 1920,
        hz: 60,
    };
    assert!(
        server
            .set_display_state(DisplayState {
                current: Some(wide.clone()),
                choices: vec![]
            })
            .await
    );
    c.discovery.upsert(device.clone());
    c.select_device(Some(device.id.clone()));
    c.connect_device_by_id(&device.id).await;
    let dims = || match c.controller.state() {
        CastSessionState::Streaming { session } => (session.width, session.height),
        _ => (0, 0),
    };
    assert_eq!(dims(), (3840, 2160));
    assert!(
        server
            .set_display_state(DisplayState {
                current: Some(vertical),
                choices: vec![]
            })
            .await
    );
    for _ in 0..40 {
        if dims() == (2160, 3840) {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(dims(), (2160, 3840));
    assert!(
        server
            .set_display_state(DisplayState {
                current: None,
                choices: vec![]
            })
            .await
    );
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert_eq!(dims(), (2160, 3840));
    assert!(c
        .build_ui_snapshot()
        .display_match
        .unwrap()
        .modes
        .is_empty());
    assert!(
        server
            .set_display_state(DisplayState {
                current: Some(wide),
                choices: vec![]
            })
            .await
    );
    tokio::time::sleep(Duration::from_millis(400)).await;
    assert!(c.controller.last_error().is_none());
    assert_eq!(dims(), (3840, 2160));
    c.controller.disconnect().await;
    assert!(c
        .build_ui_snapshot()
        .display_match
        .is_none_or(|d| d.choices.is_empty()));
}

#[tokio::test]
async fn screen_permission_and_preferences_follow_the_verified_display() {
    use quickscreen_core::session::{DisplayState, DisplayTarget};
    let dir = TempDir::new().unwrap();
    let server = start_receiver(
        None,
        CorePreemptionPolicy::LastWins,
        Duration::from_secs(2),
        None,
    )
    .await;
    let mut events = server.subscribe_events();
    let device = device_for_server("screens", &server, "3840x2160@60");
    let a = DisplayTarget {
        id: "a".into(),
        width: 5120,
        height: 2880,
        logical_width: 2560,
        logical_height: 1440,
        hz: 60,
    };
    let b = DisplayTarget {
        id: "b".into(),
        ..a.clone()
    };
    let state = |target: DisplayTarget, allowed: bool| DisplayState {
        current: Some(target),
        choices: if allowed {
            vec![a.clone(), b.clone()]
        } else {
            vec![]
        },
    };
    assert!(server.set_display_state(state(a.clone(), false)).await);
    let c = profile_coordinator(&dir);
    c.connect_to_device(device.clone()).await;
    let snapshot = || c.build_ui_snapshot().display_match.unwrap();
    assert!(snapshot().choices.is_empty());
    assert_eq!(snapshot().resolved_scale, 150);
    assert!(c.request_display("b").await.is_err());
    c.set_display_options(1080, 100).await.unwrap();
    c.controller.update_quality_tier(StreamQualityTier::Ultra);
    assert_eq!(snapshot().options.tier, 1080);
    assert!(server.set_display_state(state(a.clone(), true)).await);
    tokio::time::timeout(Duration::from_secs(3), async {
        while snapshot().choices.is_empty() {
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
        c.request_display("b").await.unwrap();
        loop {
            if let ReceiverEvent::SelectDisplay { id, .. } = events.recv().await.unwrap() {
                assert_eq!(id, "b");
                break;
            }
        }
        assert!(server.set_display_state(state(b.clone(), false)).await);
        while snapshot().options.tier != 0 {
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
    })
    .await
    .unwrap();
    assert_eq!(snapshot().resolved_scale, 150);
    assert_eq!(c.build_ui_snapshot().quality_tier, StreamQualityTier::High);
    c.disconnect().await;
    assert!(server.set_display_state(state(a.clone(), false)).await);
    let restored = profile_coordinator(&dir);
    restored.connect_to_device(device).await;
    let rematch = restored.build_ui_snapshot().display_match.unwrap();
    assert_eq!(rematch.options.tier, 1080);
    assert_eq!(rematch.resolved_scale, 100);
    assert_eq!(
        restored.build_ui_snapshot().quality_tier,
        StreamQualityTier::Ultra
    );
    restored.disconnect().await;
}
