use std::collections::HashMap;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use quickscreen_win_kit::{
    fetch_bootstrap_metadata_with_port, ActiveCaptureToken, ActiveCaptureTokenBox,
    AudioCaptureScope, AudioShareStatus, BootstrapProbeMetadata, CastHandshakeRequest, CastMode,
    CastSessionState, CastTransport, CertTrustVerificationResult, DeviceDiscoveryRegistry,
    DeviceResolutionSpec, DisconnectReason, DiscoveredDevice, EncodedAudioPacket,
    EncodedVideoFrame, EndpointSource, FavoriteDeviceRecord, FavoritesStore, HandshakeOutcome,
    MediaSendQueue, MirrorAspectMode, MirrorResolutionPreset, PhysicalDisplayInfo,
    PreemptionPolicy, QuickConnectResolver, ResolvedEndpoint, SessionMediaClock, SessionResumeOk,
    SessionWelcome, ShareableWindowInfo, StreamQualityTier, TelemetrySnapshot, TransportError,
    TransportEventCallback, TrustedDeviceCertStore, UiAppStateSnapshot, VddDriverStatus,
    VideoCodec, VirtualDisplayPreset,
};
use tempfile::TempDir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

#[test]
fn test_cast_mode_and_mirror_aspect_chinese_copy() {
    assert_eq!(CastMode::Mirror.display_title(), "镜像屏幕");
    assert_eq!(CastMode::Extend.display_title(), "作为扩展副屏");
    assert_eq!(CastMode::AppWindow.display_title(), "共享应用窗口");

    assert_eq!(MirrorAspectMode::ALL.len(), 2);
    assert_eq!(MirrorAspectMode::KeepNative.display_title(), "保持原屏比例");
    assert_eq!(MirrorAspectMode::Fit16x9.display_title(), "适配电视 16:9");
}

#[test]
fn test_device_resolution_spec_parsing_and_labels() {
    let spec_4k = DeviceResolutionSpec::parse_strict("3840x2160@60Hz").unwrap();
    assert_eq!(spec_4k.width, 3840);
    assert_eq!(spec_4k.height, 2160);
    assert_eq!(spec_4k.refresh_rate_hz, 60);
    assert_eq!(spec_4k.tier_badge(), "4K");
    assert_eq!(spec_4k.dimensions_text(), "3840×2160");
    assert_eq!(spec_4k.compact_label(), "4K · 3840×2160");
    assert!(spec_4k.supports_4k());

    let spec_2k = DeviceResolutionSpec::parse_strict("1440×2560@120fps").unwrap();
    assert_eq!(spec_2k.width, 2560);
    assert_eq!(spec_2k.height, 1440);
    assert_eq!(spec_2k.refresh_rate_hz, 120);
    assert_eq!(spec_2k.tier_badge(), "2K");
    assert!(!spec_2k.supports_4k());

    let spec_1080 = DeviceResolutionSpec::parse_strict("1920x1080").unwrap();
    assert_eq!(spec_1080.tier_badge(), "1080p");
    assert_eq!(spec_1080.compact_label(), "1080p · 1920×1080");

    assert!(DeviceResolutionSpec::parse_strict("invalid").is_none());
    let fallback = DeviceResolutionSpec::parse("invalid");
    assert_eq!(fallback.width, 1920);
    assert_eq!(fallback.height, 1080);
}

