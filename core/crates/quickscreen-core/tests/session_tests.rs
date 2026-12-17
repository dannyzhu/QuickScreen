use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::time::Duration;

use quickscreen_core::discovery::PreemptionPolicy;
use quickscreen_core::session::{
    read_tcp_frame, write_tcp_frame, CastMode, ReceiverConfig, ReceiverEvent, ReceiverServer,
    SenderClient, SenderConfig, SenderEvent, SessionError, TransportMode, TCP_CHANNEL_CONTROL,
    TCP_CHANNEL_MEDIA, TCP_FRAME_MAGIC,
};
use tokio::time::timeout;

#[tokio::test]
async fn handshake_udp_video_audio_streaming_switch_mode_audio_toggle_and_ping_pong() {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        pin: None,
        preemption_policy: PreemptionPolicy::LastWins,
        supported_codecs: vec!["h265".into(), "h264".into()],
        grace_period: Duration::from_secs(15),
        max_bitrate_kbps: 20_000,
        disable_udp_probe_reply: false,
        tls_identity: None,
    })
    .await
    .expect("start receiver server");

    let mut rx_events = server.subscribe_events();
    let tcp_addr = server.tcp_addr();

    let client = SenderClient::connect(
        tcp_addr,
        SenderConfig {
            client_id: "mac-test-1".into(),
            client_name: "Danny's MacBook Pro".into(),
            platform: "macos".into(),
            supported_codecs: vec!["h265".into(), "h264".into()],
            desired_mode: CastMode::Extend,
            width: 1920,
            height: 1080,
            fps: 60,
            audio_enabled: true,
            pin: None,
            udp_probe_timeout: Duration::from_millis(400),
            force_tcp_fallback: false,
            expected_server_cert_sha256: None,
            connect_timeout: Duration::from_secs(5),
        },
    )
    .await
    .expect("sender connect");

    assert_eq!(client.transport_mode(), TransportMode::Udp);
    assert_eq!(client.welcome().selected_codec, "h265");
    assert_eq!(client.welcome().grace_period_sec, 15);

    // Send a multi-fragment video frame (> 1200B) and an audio frame over UDP
    let video_payload: Vec<u8> = (0..3200).map(|i| ((i * 13) % 251) as u8).collect();
    client
        .send_video_frame(1, 16, true, true, &video_payload)
        .await
        .expect("send video");

    let audio_payload = vec![0x5Au8; 480];
    client
        .send_audio_frame(1, 16, &audio_payload)
        .await
        .expect("send audio");

    // Verify receiver assembled both frames
    let mut got_video = false;
    let mut got_audio = false;
    let recv_result = timeout(Duration::from_secs(3), async {
        while !(got_video && got_audio) {
            match rx_events.recv().await.unwrap() {
                ReceiverEvent::VideoFrame(frame) => {
                    assert_eq!(frame.frame_id, 1);
                    assert_eq!(frame.pts_ms, 16);
                    assert!(frame.is_keyframe);
                    assert!(frame.is_codec_config);
                    assert_eq!(frame.data, video_payload);
                    got_video = true;
                }
                ReceiverEvent::AudioFrame(frame) => {
                    assert_eq!(frame.frame_id, 1);
                    assert_eq!(frame.pts_ms, 16);
                    assert_eq!(frame.data, audio_payload);
                    got_audio = true;
                }
                _ => {}
            }
        }
    })
    .await;
    assert!(
        recv_result.is_ok(),
        "timed out waiting for UDP video & audio frames"
    );

    // SWITCH_MODE and SET_AUDIO
    client
        .switch_mode(CastMode::Mirror, 3840, 2160, 60)
        .await
        .expect("switch mode");
    client.set_audio(false).await.expect("set audio false");

    let mut saw_mode = false;
    let mut saw_audio_toggle = false;
    let ctrl_result = timeout(Duration::from_secs(2), async {
        while !(saw_mode && saw_audio_toggle) {
            match rx_events.recv().await.unwrap() {
                ReceiverEvent::ModeSwitched {
                    mode,
                    width,
                    height,
                    fps,
                    ..
                } => {
                    assert_eq!(mode, CastMode::Mirror);
                    assert_eq!((width, height, fps), (3840, 2160, 60));
                    saw_mode = true;
                }
                ReceiverEvent::AudioToggled { enabled, .. } => {
                    assert!(!enabled);
                    saw_audio_toggle = true;
                }
                _ => {}
            }
        }
    })
    .await;
    assert!(
        ctrl_result.is_ok(),
        "timed out waiting for SWITCH_MODE & SET_AUDIO"
    );

    // PING / PONG
    let rtt_us = client.ping().await.expect("ping should succeed");
    assert!(
        rtt_us < 1_000_000,
        "localhost RTT should be under 1s, got {rtt_us}us"
    );

    // Clean BYE
    client.bye("user_disconnect").await.expect("bye");
    let ended = timeout(Duration::from_secs(2), async {
        loop {
            if let ReceiverEvent::SessionEnded { reason, .. } = rx_events.recv().await.unwrap() {
                return reason;
            }
        }
    })
    .await
    .expect("session should end cleanly");
    assert_eq!(ended, "user_disconnect");

    server.shutdown().await;
}