#[test]
fn test_resolution_presets_clamped_to_tv_capability() {
    let mut tv_1080 = DiscoveredDevice::new("tv-1080", "小会议室", "192.168.1.50");
    tv_1080.max_resolution = "1920x1080@60".to_string();

    assert_eq!(
        MirrorResolutionPreset::supported_presets(Some(&tv_1080)),
        vec![MirrorResolutionPreset::Hd1080p]
    );
    assert_eq!(
        MirrorResolutionPreset::Uhd4k.clamped(Some(&tv_1080)),
        MirrorResolutionPreset::Hd1080p
    );
    assert_eq!(
        VirtualDisplayPreset::supported_presets(Some(&tv_1080)),
        vec![VirtualDisplayPreset::Hd1080p60]
    );
    assert_eq!(
        VirtualDisplayPreset::Uhd4kHidpi.clamped(Some(&tv_1080)),
        VirtualDisplayPreset::Hd1080p60
    );

    let mut tv_4k = DiscoveredDevice::new("tv-4k", "大会议室", "192.168.1.51");
    tv_4k.max_resolution = "3840x2160@60".to_string();
    assert_eq!(
        MirrorResolutionPreset::supported_presets(Some(&tv_4k)).len(),
        2
    );
    assert_eq!(
        VirtualDisplayPreset::supported_presets(Some(&tv_4k)).len(),
        4
    );
    assert_eq!(
        VirtualDisplayPreset::Uhd4k2kHidpi.clamped(Some(&tv_4k)),
        VirtualDisplayPreset::Uhd4k2kHidpi
    );
}

#[test]
fn test_codec_caps_and_preferred_codecs() {
    let mut txt = HashMap::new();
    txt.insert("id".to_string(), "tv-cap-1".to_string());
    txt.insert("room".to_string(), "4K 演示厅".to_string());
    txt.insert("org".to_string(), "研发中心".to_string());
    txt.insert("codecs".to_string(), "h264,h265".to_string());
    txt.insert("max_res".to_string(), "1920x1080@60".to_string());
    txt.insert(
        "codec_caps".to_string(),
        "h265:3840x2160@60,h264:1920x1080@60".to_string(),
    );
    txt.insert("pin".to_string(), "1".to_string());
    txt.insert("busy".to_string(), "0".to_string());
    txt.insert("preempt".to_string(), "lock".to_string());
    txt.insert("ver".to_string(), "1.0.23".to_string());

    let dev = DiscoveredDevice::from_mdns("demo", "192.168.1.88", 9870, &txt).unwrap();
    assert_eq!(dev.id, "tv-cap-1");
    assert!(dev.requires_pin);
    assert!(!dev.is_busy);
    assert_eq!(dev.preemption_policy, PreemptionPolicy::FirstLocked);
    assert!(dev.resolution_spec().supports_4k());
    assert_eq!(
        dev.preferred_codecs(3840, 2160),
        vec![VideoCodec::H265, VideoCodec::H264]
    );

    assert_eq!(
        dev.sender_codecs(1920, 1080, false),
        vec![VideoCodec::H264, VideoCodec::H265]
    );
    assert_eq!(
        dev.sender_codecs(1920, 1080, true),
        vec![VideoCodec::H265, VideoCodec::H264]
    );
    assert_eq!(
        dev.sender_codecs(3840, 2160, false),
        vec![VideoCodec::H265, VideoCodec::H264]
    );
    let code = dev.quick_connect_code().expect("should generate code");
    let resolved = QuickConnectResolver::resolve(&code).unwrap();
    assert_eq!(resolved.host, "192.168.1.88");
    assert_eq!(resolved.port, 9870);
    assert_eq!(resolved.source, EndpointSource::QuickCode);
}

#[test]
fn test_stream_quality_tier_descriptions_and_bitrate() {
    assert!(StreamQualityTier::High
        .detail_description(3840, 2160)
        .contains("4K 约 36 Mbps"));
    assert!(StreamQualityTier::High
        .detail_description(2560, 1440)
        .contains("2K 约 24 Mbps"));
    assert!(StreamQualityTier::High
        .detail_description(1920, 1080)
        .contains("1080p 约 16 Mbps"));
    assert!(StreamQualityTier::Ultra
        .detail_description(3840, 2160)
        .contains("52 Mbps"));

    assert_eq!(
        StreamQualityTier::recommended_bitrate_kbps(3840, 2160, VideoCodec::H265, StreamQualityTier::High),
        36_000
    );
    assert_eq!(
        StreamQualityTier::recommended_bitrate_kbps(1920, 1080, VideoCodec::H264, StreamQualityTier::Smooth),
        12_000
    );
}