#[tokio::test]
async fn unified_tcp_frame_uses_exact_0x24_channel_u32_be_layout() {
    let mut wire = Vec::new();
    write_tcp_frame(&mut wire, TCP_CHANNEL_CONTROL, b"{\"type\":\"PING\"}")
        .await
        .unwrap();
    assert_eq!(wire[0], TCP_FRAME_MAGIC);
    assert_eq!(wire[1], TCP_CHANNEL_CONTROL);
    assert_eq!(&wire[2..6], &(15u32.to_be_bytes()));
    assert_eq!(&wire[6..], b"{\"type\":\"PING\"}");

    let mut cursor = std::io::Cursor::new(wire);
    let (ch, body) = read_tcp_frame(&mut cursor).await.unwrap();
    assert_eq!(ch, TCP_CHANNEL_CONTROL);
    assert_eq!(body, b"{\"type\":\"PING\"}");

    let mut media_wire = Vec::new();
    write_tcp_frame(
        &mut media_wire,
        TCP_CHANNEL_MEDIA,
        &[0xA1, 0x01, 0x02, 0x03],
    )
    .await
    .unwrap();
    assert_eq!(media_wire[0], 0x24);
    assert_eq!(media_wire[1], 0x01);
    assert_eq!(&media_wire[2..6], &[0x00, 0x00, 0x00, 0x04]);
}

#[tokio::test]
async fn pin_challenge_accepts_valid_pin_and_rejects_wrong_or_missing_pin() {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        pin: Some("4829".into()),
        ..ReceiverConfig::default()
    })
    .await
    .unwrap();
    let addr = server.tcp_addr();

    // Missing PIN -> PinRequired
    let err_missing = SenderClient::connect(
        addr,
        SenderConfig {
            pin: None,
            ..SenderConfig::default()
        },
    )
    .await;
    assert!(matches!(
        err_missing,
        Err(SessionError::PinRequired {
            ref challenge_nonce,
            ref server_cert_sha256,
        }) if !challenge_nonce.is_empty() && server_cert_sha256 == server.cert_sha256()
    ));

    // Wrong PIN -> Rejected with INVALID_PIN
    let err_wrong = SenderClient::connect(
        addr,
        SenderConfig {
            pin: Some("9999".into()),
            ..SenderConfig::default()
        },
    )
    .await;
    assert!(matches!(
        err_wrong,
        Err(SessionError::Rejected { ref code, .. }) if code == "INVALID_PIN"
    ));

    // Correct PIN -> Welcome
    let client = SenderClient::connect(
        addr,
        SenderConfig {
            pin: Some("4829".into()),
            ..SenderConfig::default()
        },
    )
    .await
    .expect("correct 4-digit PIN should connect");
    client.bye("done").await.unwrap();
    server.shutdown().await;
}

#[tokio::test]
async fn last_wins_preempts_existing_client_with_preempted_notice() {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        preemption_policy: PreemptionPolicy::LastWins,
        ..ReceiverConfig::default()
    })
    .await
    .unwrap();
    let addr = server.tcp_addr();

    let client1 = SenderClient::connect(
        addr,
        SenderConfig {
            client_name: "Alice MacBook".into(),
            ..SenderConfig::default()
        },
    )
    .await
    .unwrap();
    let mut c1_events = client1.subscribe_events();

    let client2 = SenderClient::connect(
        addr,
        SenderConfig {
            client_name: "Bob MacBook".into(),
            ..SenderConfig::default()
        },
    )
    .await
    .expect("second client should preempt under LAST_WINS");

    let preempted_by = timeout(Duration::from_secs(2), async {
        loop {
            if let SenderEvent::Preempted { by_client_name } = c1_events.recv().await.unwrap() {
                return by_client_name;
            }
        }
    })
    .await
    .expect("client1 should receive PREEMPTED");
    assert_eq!(preempted_by, "Bob MacBook");

    client2.bye("done").await.unwrap();
    client1.drop_abruptly();
    server.shutdown().await;
}

#[tokio::test]
async fn first_locked_rejects_second_client_with_busy_locked() {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        preemption_policy: PreemptionPolicy::FirstLocked,
        ..ReceiverConfig::default()
    })
    .await
    .unwrap();
    let addr = server.tcp_addr();

    let client1 = SenderClient::connect(
        addr,
        SenderConfig {
            client_name: "Alice MacBook".into(),
            ..SenderConfig::default()
        },
    )
    .await
    .unwrap();

    let err = SenderClient::connect(
        addr,
        SenderConfig {
            client_name: "Bob MacBook".into(),
            ..SenderConfig::default()
        },
    )
    .await;

    match err {
        Err(SessionError::Rejected {
            code,
            current_caster,
            ..
        }) => {
            assert_eq!(code, "BUSY_LOCKED");
            assert_eq!(current_caster.as_deref(), Some("Alice MacBook"));
        }
        other => panic!("expected BUSY_LOCKED rejection, got {:?}", other.err()),
    }

    client1.bye("done").await.unwrap();
    server.shutdown().await;
}