#[test]
fn favorite_retains_management_port_distinct_from_control_port() {
    let mut tv = DiscoveredDevice::new("test-port", "TV", "192.168.1.10");
    tv.web_port = Some(9981);
    let record = FavoriteDeviceRecord::from_device(&tv, 1);
    let json = serde_json::to_string(&record).unwrap();
    let saved: FavoriteDeviceRecord = serde_json::from_str(&json).unwrap();
    assert_eq!(saved.to_discovered_device().web_port, Some(9981));
    assert_eq!(saved.port, tv.port);
}

#[test]
fn test_favorites_store_persistence_and_tray_only_mode() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("favorites.json");
    std::fs::write(&path, r#"{"trayOnlyMode":false}"#).unwrap();
    let dev = DiscoveredDevice::new("tv-fav-1", "一楼会议室", "192.168.10.12");

    {
        let store = FavoritesStore::with_path(&path);
        assert!(!store.tray_only_mode());
        assert_eq!(store.fixed_fps(),0);
        store.set_fixed_fps(20);
        assert!(!store.auto_reduce_resolution());
        store.set_auto_reduce_resolution(true);
        assert!(store.toggle_favorite(&dev.id, Some(&dev)));
        assert!(store.is_favorite(&dev.id));
        store.set_tray_only_mode(true);
        assert!(store.tray_only_mode());
    }

    let reloaded = FavoritesStore::with_path(&path);
    assert!(reloaded.is_favorite("tv-fav-1"));
    assert!(reloaded.tray_only_mode());
    assert_eq!(reloaded.fixed_fps(),20);
    assert!(reloaded.auto_reduce_resolution());
    reloaded.set_auto_reduce_resolution(false);
    assert!(!FavoritesStore::with_path(&path).auto_reduce_resolution());
    assert_eq!(reloaded.favorite_records().len(), 1);
    assert_eq!(reloaded.favorite_records()[0].room_name, "一楼会议室");
}

#[test]
fn test_trusted_cert_store_tofu_pinning_and_colon_formatting() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("trusted_certs.json");

    let fp1 = "aabbccddeeff00112233445566778899aabbccddeeff00112233445566778899";
    let fp2 = "11223344556677889900aabbccddeeff11223344556677889900aabbccddeeff";

    assert_eq!(
        TrustedDeviceCertStore::format_fingerprint("aabbcc"),
        "AA:BB:CC"
    );
    assert_eq!(TrustedDeviceCertStore::format_fingerprint(""), "（无指纹）");

    let store = TrustedDeviceCertStore::with_path(&path);
    assert_eq!(
        store.verify_or_trust("tv-1", Some("192.168.1.99"), fp1),
        CertTrustVerificationResult::FirstTrust
    );
    // Manual quick-connect alias to same host shares TOFU pin!
    assert_eq!(
        store.verify_or_trust("manual-192.168.1.99-9870", Some("192.168.1.99"), fp1),
        CertTrustVerificationResult::Trusted
    );
    // Different fingerprint at same host triggers mismatch
    assert_eq!(
        store.verify_or_trust("manual-192.168.1.99-9870", Some("192.168.1.99"), fp2),
        CertTrustVerificationResult::Mismatch {
            expected: fp1.to_string(),
            actual: fp2.to_string(),
        }
    );

    // Re-trust updates both device_id and linked host
    store.trust(fp2, "tv-1", Some("192.168.1.99"));
    let reloaded = TrustedDeviceCertStore::with_path(&path);
    assert_eq!(
        reloaded.expected_fingerprint("tv-1", Some("192.168.1.99")).as_deref(),
        Some(fp2)
    );
    assert_eq!(
        reloaded
            .expected_fingerprint("manual-192.168.1.99-9870", None)
            .as_deref(),
        Some(fp2)
    );
}

#[test]
fn test_discovery_sorting_realtime_favorite_and_strict_locking() {
    let dir = TempDir::new().unwrap();
    let favorites = Arc::new(FavoritesStore::with_path(dir.path().join("favs.json")));
    let registry = DeviceDiscoveryRegistry::new(favorites);

    let tv_a = DiscoveredDevice::new("tv-a", "A 会议室", "192.168.1.10");
    let tv_b = DiscoveredDevice::new("tv-b", "B 会议室", "192.168.1.11");

    // Single online TV auto-selection
    registry.upsert_mdns_device(tv_a.clone(), "a._quickscreen._tcp.local.".into());
    assert_eq!(
        registry.resolved_target_device(None).map(|d| d.id),
        Some("tv-a".to_string())
    );

    // With 2 online TVs, no implicit auto-selection
    registry.upsert_mdns_device(tv_b.clone(), "b._quickscreen._tcp.local.".into());
    assert!(registry.resolved_target_device(None).is_none());
    assert_eq!(registry.devices()[0].id, "tv-a");
    assert_eq!(registry.devices()[1].id, "tv-b");

    // Instant real-time favorite moves tv-b to the top immediately!
    assert!(registry.toggle_favorite("tv-b"));
    assert_eq!(registry.devices()[0].id, "tv-b");
    assert_eq!(registry.devices()[1].id, "tv-a");

    // Strict locking: if tv-b goes offline, resolve_locked_device returns None (NEVER falls back to tv-a)
    registry.remove_mdns_service("b._quickscreen._tcp.local.");
    assert!(registry.resolve_locked_device(Some("tv-b")).is_none());
    assert!(registry.resolved_target_device(Some("tv-b")).is_none());
    assert_eq!(registry.offline_favorites().len(), 1);
    assert_eq!(registry.offline_favorites()[0].id, "tv-b");
}

#[tokio::test]
async fn recent_success_returns_without_mdns_only_for_matching_identity() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("recent.json");
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let store = FavoritesStore::with_path(path.clone());
    let mut tv = DiscoveredDevice::new("known", "TV", "127.0.0.1");
    tv.web_port = Some(port);
    store.remember_connection(&tv);
    let registry = DeviceDiscoveryRegistry::new(Arc::new(FavoritesStore::with_path(path)));
    assert!(registry.devices().is_empty() && registry.offline_favorites().is_empty());
    let server = tokio::spawn(async move {
        for id in ["other", "", "known"] {
            let (mut sock, _) = listener.accept().await.unwrap();
            let _ = sock.read(&mut [0u8; 512]).await;
            let body = serde_json::json!({"device_id":id,"room_name":"TV"}).to_string();
            let response = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",body.len(),body);
            sock.write_all(response.as_bytes()).await.unwrap();
        }
    });
    for count in [0,0,1] {
        registry.probe_offline_favorites_once(None, 9980, Duration::from_secs(1)).await;
        assert_eq!(registry.devices().len(), count);
    }
    server.await.unwrap();
    assert!(!registry.is_favorite("known"));
}