#[tokio::test]
async fn falls_back_automatically_to_tcp_channel_1_when_udp_probe_is_blocked() {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        disable_udp_probe_reply: true,
        ..ReceiverConfig::default()
    })
    .await
    .unwrap();
    let mut rx_events = server.subscribe_events();
    let addr = server.tcp_addr();

    let client = SenderClient::connect(
        addr,
        SenderConfig {
            udp_probe_timeout: Duration::from_millis(200),
            force_tcp_fallback: false,
            ..SenderConfig::default()
        },
    )
    .await
    .expect("should succeed using automatic TCP fallback");

    assert_eq!(client.transport_mode(), TransportMode::TcpFallback);

    let video_payload = vec![0xDEu8; 2500];
    let audio_payload = vec![0x42u8; 320];
    client
        .send_video_frame(7, 100, true, false, &video_payload)
        .await
        .unwrap();
    client
        .send_audio_frame(7, 100, &audio_payload)
        .await
        .unwrap();

    let mut got_transport = false;
    let mut got_video = false;
    let mut got_audio = false;
    timeout(Duration::from_secs(3), async {
        while !(got_transport && got_video && got_audio) {
            match rx_events.recv().await.unwrap() {
                ReceiverEvent::TransportSelected { transport, .. } => {
                    assert_eq!(transport, TransportMode::TcpFallback);
                    got_transport = true;
                }
                ReceiverEvent::VideoFrame(f) => {
                    assert_eq!(f.frame_id, 7);
                    assert_eq!(f.data, video_payload);
                    got_video = true;
                }
                ReceiverEvent::AudioFrame(f) => {
                    assert_eq!(f.frame_id, 7);
                    assert_eq!(f.data, audio_payload);
                    got_audio = true;
                }
                _ => {}
            }
        }
    })
    .await
    .expect("should receive TCP fallback frames");

    client.bye("done").await.unwrap();
    server.shutdown().await;
}

#[tokio::test]
async fn resumes_session_with_token_during_15s_grace_period_and_rejects_bad_token() {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        grace_period: Duration::from_secs(15),
        ..ReceiverConfig::default()
    })
    .await
    .unwrap();
    let mut rx_events = server.subscribe_events();
    let addr = server.tcp_addr();

    let client = SenderClient::connect(addr, SenderConfig::default())
        .await
        .unwrap();
    let session_id = client.welcome().session_id.clone();
    let session_token = client.welcome().session_token.clone();

    // Simulate abrupt Wi-Fi drop (no BYE)
    client.drop_abruptly();

    let grace_sec = timeout(Duration::from_secs(2), async {
        loop {
            if let ReceiverEvent::ReconnectGraceStarted {
                session_id: sid,
                grace_period_sec,
            } = rx_events.recv().await.unwrap()
            {
                assert_eq!(sid, session_id);
                return grace_period_sec;
            }
        }
    })
    .await
    .expect("server should enter 15s reconnect grace period");
    assert_eq!(grace_sec, 15);

    // Wrong token must be rejected
    let bad_resume = SenderClient::resume(
        addr,
        session_id.clone(),
        "tok_wrong_token".into(),
        false,
        Duration::from_millis(300),
    )
    .await;
    assert!(matches!(
        bad_resume,
        Err(SessionError::Rejected { ref code, .. }) if code == "INVALID_SESSION"
    ));

    // Valid token resumes seamlessly and continues streaming media
    let resumed = SenderClient::resume(
        addr,
        session_id.clone(),
        session_token,
        false,
        Duration::from_millis(300),
    )
    .await
    .expect("valid RESUME_SESSION should succeed within 15s grace");

    let post_resume_frame = vec![0x99u8; 1800];
    resumed
        .send_video_frame(50, 900, true, false, &post_resume_frame)
        .await
        .unwrap();

    let mut saw_resumed = false;
    let mut saw_frame = false;
    timeout(Duration::from_secs(3), async {
        while !(saw_resumed && saw_frame) {
            match rx_events.recv().await.unwrap() {
                ReceiverEvent::SessionResumed { session_id: sid } => {
                    assert_eq!(sid, session_id);
                    saw_resumed = true;
                }
                ReceiverEvent::VideoFrame(f) => {
                    assert_eq!(f.frame_id, 50);
                    assert_eq!(f.data, post_resume_frame);
                    saw_frame = true;
                }
                _ => {}
            }
        }
    })
    .await
    .expect("should resume session and deliver frames");

    resumed.bye("user_disconnect").await.unwrap();
    server.shutdown().await;
}

#[tokio::test]
async fn ends_session_when_reconnect_grace_period_expires() {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        grace_period: Duration::from_millis(250),
        ..ReceiverConfig::default()
    })
    .await
    .unwrap();
    let mut rx_events = server.subscribe_events();
    let addr = server.tcp_addr();

    let client = SenderClient::connect(addr, SenderConfig::default())
        .await
        .unwrap();
    let sid = client.welcome().session_id.clone();
    let tok = client.welcome().session_token.clone();

    client.drop_abruptly();

    let end_reason = timeout(Duration::from_secs(2), async {
        loop {
            if let ReceiverEvent::SessionEnded { reason, .. } = rx_events.recv().await.unwrap() {
                return reason;
            }
        }
    })
    .await
    .expect("grace timer should end session");
    assert_eq!(end_reason, "reconnect_timeout");

    // Resume after grace expiry must fail
    let expired = SenderClient::resume(addr, sid, tok, false, Duration::from_millis(200)).await;
    assert!(matches!(
        expired,
        Err(SessionError::Rejected { ref code, .. }) if code == "INVALID_SESSION"
    ));

    server.shutdown().await;
}

#[tokio::test]
async fn app_window_mode_wire_serialization_hello_and_switch_mode() {
    // Wire format: serializes to "app_window" and accepts alias "window"
    assert_eq!(
        serde_json::to_string(&CastMode::AppWindow).unwrap(),
        "\"app_window\""
    );
    assert_eq!(
        serde_json::from_str::<CastMode>("\"app_window\"").unwrap(),
        CastMode::AppWindow
    );
    assert_eq!(
        serde_json::from_str::<CastMode>("\"window\"").unwrap(),
        CastMode::AppWindow
    );

    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        ..ReceiverConfig::default()
    })
    .await
    .expect("start receiver server");
    let mut rx_events = server.subscribe_events();
    let addr = server.tcp_addr();

    let client = SenderClient::connect(
        addr,
        SenderConfig {
            desired_mode: CastMode::AppWindow,
            width: 1280,
            height: 720,
            fps: 60,
            ..SenderConfig::default()
        },
    )
    .await
    .expect("sender connect in app_window mode");

    client
        .switch_mode(CastMode::AppWindow, 1440, 900, 60)
        .await
        .expect("switch_mode to app_window");

    let switched = timeout(Duration::from_secs(2), async {
        loop {
            if let ReceiverEvent::ModeSwitched {
                mode,
                width,
                height,
                fps,
                ..
            } = rx_events.recv().await.unwrap()
            {
                return (mode, width, height, fps);
            }
        }
    })
    .await
    .expect("receiver should observe ModeSwitched(AppWindow)");
    assert_eq!(switched, (CastMode::AppWindow, 1440, 900, 60));

    client.bye("done").await.unwrap();
    server.shutdown().await;
}

#[tokio::test]
async fn tls13_tofu_fingerprint_pinning_and_persistence_across_restarts() {
    use quickscreen_core::tls::DeviceTlsIdentity;

    let tmp_dir = std::env::temp_dir().join(format!("qs-tls-test-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&tmp_dir);
    let cert_path = tmp_dir.join("receiver.crt.pem");
    let key_path = tmp_dir.join("receiver.key.pem");

    let id1 = DeviceTlsIdentity::load_or_generate(&cert_path, &key_path).expect("generate tls id");
    let id2 = DeviceTlsIdentity::load_or_generate(&cert_path, &key_path).expect("reload tls id");
    assert_eq!(id1.cert_sha256, id2.cert_sha256);
    assert_eq!(id1.cert_sha256.len(), 64);

    // Regression: same-stem paths (e.g. Android's receiver.crt + receiver.key) must use distinct temp files
    let same_stem_cert = tmp_dir.join("receiver.crt");
    let same_stem_key = tmp_dir.join("receiver.key");
    let id_same1 = DeviceTlsIdentity::load_or_generate(&same_stem_cert, &same_stem_key)
        .expect("same-stem receiver.crt + receiver.key must persist cleanly");
    let id_same2 = DeviceTlsIdentity::load_or_generate(&same_stem_cert, &same_stem_key)
        .expect("same-stem receiver.crt + receiver.key must reload cleanly");
    assert_eq!(id_same1.cert_sha256, id_same2.cert_sha256);
    assert!(same_stem_cert.exists() && same_stem_key.exists());

    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        tls_identity: Some(id2.clone()),
        ..ReceiverConfig::default()
    })
    .await
    .expect("start tls receiver");
    assert_eq!(server.cert_sha256(), id1.cert_sha256);

    // 1. First connection (TOFU, no expected hash) succeeds and learns fingerprint
    let client_tofu = SenderClient::connect(server.tcp_addr(), SenderConfig::default())
        .await
        .expect("TOFU first connect should succeed");
    assert_eq!(client_tofu.server_cert_sha256(), server.cert_sha256());
    client_tofu.bye("done").await.unwrap();

    // 2. Pinned connection with matching fingerprint succeeds
    let client_pinned = SenderClient::connect(
        server.tcp_addr(),
        SenderConfig {
            expected_server_cert_sha256: Some(server.cert_sha256().to_string()),
            ..SenderConfig::default()
        },
    )
    .await
    .expect("matching pinned fingerprint should succeed");
    client_pinned.bye("done").await.unwrap();

    // 3. Mismatched fingerprint MUST be rejected with TlsUntrusted carrying observed cert sha256
    let wrong_fp = "0".repeat(64);
    let err = SenderClient::connect(
        server.tcp_addr(),
        SenderConfig {
            expected_server_cert_sha256: Some(wrong_fp),
            ..SenderConfig::default()
        },
    )
    .await;
    match err {
        Err(SessionError::TlsUntrusted { server_cert_sha256 }) => {
            assert_eq!(server_cert_sha256, server.cert_sha256());
        }
        other => panic!("expected TlsUntrusted, got {:?}", other.err()),
    }

    server.shutdown().await;
    let _ = std::fs::remove_dir_all(&tmp_dir);
}