#[tokio::test]
async fn test_local_mock_http_bootstrap_favorite_probe() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();

    let server_task = tokio::spawn(async move {
        for _ in 0..2 {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let mut req_buf = [0u8; 512];
            let _ = sock.read(&mut req_buf).await;
            let body = serde_json::json!({
                "device_id": "tv-fav-http",
                "room_name": "高管会议室",
                "max_res": "3840x2160@60",
                "codec_caps": "h265:3840x2160@60,h264:1920x1080@60",
                "supported_codecs": ["h265", "h264"],
                "max_wallpaper_width": 7680,
                "max_wallpaper_height": 4320,
                "cast_state": "IDLE",
                "app_version": "1.0.23"
            })
            .to_string();
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            let _ = sock.write_all(resp.as_bytes()).await;
            let _ = sock.shutdown().await;
        }
    });

    // Direct probe works
    let meta = fetch_bootstrap_metadata_with_port("127.0.0.1", port, Duration::from_millis(700))
        .await
        .expect("bootstrap probe should succeed");
    assert_eq!(meta.device_id.as_deref(), Some("tv-fav-http"));

    // Verify wallpaper dimensions NEVER inflate decode capability when max_res is absent
    let wallpaper_only = BootstrapProbeMetadata {
        device_id: Some("tv-wp".into()),
        room_name: Some("壁纸测试".into()),
        max_wallpaper_width: Some(3840),
        max_wallpaper_height: Some(2160),
        ..Default::default()
    };
    let wp_dev = wallpaper_only.resolve_probed_device(&ResolvedEndpoint {
        host: "127.0.0.1".into(),
        port: 9870,
        source: EndpointSource::DirectAddress,
    });
    assert!(!wp_dev.resolution_spec().supports_4k());

    // Offline favorite comes online via unicast bootstrap probe even without mDNS!
    let dir = TempDir::new().unwrap();
    let favorites = Arc::new(FavoritesStore::with_path(dir.path().join("favs.json")));
    let mut fav_dev = DiscoveredDevice::new("tv-fav-http", "高管会议室", "127.0.0.1");
    fav_dev.max_resolution = "1920x1080@60".into();
    favorites.toggle_favorite(&fav_dev.id, Some(&fav_dev));

    let registry = DeviceDiscoveryRegistry::new(favorites);
    assert!(registry.devices().is_empty());
    assert_eq!(registry.offline_favorites().len(), 1);

    registry
        .probe_offline_favorites_once(None, port, Duration::from_millis(700))
        .await;

    assert_eq!(registry.devices().len(), 1);
    assert_eq!(registry.devices()[0].id, "tv-fav-http");
    assert!(registry.devices()[0].resolution_spec().supports_4k());
    assert!(registry.offline_favorites().is_empty());

    server_task.await.unwrap();

    // Once mock HTTP server stops, next probe moves device back to offline_favorites
    registry
        .probe_offline_favorites_once(None, port, Duration::from_millis(200))
        .await;
    assert!(registry.devices().is_empty());
    assert_eq!(registry.offline_favorites().len(), 1);
}

struct SlowTransport {
    video_sent: Arc<Mutex<Vec<u32>>>,
    audio_sent: Arc<Mutex<Vec<u32>>>,
    delay: Duration,
}

#[async_trait]
impl CastTransport for SlowTransport {
    async fn connect(
        &self,
        _device: &DiscoveredDevice,
        _request: &CastHandshakeRequest,
        _event_handler: TransportEventCallback,
    ) -> Result<HandshakeOutcome, TransportError> {
        unreachable!()
    }
    async fn submit_pin(&self, _pin: &str) -> Result<SessionWelcome, TransportError> {
        unreachable!()
    }
    async fn resume_session(
        &self,
        _device: &DiscoveredDevice,
        _session_id: &str,
        _session_token: &str,
    ) -> Result<SessionResumeOk, TransportError> {
        unreachable!()
    }
    async fn send_switch_mode(&self, _: CastMode, _: u32, _: u32, _: u32) -> Result<(), TransportError> {
        Ok(())
    }
    async fn send_set_audio(&self, _: bool) -> Result<(), TransportError> {
        Ok(())
    }
    async fn set_audio_quality(&self, _: &str, _: u32) {}
    async fn send_video_frame(&self, frame: &EncodedVideoFrame) {
        tokio::time::sleep(self.delay).await;
        self.video_sent.lock().unwrap().push(frame.frame_id);
    }
    async fn send_audio_packet(&self, packet: &EncodedAudioPacket) {
        self.audio_sent.lock().unwrap().push(packet.pts_ms);
    }
    async fn disconnect(&self, _: DisconnectReason) {}
}