#[tokio::test]
async fn udp_discards_unauthenticated_and_displaced_session_packets() {
    use quickscreen_core::media::{make_probe_packet, MediaPacketizer};
    use tokio::net::UdpSocket;

    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        ..ReceiverConfig::default()
    })
    .await
    .unwrap();
    let mut rx_events = server.subscribe_events();
    let udp_addr = server.udp_addr();

    let client_a = SenderClient::connect(
        server.tcp_addr(),
        SenderConfig {
            client_name: "Alice".into(),
            ..SenderConfig::default()
        },
    )
    .await
    .unwrap();
    assert_eq!(client_a.transport_mode(), TransportMode::Udp);

    // Rogue unauthenticated socket sends legacy unauthenticated probe + forged video packet
    let rogue = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let unauth_probe = make_probe_packet(1, 0);
    rogue.send_to(&unauth_probe, udp_addr).await.unwrap();
    let mut echo_buf = [0u8; 64];
    assert!(
        timeout(Duration::from_millis(120), rogue.recv_from(&mut echo_buf))
            .await
            .is_err(),
        "unauthenticated probe must NOT be echoed"
    );

    let mut rogue_pkt = MediaPacketizer::new();
    let forged = rogue_pkt
        .packetize_video(999, 999, true, false, b"FORGED_PAYLOAD")
        .unwrap();
    for p in forged {
        rogue.send_to(&p, udp_addr).await.unwrap();
    }

    // Legitimate Alice sends frame 1 -> must be received while forged frame 999 is discarded
    client_a
        .send_video_frame(1, 10, true, false, b"ALICE_REAL_FRAME")
        .await
        .unwrap();
    let got_a = timeout(Duration::from_secs(2), async {
        loop {
            if let ReceiverEvent::VideoFrame(f) = rx_events.recv().await.unwrap() {
                return f;
            }
        }
    })
    .await
    .expect("should receive Alice's authenticated frame");
    assert_eq!(got_a.frame_id, 1);
    assert_eq!(got_a.data, b"ALICE_REAL_FRAME");

    // Client B preempts Client A; stale UDP frames from Client A must be discarded!
    let client_b = SenderClient::connect(
        server.tcp_addr(),
        SenderConfig {
            client_name: "Bob".into(),
            ..SenderConfig::default()
        },
    )
    .await
    .unwrap();
    assert_eq!(client_b.transport_mode(), TransportMode::Udp);

    // Alice tries to send stale UDP frame 2
    let _ = client_a
        .send_video_frame(2, 20, true, false, b"ALICE_STALE_FRAME")
        .await;
    // Bob sends frame 3
    client_b
        .send_video_frame(3, 30, true, false, b"BOB_ACTIVE_FRAME")
        .await
        .unwrap();

    let got_b = timeout(Duration::from_secs(2), async {
        loop {
            if let ReceiverEvent::VideoFrame(f) = rx_events.recv().await.unwrap() {
                return f;
            }
        }
    })
    .await
    .expect("should receive Bob's frame");
    assert_eq!(got_b.frame_id, 3);
    assert_eq!(got_b.data, b"BOB_ACTIVE_FRAME");

    client_b.bye("done").await.unwrap();
    client_a.drop_abruptly();
    server.shutdown().await;
}

#[tokio::test]
async fn live_policy_update_force_disconnect_and_request_keyframe_work_without_restart() {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        pin: None,
        preemption_policy: PreemptionPolicy::LastWins,
        ..ReceiverConfig::default()
    })
    .await
    .unwrap();
    let mut ctrl_events = server.subscribe_control_events();

    // Update policy live: require PIN "7351" + FirstLocked
    server
        .update_policy(Some("7351".into()), PreemptionPolicy::FirstLocked)
        .await;

    let missing_pin = SenderClient::connect(server.tcp_addr(), SenderConfig::default()).await;
    assert!(matches!(missing_pin, Err(SessionError::PinRequired { .. })));

    let client_a = SenderClient::connect(
        server.tcp_addr(),
        SenderConfig {
            client_name: "Conference Mac".into(),
            pin: Some("7351".into()),
            ..SenderConfig::default()
        },
    )
    .await
    .expect("connect with updated live PIN");
    let mut a_events = client_a.subscribe_events();
    let sid = client_a.welcome().session_id.clone();
    let tok = client_a.welcome().session_token.clone();

    // Second client must be rejected with BUSY_LOCKED due to live FirstLocked update
    let blocked = SenderClient::connect(
        server.tcp_addr(),
        SenderConfig {
            client_name: "Intruder Mac".into(),
            pin: Some("7351".into()),
            ..SenderConfig::default()
        },
    )
    .await;
    assert!(matches!(
        blocked,
        Err(SessionError::Rejected { ref code, ref current_caster, .. })
            if code == "BUSY_LOCKED" && current_caster.as_deref() == Some("Conference Mac")
    ));

    // Request keyframe -> sender receives ForceIdrRequested
    assert!(server.request_keyframe().await);
    timeout(Duration::from_secs(2), async {
        loop {
            if matches!(
                a_events.recv().await.unwrap(),
                SenderEvent::ForceIdrRequested
            ) {
                break;
            }
        }
    })
    .await
    .expect("sender should receive ForceIdrRequested");

    // Force disconnect -> sender receives TerminatedByHost, receiver emits SessionEnded, grace token cleared
    assert!(server.force_disconnect("admin_disconnect").await);

    timeout(Duration::from_secs(2), async {
        loop {
            if let SenderEvent::TerminatedByHost { reason } = a_events.recv().await.unwrap() {
                assert_eq!(reason, "admin_disconnect");
                break;
            }
        }
    })
    .await
    .expect("sender should receive TerminatedByHost after force_disconnect");

    // Must NOT subsequently emit Disconnected after TerminatedByHost
    assert!(
        timeout(Duration::from_millis(150), a_events.recv())
            .await
            .is_err(),
        "sender must not emit Disconnected after TerminatedByHost"
    );

    timeout(Duration::from_secs(2), async {
        loop {
            if let ReceiverEvent::SessionEnded { session_id, reason } =
                ctrl_events.recv().await.unwrap()
            {
                assert_eq!(session_id, sid);
                assert_eq!(reason, "admin_disconnect");
                break;
            }
        }
    })
    .await
    .expect("receiver should emit SessionEnded on force_disconnect");

    // Old session token MUST NOT resume after force_disconnect
    let resume_res = SenderClient::resume(
        server.tcp_addr(),
        sid,
        tok,
        false,
        Duration::from_millis(200),
    )
    .await;
    assert!(matches!(
        resume_res,
        Err(SessionError::Rejected { ref code, .. }) if code == "INVALID_SESSION"
    ));

    client_a.drop_abruptly();
    server.shutdown().await;
}

#[tokio::test]
async fn external_busy_rejects_before_welcome_under_first_locked_and_allows_clear_or_last_wins() {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        pin: None,
        preemption_policy: PreemptionPolicy::FirstLocked,
        ..ReceiverConfig::default()
    })
    .await
    .unwrap();
    let mut ctrl_events = server.subscribe_control_events();
    let addr = server.tcp_addr();

    // Mark external caster active (e.g. AirPlay)
    server.set_external_busy(Some("Alice".into())).await;

    // Incoming Direct sender must be rejected BEFORE WELCOME with BUSY_LOCKED and NO SessionConnected
    let err = SenderClient::connect(
        addr,
        SenderConfig {
            client_name: "Bob MacBook".into(),
            ..SenderConfig::default()
        },
    )
    .await;
    match err {
        Err(SessionError::Rejected {
            code,
            current_caster,
            server_cert_sha256,
            ..
        }) => {
            assert_eq!(code, "BUSY_LOCKED");
            assert_eq!(current_caster.as_deref(), Some("Alice"));
            assert_eq!(server_cert_sha256, server.cert_sha256());
        }
        other => panic!("expected BUSY_LOCKED rejection, got {:?}", other.err()),
    }
    assert!(
        timeout(Duration::from_millis(150), ctrl_events.recv())
            .await
            .is_err(),
        "rejected connection must NOT emit SessionConnected"
    );

    // Also verify with PIN enabled under FirstLocked: still rejects BUSY_LOCKED before WELCOME
    server
        .update_policy(Some("4829".into()), PreemptionPolicy::FirstLocked)
        .await;
    let err_with_pin = SenderClient::connect(
        addr,
        SenderConfig {
            client_name: "Bob MacBook".into(),
            pin: Some("4829".into()),
            ..SenderConfig::default()
        },
    )
    .await;
    assert!(matches!(
        err_with_pin,
        Err(SessionError::Rejected {
            ref code,
            ref current_caster,
            ..
        }) if code == "BUSY_LOCKED" && current_caster.as_deref() == Some("Alice")
    ));
    server
        .update_policy(None, PreemptionPolicy::FirstLocked)
        .await;

    // Clearing external busy allows Direct connect
    server.set_external_busy(None).await;
    let client_ok = SenderClient::connect(
        addr,
        SenderConfig {
            client_name: "Bob MacBook".into(),
            ..SenderConfig::default()
        },
    )
    .await
    .expect("clearing external busy should allow connect");
    let connected = timeout(Duration::from_secs(2), async {
        loop {
            if let ReceiverEvent::SessionConnected { client_name, .. } =
                ctrl_events.recv().await.unwrap()
            {
                return client_name;
            }
        }
    })
    .await
    .expect("receiver should emit SessionConnected after clear");
    assert_eq!(connected, "Bob MacBook");
    client_ok.bye("done").await.unwrap();
    let _ = timeout(Duration::from_secs(2), async {
        loop {
            if matches!(
                ctrl_events.recv().await.unwrap(),
                ReceiverEvent::SessionEnded { .. }
            ) {
                break;
            }
        }
    })
    .await;

    // Under LastWins, external busy still admits incoming Direct sender
    server.update_policy(None, PreemptionPolicy::LastWins).await;
    server.set_external_busy(Some("Alice".into())).await;
    let client_lw = SenderClient::connect(
        addr,
        SenderConfig {
            client_name: "Charlie MacBook".into(),
            ..SenderConfig::default()
        },
    )
    .await
    .expect("LastWins must still admit incoming Direct sender when external busy is set");
    client_lw.bye("done").await.unwrap();

    server.shutdown().await;
}