#[tokio::test]
async fn direct_audio_fifo_continues_during_slow_video() {
    let transport = Arc::new(SlowTransport {
        video_sent: Default::default(),
        audio_sent: Default::default(),
        delay: Duration::from_secs(3),
    });
    let queue = MediaSendQueue::new(transport.clone(), 8, 32, None, Arc::new(|| {}));
    queue.enqueue_video(EncodedVideoFrame {
        frame_id: 1, pts_ms: 0, is_keyframe: true, is_codec_config: false,
        encoder: quickscreen_win_kit::EncoderKind::Software,
        timing: Default::default(), encoded_at: None,
        codec: VideoCodec::H264, annex_b_data: vec![1],
    }, None);
    tokio::task::yield_now().await;
    for pts_ms in 0..20 {
        queue.enqueue_audio(EncodedAudioPacket {
            pts_ms, sample_rate: 48_000, channels: 2, payload: vec![1, 2, 3, 4],
        }, None);
    }
    tokio::time::sleep(Duration::from_millis(100)).await;
    assert!(transport.video_sent.lock().unwrap().is_empty());
    assert_eq!(*transport.audio_sent.lock().unwrap(), (0..20).collect::<Vec<_>>());
    queue.close();
}

#[tokio::test]
async fn capture_gate_detects_stale_and_queued_video_and_clears_on_reset() {
    let transport = Arc::new(SlowTransport {
        video_sent: Default::default(),
        audio_sent: Default::default(),
        delay: Duration::from_millis(25),
    });
    let queue = MediaSendQueue::new(transport, 8, 32, None, Arc::new(|| {}));
    let mut frame = EncodedVideoFrame {
        frame_id: 1,
        pts_ms: 0,
        is_keyframe: true,
        is_codec_config: false,
        encoder: quickscreen_win_kit::EncoderKind::Software,
        timing: Default::default(),
        encoded_at: Some(std::time::Instant::now() - Duration::from_millis(100)),
        codec: VideoCodec::H264,
        annex_b_data: vec![1],
    };
    // No yield on this current-thread runtime until after the queue checks.
    queue.enqueue_video(frame.clone(), None);
    assert!(queue.video_backlogged());
    queue.reset(false);
    assert!(!queue.video_backlogged());
    frame.encoded_at = None;
    queue.enqueue_video(frame.clone(), None);
    assert!(!queue.video_backlogged());
    frame.frame_id += 1;
    queue.enqueue_video(frame, None);
    assert!(queue.video_backlogged());
    assert_eq!(queue.stats().dropped_video_frames, 0);
    queue.close();
    assert!(!queue.video_backlogged());
}