#[tokio::test]
async fn force_disconnect_emits_terminated_by_host_and_abrupt_eof_emits_disconnected() {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        ..ReceiverConfig::default()
    })
    .await
    .unwrap();
    let addr = server.tcp_addr();

    // 1. Host force_disconnect("force_disconnect") -> TerminatedByHost, NO subsequent Disconnected
    let client_a = SenderClient::connect(addr, SenderConfig::default())
        .await
        .unwrap();
    let mut a_events = client_a.subscribe_events();

    assert!(server.force_disconnect("force_disconnect").await);
    let reason = timeout(Duration::from_secs(2), async {
        match a_events.recv().await.unwrap() {
            SenderEvent::TerminatedByHost { reason } => reason,
            other => panic!("expected TerminatedByHost, got {other:?}"),
        }
    })
    .await
    .expect("sender should receive TerminatedByHost");
    assert_eq!(reason, "force_disconnect");

    assert!(
        timeout(Duration::from_millis(180), a_events.recv())
            .await
            .is_err(),
        "must NOT emit Disconnected after TerminatedByHost"
    );
    client_a.drop_abruptly();

    // 2. Unexpected TCP EOF (server shutdown drops socket without BYE) -> Disconnected
    let client_b = SenderClient::connect(addr, SenderConfig::default())
        .await
        .unwrap();
    let mut b_events = client_b.subscribe_events();

    server.shutdown().await;
    let ev = timeout(Duration::from_secs(2), b_events.recv())
        .await
        .expect("sender should receive event on abrupt TCP EOF")
        .unwrap();
    assert_eq!(ev, SenderEvent::Disconnected);
    client_b.drop_abruptly();
}

#[tokio::test]
async fn preempt_active_sends_preempted_to_sender_and_session_ended_to_receiver() {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        ..ReceiverConfig::default()
    })
    .await
    .unwrap();
    let mut ctrl_events = server.subscribe_control_events();
    let addr = server.tcp_addr();

    assert!(
        !server.preempt_active("Nobody").await,
        "preempt_active should return false when no active session exists"
    );

    let client = SenderClient::connect(addr, SenderConfig::default())
        .await
        .unwrap();
    let mut sender_events = client.subscribe_events();
    let sid = client.welcome().session_id.clone();
    let tok = client.welcome().session_token.clone();

    assert!(server.preempt_active("Alice's iPhone").await);

    let by = timeout(Duration::from_secs(2), async {
        match sender_events.recv().await.unwrap() {
            SenderEvent::Preempted { by_client_name } => by_client_name,
            other => panic!("expected Preempted, got {other:?}"),
        }
    })
    .await
    .expect("sender should receive Preempted");
    assert_eq!(by, "Alice's iPhone");

    assert!(
        timeout(Duration::from_millis(180), sender_events.recv())
            .await
            .is_err(),
        "must NOT emit Disconnected after Preempted"
    );

    let ended = timeout(Duration::from_secs(2), async {
        loop {
            if let ReceiverEvent::SessionEnded { session_id, reason } =
                ctrl_events.recv().await.unwrap()
            {
                return (session_id, reason);
            }
        }
    })
    .await
    .expect("receiver should emit SessionEnded");
    assert_eq!(ended.0, sid);
    assert_eq!(ended.1, "preempted_by_airplay");

    // Preempted session token must not be resumable
    let resume_res = SenderClient::resume(addr, sid, tok, false, Duration::from_millis(200)).await;
    assert!(matches!(
        resume_res,
        Err(SessionError::Rejected { ref code, .. }) if code == "INVALID_SESSION"
    ));

    client.drop_abruptly();
    server.shutdown().await;
}

#[tokio::test]
async fn dynamic_supported_codecs_negotiation_and_fallback_respect_live_policy() {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        udp_bind: SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), 0),
        supported_codecs: vec![], // empty config falls back to ["h265", "h264"]
        ..ReceiverConfig::default()
    })
    .await
    .unwrap();
    let mut ctrl_events = server.subscribe_control_events();
    let addr = server.tcp_addr();

    // Default seeded codecs negotiate h265 when client offers ["h265", "h264"]
    let default_client = SenderClient::connect(
        addr,
        SenderConfig {
            supported_codecs: vec!["h265".into(), "h264".into()],
            force_tcp_fallback: true,
            ..SenderConfig::default()
        },
    )
    .await
    .unwrap();
    assert_eq!(default_client.welcome().selected_codec, "h265");
    default_client.bye("done").await.unwrap();

    // Update receiver dynamically to AVC-only (with whitespace/case/dupes)
    server
        .set_supported_codecs(vec![" H264 ".into(), "".into(), "h264".into()])
        .await;
    // Empty/blank update must NOT overwrite existing ["h264"]
    server.set_supported_codecs(vec![]).await;
    server.set_supported_codecs(vec!["   ".into()]).await;

    // 1. Client offering ["h265", "h264"] negotiates "h264"
    let client_both = SenderClient::connect(
        addr,
        SenderConfig {
            client_name: "Mac Dual Offer".into(),
            supported_codecs: vec!["h265".into(), "h264".into()],
            force_tcp_fallback: true,
            ..SenderConfig::default()
        },
    )
    .await
    .unwrap();
    assert_eq!(client_both.welcome().selected_codec, "h264");

    let ev_codec = timeout(Duration::from_secs(2), async {
        loop {
            if let ReceiverEvent::SessionConnected {
                client_name,
                selected_codec,
                ..
            } = ctrl_events.recv().await.unwrap()
            {
                if client_name == "Mac Dual Offer" {
                    return selected_codec;
                }
            }
        }
    })
    .await
    .expect("should observe SessionConnected for Mac Dual Offer");
    assert_eq!(ev_codec, "h264");
    client_both.bye("done").await.unwrap();

    // 2. Client offering ["h265"] only falls back to receiver's ["h264"], NEVER "h265"
    let client_hevc_only = SenderClient::connect(
        addr,
        SenderConfig {
            client_name: "Mac HEVC Only".into(),
            supported_codecs: vec!["h265".into()],
            force_tcp_fallback: true,
            ..SenderConfig::default()
        },
    )
    .await
    .unwrap();
    assert_eq!(client_hevc_only.welcome().selected_codec, "h264");
    client_hevc_only.bye("done").await.unwrap();

    // 3. Case-insensitive matching normalizes to lowercase
    let client_upper = SenderClient::connect(
        addr,
        SenderConfig {
            client_name: "Mac Uppercase".into(),
            supported_codecs: vec!["H265".into(), " H264 ".into()],
            force_tcp_fallback: true,
            ..SenderConfig::default()
        },
    )
    .await
    .unwrap();
    assert_eq!(client_upper.welcome().selected_codec, "h264");
    client_upper.bye("done").await.unwrap();

    // 4. Switching to HEVC-only negotiates "h265" even when client offers only ["h264"]
    server.set_supported_codecs(vec!["H265".into()]).await;
    let client_avc_only = SenderClient::connect(
        addr,
        SenderConfig {
            client_name: "Mac AVC Only".into(),
            supported_codecs: vec!["h264".into()],
            force_tcp_fallback: true,
            ..SenderConfig::default()
        },
    )
    .await
    .unwrap();
    assert_eq!(client_avc_only.welcome().selected_codec, "h265");
    client_avc_only.bye("done").await.unwrap();

    // 5. Updating policy (PIN/preemption) preserves supported_codecs
    server
        .set_supported_codecs(vec!["h264".into()])
        .await;
    server
        .update_policy(None, PreemptionPolicy::LastWins)
        .await;
    let client_after_policy = SenderClient::connect(
        addr,
        SenderConfig {
            supported_codecs: vec!["h265".into(), "h264".into()],
            force_tcp_fallback: true,
            ..SenderConfig::default()
        },
    )
    .await
    .unwrap();
    assert_eq!(client_after_policy.welcome().selected_codec, "h264");
    client_after_policy.bye("done").await.unwrap();

    server.shutdown().await;
}