#[tokio::test]
async fn test_session_clock_and_media_send_queue_backpressure() {
    let now_ns = Arc::new(Mutex::new(1_000_000_000u64));
    let provider = {
        let now_ns = Arc::clone(&now_ns);
        move || *now_ns.lock().unwrap()
    };
    let clock = SessionMediaClock::with_now_provider(provider);
    assert_eq!(clock.pts_ms(), 0);
    *now_ns.lock().unwrap() += 250_000_000;
    assert_eq!(clock.pts_ms(), 250);
    clock.reset();
    assert_eq!(clock.pts_ms(), 0);

    let video_sent = Arc::new(Mutex::new(Vec::new()));
    let audio_sent = Arc::new(Mutex::new(Vec::new()));
    let transport = Arc::new(SlowTransport {
        video_sent: Arc::clone(&video_sent),
        audio_sent: Arc::clone(&audio_sent),
        delay: Duration::from_millis(25),
    });
    let drop_callbacks = Arc::new(AtomicUsize::new(0));
    let drop_cb = {
        let drop_callbacks = Arc::clone(&drop_callbacks);
        Arc::new(move || {
            drop_callbacks.fetch_add(1, Ordering::SeqCst);
        })
    };

    let token_box = ActiveCaptureTokenBox::new(Some(ActiveCaptureToken {
        op_id: 1,
        generation: 1,
    }));
    let queue = MediaSendQueue::new(transport, 4, 8, Some(token_box.clone()), drop_cb);
    let active_tok = Some(ActiveCaptureToken {
        op_id: 1,
        generation: 1,
    });

    // Enqueue 1 CSD frame + 6 non-CSD frames rapidly to force drops while preserving CSD!
    queue.enqueue_video(
        EncodedVideoFrame {
            frame_id: 1,
            pts_ms: 0,
            is_keyframe: false,
            is_codec_config: true,
            encoder: quickscreen_win_kit::EncoderKind::Unknown,
            timing: Default::default(),
            encoded_at: None,
            codec: VideoCodec::H264,
            annex_b_data: vec![0, 0, 0, 1, 0x67],
        },
        active_tok,
    );
    for id in 2..=8 {
        queue.enqueue_video(
            EncodedVideoFrame {
                frame_id: id,
                pts_ms: id * 16,
                is_keyframe: id == 2,
                is_codec_config: false,
                encoder: quickscreen_win_kit::EncoderKind::Unknown,
                timing: Default::default(),
                encoded_at: None,
                codec: VideoCodec::H264,
                annex_b_data: vec![0, 0, 0, 1, 0x41],
            },
            active_tok,
        );
    }

    // Stale token is ignored immediately
    queue.enqueue_audio(
        EncodedAudioPacket {
            pts_ms: 999,
            sample_rate: 48_000,
            channels: 2,
            payload: vec![1, 2, 3, 4],
        },
        Some(ActiveCaptureToken {
            op_id: 99,
            generation: 1,
        }),
    );

    tokio::time::sleep(Duration::from_millis(250)).await;
    // The missing IDR invalidates every queued P frame. No new IDR has arrived.
    assert_eq!(*video_sent.lock().unwrap(), vec![1]);
    assert_eq!(drop_callbacks.load(Ordering::SeqCst), 1);
    for id in 9..=11 {
        queue.enqueue_video(EncodedVideoFrame {
            frame_id: id,
            pts_ms: id * 16,
            is_keyframe: id == 10,
            is_codec_config: false,
            encoder: quickscreen_win_kit::EncoderKind::Software,
            timing: Default::default(),
            encoded_at: None,
            codec: VideoCodec::H264,
            annex_b_data: vec![1],
        }, active_tok);
    }
    tokio::time::sleep(Duration::from_millis(150)).await;
    assert_eq!(*video_sent.lock().unwrap(), vec![1, 10, 11]);
    assert!(queue.stats().dropped_video_frames >= 1);
    assert!(video_sent.lock().unwrap().contains(&1)); // CSD frame preserved!
    assert!(audio_sent.lock().unwrap().is_empty()); // Stale audio dropped!
}

#[test]
fn test_ui_app_state_snapshot_json_schema() {
    let dev = DiscoveredDevice::new("tv-ui-1", "旗舰会议室", "192.168.1.20");
    let snap = UiAppStateSnapshot {
        display_match: None,
        diagnostic_target: None,
        profile_status: "none".into(),
        profile_notice: String::new(),
        target_fingerprint: String::new(),
        devices: vec![dev.clone()],
        offline_favorites: vec![FavoriteDeviceRecord::from_device(&dev, 1234)],
        starred_device_ids: vec!["tv-ui-1".into()],
        is_scanning: true,
        selected_device_id: Some("tv-ui-1".into()),
        resolved_target_device_id: Some("tv-ui-1".into()),
        is_selected_device_offline: false,
        session_state: CastSessionState::Idle,
        selected_mode: CastMode::Extend,
        selected_preset: VirtualDisplayPreset::Hd1080p60,
        supported_extend_presets: VirtualDisplayPreset::ALL.to_vec(),
        mirror_aspect_mode: MirrorAspectMode::KeepNative,
        mirror_resolution_preset: MirrorResolutionPreset::Hd1080p,
        supported_mirror_presets: MirrorResolutionPreset::ALL.to_vec(),
        window_resolution_preset: MirrorResolutionPreset::Hd1080p,
        supported_window_presets: MirrorResolutionPreset::ALL.to_vec(),
        quality_tier: StreamQualityTier::High,
        quality_detail_description: StreamQualityTier::High
            .detail_description(3840, 2160)
            .into(),
        audio_to_tv_enabled: false,
        dual_audio_enabled: false,
        audio_quality_hz: 24_000,
        audio_share_status: AudioShareStatus::Off,
        vdd_status: VddDriverStatus::NotInstalled,
        physical_displays: vec![PhysicalDisplayInfo {
            id: 1,
            name: "主显示器".into(),
            width: 1920,
            height: 1080,
            pixel_width: 1920,
            pixel_height: 1080,
            is_main: true,
        }],
        selected_mirror_display_id: Some(1),
        is_selected_mirror_display_missing: false,
        shareable_windows: vec![ShareableWindowInfo {
            id: 42,
            title: "VS Code".into(),
            app_name: "Code".into(),
            exe_name: "Code.exe".into(),
            owning_pid: 9001,
            width: 1600,
            height: 900,
            is_on_screen: true,
            thumbnail_data_url: None,
            app_icon_data_url: None,
        }],
        selected_window_id: None,
        telemetry: TelemetrySnapshot::default(),
        is_submitting_pin: false,
        pending_cert_verification: None,
        last_error: None,
        tray_only_mode: false,
        fixed_fps: 0,
        auto_reduce_resolution: false,
        app_version: "1.0.23".into(),
    };

    let json = serde_json::to_value(&snap).unwrap();
    assert_eq!(json["vddStatus"]["kind"], "not_installed");
    assert_eq!(json["sessionState"]["kind"], "idle");
    assert_eq!(json["audioShareStatus"]["kind"], "off");
    assert_eq!(json["audioToTvEnabled"], false);
    assert_eq!(json["mirrorAspectMode"], "keep_native");
    assert_eq!(json["devices"][0]["resolutionSpec"]["supports4k"], true);
    assert_eq!(
        json["devices"][0]["resolutionSpec"]["compactLabel"],
        "4K · 3840×2160"
    );
    assert!(json["devices"][0]["quickConnectCode"].is_string());
    assert_eq!(json["telemetry"]["formattedRttText"], "待测");
    assert_eq!(
        serde_json::to_value(AudioCaptureScope::ProcessTree {
            pid: 123,
            app_name: "Chrome".into()
        })
        .unwrap()["kind"],
        "process_tree"
    );
}

#[tokio::test]
async fn test_chunked_http_bootstrap_probe() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();

    let server_task = tokio::spawn(async move {
        let (mut sock, _) = listener.accept().await.unwrap();
        let mut req_buf = [0u8; 512];
        let _ = sock.read(&mut req_buf).await;
        let part1 = r#"{"device_id":"tv-chunked","#;
        let part2 = r#""room_name":"分块会议室","max_res":"1920x1080@60"}"#;
        let resp = format!(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n{:x}\r\n{}\r\n{:x}\r\n{}\r\n0\r\n\r\n",
            part1.len(),
            part1,
            part2.len(),
            part2
        );
        let _ = sock.write_all(resp.as_bytes()).await;
        let _ = sock.shutdown().await;
    });

    let meta = fetch_bootstrap_metadata_with_port("127.0.0.1", port, Duration::from_millis(700))
        .await
        .expect("chunked bootstrap probe must succeed");
    assert_eq!(meta.device_id.as_deref(), Some("tv-chunked"));
    assert_eq!(meta.room_name.as_deref(), Some("分块会议室"));
    server_task.await.unwrap();
}
