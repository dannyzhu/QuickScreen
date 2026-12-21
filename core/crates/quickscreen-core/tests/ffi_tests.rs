use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::thread;
use std::time::Instant;

use quickscreen_core::ffi::{
    qs_assembler_free, qs_assembler_new, qs_assembler_push_packet, qs_bytes_free,
    qs_compute_pin_hmac, qs_packet_batch_free, qs_packetizer_free, qs_packetizer_get_retransmit,
    qs_packetizer_new, qs_packetizer_packetize_video, qs_parse_connect_target,
    qs_quick_code_decode, qs_quick_code_encode, qs_receiver_force_disconnect,
    qs_receiver_get_cert_sha256, qs_receiver_get_stats_json, qs_receiver_poll_audio_frame,
    qs_receiver_poll_event, qs_receiver_poll_video_frame, qs_receiver_preempt_active,
    qs_receiver_request_keyframe, qs_receiver_set_external_busy, qs_receiver_set_supported_codecs,
    qs_receiver_start, qs_receiver_stop, qs_receiver_update_policy, qs_sender_connect,
    qs_sender_connect_ex, qs_sender_disconnect, qs_sender_drop_abruptly,
    qs_sender_get_session_credentials, qs_sender_ping, qs_sender_poll_event, qs_sender_resume,
    qs_sender_send_audio, qs_sender_send_video, qs_sender_send_video_with_encoder,
    qs_sender_set_audio, qs_sender_set_video_profile, qs_sender_switch_mode, qs_verify_pin_hmac, QsAssembleResult, QsByteBuffer,
    QsConnectResult, QsMediaFrame, QsPacketBatch, QsSenderConnectParams, QS_ERR_BUSY_LOCKED,
    QS_ERR_CHECKSUM_MISMATCH, QS_ERR_CLOSED, QS_ERR_INVALID_INPUT, QS_ERR_INVALID_PIN,
    QS_ERR_NULL_ARG, QS_ERR_PIN_REQUIRED, QS_ERR_TLS_UNTRUSTED, QS_OK, QS_PREEMPT_FIRST_LOCKED,
    QS_PREEMPT_LAST_WINS, QS_TRANSPORT_UDP,
};

#[test]
fn ffi_quick_code_encode_decode_and_parse_target() {
    let ip = CString::new("192.168.1.88").unwrap();
    let mut code_buf = [0 as c_char; 16];
    let rc =
        unsafe { qs_quick_code_encode(ip.as_ptr(), 9870, code_buf.as_mut_ptr(), code_buf.len()) };
    assert_eq!(rc, QS_OK);
    let code = unsafe { CStr::from_ptr(code_buf.as_ptr()) }
        .to_str()
        .unwrap();
    assert_eq!(code, "000-5CC");

    let mut out_ip = [0 as c_char; 32];
    let mut out_port: u16 = 0;
    let rc = unsafe {
        qs_quick_code_decode(
            code_buf.as_ptr(),
            out_ip.as_mut_ptr(),
            out_ip.len(),
            &mut out_port,
        )
    };
    assert_eq!(rc, QS_OK);
    assert_eq!(
        unsafe { CStr::from_ptr(out_ip.as_ptr()) }.to_str().unwrap(),
        "192.168.1.88"
    );
    assert_eq!(out_port, 9870);

    let bad_code = CString::new("000-5CD").unwrap();
    let bad_rc = unsafe {
        qs_quick_code_decode(
            bad_code.as_ptr(),
            out_ip.as_mut_ptr(),
            out_ip.len(),
            &mut out_port,
        )
    };
    assert_eq!(bad_rc, QS_ERR_CHECKSUM_MISMATCH);

    let direct = CString::new("10.20.3.45:9890").unwrap();
    let rc_direct = unsafe {
        qs_parse_connect_target(
            direct.as_ptr(),
            out_ip.as_mut_ptr(),
            out_ip.len(),
            &mut out_port,
        )
    };
    assert_eq!(rc_direct, QS_OK);
    assert_eq!(
        unsafe { CStr::from_ptr(out_ip.as_ptr()) }.to_str().unwrap(),
        "10.20.3.45"
    );
    assert_eq!(out_port, 9890);
}

#[test]
fn ffi_pin_hmac_matches_known_vector_and_verifies() {
    let nonce = CString::new("qs-nonce-2026").unwrap();
    let pin = CString::new("4829").unwrap();
    let wrong_pin = CString::new("1111").unwrap();
    let mut hex_buf = [0 as c_char; 128];

    let rc = unsafe {
        qs_compute_pin_hmac(
            nonce.as_ptr(),
            pin.as_ptr(),
            hex_buf.as_mut_ptr(),
            hex_buf.len(),
        )
    };
    assert_eq!(rc, QS_OK);
    let mac = unsafe { CStr::from_ptr(hex_buf.as_ptr()) }
        .to_str()
        .unwrap();
    assert_eq!(
        mac,
        "ac2a814217aedbc9d39688047c1ae8fe80e4264ec0071518824437b046decd53"
    );

    assert_eq!(
        unsafe { qs_verify_pin_hmac(nonce.as_ptr(), pin.as_ptr(), hex_buf.as_ptr()) },
        1
    );
    assert_eq!(
        unsafe { qs_verify_pin_hmac(nonce.as_ptr(), wrong_pin.as_ptr(), hex_buf.as_ptr()) },
        0
    );
}

#[test]
fn ffi_media_packetizer_retransmit_and_out_of_order_assembler() {
    let packetizer = qs_packetizer_new();
    let assembler = qs_assembler_new();
    assert!(!packetizer.is_null());
    assert!(!assembler.is_null());

    let payload: Vec<u8> = (0..2600).map(|i| (i % 251) as u8).collect();
    let mut batch = QsPacketBatch {
        packets: std::ptr::null_mut(),
        count: 0,
    };

    let rc = unsafe {
        qs_packetizer_packetize_video(
            packetizer,
            9,
            333,
            1,
            1,
            payload.as_ptr(),
            payload.len(),
            &mut batch,
        )
    };
    assert_eq!(rc, QS_OK);
    assert_eq!(batch.count, 3);

    let pkts = unsafe { std::slice::from_raw_parts(batch.packets, batch.count) };

    // Push packet 0, then packet 2 (expect NACK for seq 1)
    let mut res = QsAssembleResult::default();
    assert_eq!(
        unsafe { qs_assembler_push_packet(assembler, pkts[0].data, pkts[0].len, &mut res) },
        QS_OK
    );
    assert_eq!(res.has_frame, 0);

    assert_eq!(
        unsafe { qs_assembler_push_packet(assembler, pkts[2].data, pkts[2].len, &mut res) },
        QS_OK
    );
    assert_eq!(res.has_frame, 0);
    assert_eq!(res.nack_count, 1);
    assert_eq!(res.nack_seqs[0], 1);

    // Fetch seq 1 from packetizer retransmit cache and push to assembler
    let mut retx = QsByteBuffer {
        data: std::ptr::null_mut(),
        len: 0,
    };
    assert_eq!(
        unsafe { qs_packetizer_get_retransmit(packetizer, 1, &mut retx) },
        QS_OK
    );
    assert_eq!(
        unsafe { qs_assembler_push_packet(assembler, retx.data, retx.len, &mut res) },
        QS_OK
    );
    assert_eq!(res.has_frame, 1);
    assert_eq!(res.frame.frame_id, 9);
    assert_eq!(res.frame.pts_ms, 333);
    assert_eq!(res.frame.is_keyframe, 1);
    assert_eq!(res.frame.is_codec_config, 1);
    let assembled = unsafe { std::slice::from_raw_parts(res.frame.data, res.frame.data_len) };
    assert_eq!(assembled, payload.as_slice());

    unsafe {
        qs_bytes_free(res.frame.data, res.frame.data_len);
        qs_bytes_free(retx.data, retx.len);
        qs_packet_batch_free(batch);
        qs_assembler_free(assembler);
        qs_packetizer_free(packetizer);
    }
}

#[test]
fn ffi_loopback_receiver_and_sender_stream_ping_and_resume() {
    let bind_ip = CString::new("127.0.0.1").unwrap();
    let pin = CString::new("4829").unwrap();
    let mut tcp_port: u16 = 0;
    let mut udp_port: u16 = 0;

    let receiver = unsafe {
        qs_receiver_start(
            bind_ip.as_ptr(),
            0,
            0,
            pin.as_ptr(),
            QS_PREEMPT_LAST_WINS,
            &mut tcp_port,
            &mut udp_port,
        )
    };
    assert!(!receiver.is_null());
    assert!(tcp_port > 0);
    assert!(udp_port > 0);

    let client_name = CString::new("FFI Swift Client").unwrap();
    let mut transport: u32 = 0;
    let sender = unsafe {
        qs_sender_connect(
            bind_ip.as_ptr(),
            tcp_port,
            client_name.as_ptr(),
            pin.as_ptr(),
            0,
            &mut transport,
        )
    };
    assert!(!sender.is_null());
    assert_eq!(transport, QS_TRANSPORT_UDP);

    // Send video + audio
    let video_data = vec![0xABu8; 2500];
    let audio_data = vec![0xCDu8; 400];
    assert_eq!(
        unsafe { qs_sender_send_video(sender, 1, 10, 1, 1, video_data.as_ptr(), video_data.len()) },
        QS_OK
    );
    assert_eq!(
        unsafe { qs_sender_send_audio(sender, 1, 10, audio_data.as_ptr(), audio_data.len()) },
        QS_OK
    );

    let mut vframe = QsMediaFrame::default();
    assert_eq!(
        unsafe { qs_receiver_poll_video_frame(receiver, 2000, &mut vframe) },
        1
    );
    assert_eq!(vframe.frame_id, 1);
    assert_eq!(
        unsafe { std::slice::from_raw_parts(vframe.data, vframe.data_len) },
        video_data.as_slice()
    );
    unsafe { qs_bytes_free(vframe.data, vframe.data_len) };

    let mut aframe = QsMediaFrame::default();
    assert_eq!(
        unsafe { qs_receiver_poll_audio_frame(receiver, 2000, &mut aframe) },
        1
    );
    assert_eq!(aframe.frame_id, 1);
    assert_eq!(
        unsafe { std::slice::from_raw_parts(aframe.data, aframe.data_len) },
        audio_data.as_slice()
    );
    unsafe { qs_bytes_free(aframe.data, aframe.data_len) };

    // Control commands + ping
    let mode = CString::new("mirror").unwrap();
    assert_eq!(
        unsafe { qs_sender_switch_mode(sender, mode.as_ptr(), 1920, 1080, 60) },
        QS_OK
    );
    let app_window_mode = CString::new("app_window").unwrap();
    assert_eq!(
        unsafe { qs_sender_switch_mode(sender, app_window_mode.as_ptr(), 1440, 900, 60) },
        QS_OK
    );
    let window_alias_mode = CString::new("window").unwrap();
    assert_eq!(
        unsafe { qs_sender_switch_mode(sender, window_alias_mode.as_ptr(), 1280, 720, 60) },
        QS_OK
    );
    // Leave PCM pending and make sure disabling the route flushes it.
    assert_eq!(unsafe { qs_sender_send_audio(sender, 2, 20, audio_data.as_ptr(), audio_data.len()) }, QS_OK);
    std::thread::sleep(std::time::Duration::from_millis(30));
    assert_eq!(unsafe { qs_sender_set_audio(sender, 0) }, QS_OK);
    let mut rtt_us: u64 = 0;
    assert_eq!(unsafe { qs_sender_ping(sender, &mut rtt_us) }, QS_OK);
    assert!(rtt_us < 1_000_000);

    std::thread::sleep(std::time::Duration::from_millis(30));
    let mut stale = QsMediaFrame::default();
    let poll = unsafe { qs_receiver_poll_audio_frame(receiver, 0, &mut stale) };
    if poll == 1 { unsafe { qs_bytes_free(stale.data, stale.data_len) } }
    assert_eq!(poll, 0, "PCM remained queued after disabling audio");

    // Capture credentials, simulate drop, resume over FFI
    let mut sid_buf = [0 as c_char; 64];
    let mut tok_buf = [0 as c_char; 128];
    assert_eq!(
        unsafe {
            qs_sender_get_session_credentials(
                sender,
                sid_buf.as_mut_ptr(),
                sid_buf.len(),
                tok_buf.as_mut_ptr(),
                tok_buf.len(),
            )
        },
        QS_OK
    );
    unsafe { qs_sender_drop_abruptly(sender) };

    let mut resumed_transport: u32 = 0;
    let resumed = unsafe {
        qs_sender_resume(
            bind_ip.as_ptr(),
            tcp_port,
            sid_buf.as_ptr(),
            tok_buf.as_ptr(),
            1, // test TCP fallback on resume too
            &mut resumed_transport,
        )
    };
    assert!(!resumed.is_null());

    let quality = CString::new("original").unwrap();
    let mode = CString::new("vbr").unwrap();
    assert_eq!(
        unsafe { qs_sender_set_video_profile(resumed, std::ptr::null(), mode.as_ptr(), 0, 0) },
        QS_ERR_NULL_ARG
    );
    assert_eq!(
        unsafe { qs_sender_set_video_profile(resumed, quality.as_ptr(), mode.as_ptr(), 54000, 60) },
        QS_OK
    );
    // Drain the reliable control channel even if the next frame uses UDP.
    assert_eq!(unsafe { qs_sender_ping(resumed, &mut rtt_us) }, QS_OK);

    let video2 = vec![0x77u8; 1500];
    assert_eq!(
        unsafe {
            qs_sender_send_video_with_encoder(
                resumed,
                2,
                26,
                1,
                0,
                2,
                video2.as_ptr(),
                video2.len(),
            )
        },
        QS_OK
    );
    let mut vframe2 = QsMediaFrame::default();
    assert_eq!(
        unsafe { qs_receiver_poll_video_frame(receiver, 2000, &mut vframe2) },
        1
    );
    assert_eq!(vframe2.frame_id, 2);
    let mut stats = [0 as c_char; 4096];
    assert_eq!(
        unsafe { qs_receiver_get_stats_json(receiver, stats.as_mut_ptr(), stats.len()) },
        1
    );
    let json = unsafe { CStr::from_ptr(stats.as_ptr()) }.to_bytes();
    let stats: serde_json::Value = serde_json::from_slice(json).unwrap();
    assert_eq!(stats["encoder"], "software");
    assert_eq!(stats["video_quality"], "original");
    assert_eq!(stats["video_bitrate_mode"], "vbr");
    assert_eq!(stats["video_target_kbps"], 54000);
    assert_eq!(stats["video_fps"], 60);
    for key in ["video_sender", "video_receiver"] {
        let address: std::net::SocketAddr = stats[key].as_str().unwrap().parse().unwrap();
        assert!(address.ip().is_loopback() && address.port() > 0);
    }
    assert_eq!(
        unsafe { std::slice::from_raw_parts(vframe2.data, vframe2.data_len) },
        video2.as_slice()
    );
    unsafe { qs_bytes_free(vframe2.data, vframe2.data_len) };

    unsafe {
        qs_sender_disconnect(resumed);
        qs_receiver_stop(receiver);
    }
}

fn cbuf_to_string(buf: &[c_char]) -> String {
    unsafe { CStr::from_ptr(buf.as_ptr()) }
        .to_string_lossy()
        .into_owned()
}

fn poll_json_until<F>(mut poll_fn: F, expected_type: &str) -> serde_json::Value
where
    F: FnMut(&mut [c_char]) -> i32,
{
    let mut buf = [0 as c_char; 2048];
    for _ in 0..16 {
        let rc = poll_fn(&mut buf);
        assert_eq!(
            rc, 1,
            "expected event of type {expected_type}, poll returned {rc}"
        );
        let s = cbuf_to_string(&buf);
        let val: serde_json::Value = serde_json::from_str(&s).expect("valid json event");
        if val.get("type").and_then(|v| v.as_str()) == Some(expected_type) {
            return val;
        }
    }
    panic!("did not observe event type {expected_type}");
}

#[test]
fn ffi_connect_ex_receiver_events_live_policy_keyframe_force_disconnect_and_preempt() {
    let bind_ip = CString::new("127.0.0.1").unwrap();
    let mut tcp_port: u16 = 0;
    let mut udp_port: u16 = 0;

    let receiver = unsafe {
        qs_receiver_start(
            bind_ip.as_ptr(),
            0,
            0,
            std::ptr::null(),
            QS_PREEMPT_LAST_WINS,
            &mut tcp_port,
            &mut udp_port,
        )
    };
    assert!(!receiver.is_null());

    // Read TLS cert SHA-256 fingerprint
    let mut cert_buf = [0 as c_char; 80];
    assert_eq!(
        unsafe { qs_receiver_get_cert_sha256(receiver, cert_buf.as_mut_ptr(), cert_buf.len()) },
        QS_OK
    );
    let cert_sha = cbuf_to_string(&cert_buf);
    assert_eq!(cert_sha.len(), 64);

    // Connect via qs_sender_connect_ex with custom mode, H.264 only, audio disabled
    let client_id = CString::new("mac-ex-01").unwrap();
    let client_name = CString::new("Danny Studio").unwrap();
    let mode_mirror = CString::new("mirror").unwrap();
    let codecs_h264 = CString::new("h264").unwrap();
    let cert_c = CString::new(cert_sha.clone()).unwrap();

    let params = QsSenderConnectParams {
        host_ip: bind_ip.as_ptr(),
        tcp_port,
        client_id: client_id.as_ptr(),
        client_name: client_name.as_ptr(),
        desired_mode: mode_mirror.as_ptr(),
        width: 2560,
        height: 1440,
        fps: 60,
        audio_enabled: 0,
        force_tcp_fallback: 0,
        supported_codecs_csv: codecs_h264.as_ptr(),
        pin_or_null: std::ptr::null(),
        expected_cert_sha256_or_null: cert_c.as_ptr(),
        connect_timeout_ms: 3000,
        ..QsSenderConnectParams::default()
    };
    let mut conn_res = QsConnectResult::default();
    let sender = unsafe { qs_sender_connect_ex(&params, &mut conn_res) };
    assert!(!sender.is_null());
    assert_eq!(conn_res.status, QS_OK);
    assert_eq!(conn_res.transport_mode, QS_TRANSPORT_UDP);
    assert_eq!(conn_res.udp_media_port, udp_port);
    assert_eq!(conn_res.grace_period_sec, 15);
    assert_eq!(cbuf_to_string(&conn_res.selected_codec), "h264");
    assert_eq!(cbuf_to_string(&conn_res.server_cert_sha256), cert_sha);
    let sid = cbuf_to_string(&conn_res.session_id);
    assert!(!sid.is_empty());

    // Receiver polls session_started with full negotiated params
    let started = poll_json_until(
        |buf| unsafe { qs_receiver_poll_event(receiver, 2000, buf.as_mut_ptr(), buf.len()) },
        "session_started",
    );
    assert_eq!(started["session_id"], sid);
    assert_eq!(started["client_name"], "Danny Studio");
    assert_eq!(started["selected_codec"], "h264");
    assert_eq!(started["mode"], "mirror");
    assert_eq!(started["width"], 2560);
    assert_eq!(started["height"], 1440);
    assert_eq!(started["fps"], 60);
    assert_eq!(started["audio_enabled"], false);

    // Receiver requests keyframe -> sender polls force_idr
    assert_eq!(unsafe { qs_receiver_request_keyframe(receiver) }, QS_OK);
    let idr = poll_json_until(
        |buf| unsafe { qs_sender_poll_event(sender, 2000, buf.as_mut_ptr(), buf.len()) },
        "force_idr",
    );
    assert_eq!(idr["type"], "force_idr");

    // Sender switches mode & enables audio -> receiver polls both with session_id
    let extend_c = CString::new("extend").unwrap();
    assert_eq!(
        unsafe { qs_sender_switch_mode(sender, extend_c.as_ptr(), 1920, 1080, 60) },
        QS_OK
    );
    assert_eq!(unsafe { qs_sender_set_audio(sender, 1) }, QS_OK);

    let switched = poll_json_until(
        |buf| unsafe { qs_receiver_poll_event(receiver, 2000, buf.as_mut_ptr(), buf.len()) },
        "mode_switched",
    );
    assert_eq!(switched["session_id"], sid);
    assert_eq!(switched["mode"], "extend");
    assert_eq!(switched["width"], 1920);

    let audio_ev = poll_json_until(
        |buf| unsafe { qs_receiver_poll_event(receiver, 2000, buf.as_mut_ptr(), buf.len()) },
        "audio_changed",
    );
    assert_eq!(audio_ev["session_id"], sid);
    assert_eq!(audio_ev["enabled"], true);

    // Force disconnect -> sender polls terminated_by_host (NOT connection_lost), receiver polls session_ended
    assert_eq!(unsafe { qs_receiver_force_disconnect(receiver) }, QS_OK);
    let terminated = poll_json_until(
        |buf| unsafe { qs_sender_poll_event(sender, 2000, buf.as_mut_ptr(), buf.len()) },
        "terminated_by_host",
    );
    assert_eq!(terminated["type"], "terminated_by_host");
    assert_eq!(terminated["reason"], "admin_disconnect");
    let mut extra_buf = [0 as c_char; 512];
    assert_eq!(
        unsafe { qs_sender_poll_event(sender, 150, extra_buf.as_mut_ptr(), extra_buf.len()) },
        0,
        "must not emit connection_lost after terminated_by_host"
    );

    let ended = poll_json_until(
        |buf| unsafe { qs_receiver_poll_event(receiver, 2000, buf.as_mut_ptr(), buf.len()) },
        "session_ended",
    );
    assert_eq!(ended["session_id"], sid);
    assert_eq!(ended["reason"], "admin_disconnect");
    unsafe { qs_sender_disconnect(sender) };

    // Live policy update: PIN "8421" + FirstLocked
    let pin_8421 = CString::new("8421").unwrap();
    assert_eq!(
        unsafe { qs_receiver_update_policy(receiver, pin_8421.as_ptr(), QS_PREEMPT_FIRST_LOCKED) },
        QS_OK
    );

    // Missing PIN -> QS_ERR_PIN_REQUIRED + non-empty challenge_nonce + server_cert_sha256
    let mut res_no_pin = QsConnectResult::default();
    let h_no_pin = unsafe { qs_sender_connect_ex(&params, &mut res_no_pin) };
    assert!(h_no_pin.is_null());
    assert_eq!(res_no_pin.status, QS_ERR_PIN_REQUIRED);
    assert!(!cbuf_to_string(&res_no_pin.challenge_nonce).is_empty());
    assert_eq!(cbuf_to_string(&res_no_pin.server_cert_sha256), cert_sha);

    // Wrong PIN -> QS_ERR_INVALID_PIN + server_cert_sha256
    let wrong_pin = CString::new("0000").unwrap();
    let params_bad_pin = QsSenderConnectParams {
        pin_or_null: wrong_pin.as_ptr(),
        ..params
    };
    let mut res_bad_pin = QsConnectResult::default();
    let h_bad_pin = unsafe { qs_sender_connect_ex(&params_bad_pin, &mut res_bad_pin) };
    assert!(h_bad_pin.is_null());
    assert_eq!(res_bad_pin.status, QS_ERR_INVALID_PIN);
    assert_eq!(cbuf_to_string(&res_bad_pin.server_cert_sha256), cert_sha);

    // Wrong TOFU cert -> QS_ERR_TLS_UNTRUSTED carrying real server_cert_sha256
    let wrong_cert = CString::new("f".repeat(64)).unwrap();
    let params_bad_cert = QsSenderConnectParams {
        pin_or_null: pin_8421.as_ptr(),
        expected_cert_sha256_or_null: wrong_cert.as_ptr(),
        ..params
    };
    let mut res_bad_cert = QsConnectResult::default();
    let h_bad_cert = unsafe { qs_sender_connect_ex(&params_bad_cert, &mut res_bad_cert) };
    assert!(h_bad_cert.is_null());
    assert_eq!(res_bad_cert.status, QS_ERR_TLS_UNTRUSTED);
    assert_eq!(cbuf_to_string(&res_bad_cert.server_cert_sha256), cert_sha);

    // Client A connects with valid PIN; Client B gets QS_ERR_BUSY_LOCKED with current_caster
    let alice_name = CString::new("Alice Lock").unwrap();
    let params_alice = QsSenderConnectParams {
        client_name: alice_name.as_ptr(),
        pin_or_null: pin_8421.as_ptr(),
        ..params
    };
    let mut res_alice = QsConnectResult::default();
    let sender_a = unsafe { qs_sender_connect_ex(&params_alice, &mut res_alice) };
    assert!(!sender_a.is_null());
    assert_eq!(res_alice.status, QS_OK);

    let bob_name = CString::new("Bob Blocked").unwrap();
    let params_bob = QsSenderConnectParams {
        client_name: bob_name.as_ptr(),
        pin_or_null: pin_8421.as_ptr(),
        ..params
    };
    let mut res_bob = QsConnectResult::default();
    let sender_b = unsafe { qs_sender_connect_ex(&params_bob, &mut res_bob) };
    assert!(sender_b.is_null());
    assert_eq!(res_bob.status, QS_ERR_BUSY_LOCKED);
    assert_eq!(cbuf_to_string(&res_bob.current_caster), "Alice Lock");
    assert_eq!(cbuf_to_string(&res_bob.server_cert_sha256), cert_sha);

    // Live switch back to LastWins without PIN -> Charlie preempts Alice!
    assert_eq!(
        unsafe { qs_receiver_update_policy(receiver, std::ptr::null(), QS_PREEMPT_LAST_WINS) },
        QS_OK
    );
    let charlie_name = CString::new("Charlie").unwrap();
    let params_charlie = QsSenderConnectParams {
        client_name: charlie_name.as_ptr(),
        pin_or_null: std::ptr::null(),
        ..params
    };
    let mut res_charlie = QsConnectResult::default();
    let sender_c = unsafe { qs_sender_connect_ex(&params_charlie, &mut res_charlie) };
    assert!(!sender_c.is_null());
    assert_eq!(res_charlie.status, QS_OK);

    let preempted = poll_json_until(
        |buf| unsafe { qs_sender_poll_event(sender_a, 2000, buf.as_mut_ptr(), buf.len()) },
        "preempted",
    );
    assert_eq!(preempted["by_client_name"], "Charlie");

    unsafe {
        qs_sender_disconnect(sender_c);
        qs_sender_disconnect(sender_a);
        qs_receiver_stop(receiver);
    }
}

#[test]
fn ffi_concurrent_poll_and_stop_never_uaf_and_wakes_immediately() {
    let bind_ip = CString::new("127.0.0.1").unwrap();
    let mut tcp_port: u16 = 0;
    let mut udp_port: u16 = 0;
    let receiver = unsafe {
        qs_receiver_start(
            bind_ip.as_ptr(),
            0,
            0,
            std::ptr::null(),
            QS_PREEMPT_LAST_WINS,
            &mut tcp_port,
            &mut udp_port,
        )
    };
    assert!(!receiver.is_null());

    let client_name = CString::new("Concurrency Mac").unwrap();
    let mut transport: u32 = 0;
    let sender = unsafe {
        qs_sender_connect(
            bind_ip.as_ptr(),
            tcp_port,
            client_name.as_ptr(),
            std::ptr::null(),
            0,
            &mut transport,
        )
    };
    assert!(!sender.is_null());

    // Drain initial session_started / transport_selected quickly
    let mut tmp = [0 as c_char; 512];
    while unsafe { qs_receiver_poll_event(receiver, 50, tmp.as_mut_ptr(), tmp.len()) } == 1 {}

    let rx_raw = receiver as usize;
    let tx_raw = sender as usize;

    // 1. Sender poll_event + concurrent send_video vs qs_sender_disconnect
    let t_sev = thread::spawn(move || {
        let mut buf = [0 as c_char; 512];
        let h = tx_raw as *mut quickscreen_core::ffi::QsSenderHandle;
        unsafe { qs_sender_poll_event(h, 5000, buf.as_mut_ptr(), buf.len()) }
    });
    let t_send = thread::spawn(move || {
        let h = tx_raw as *mut quickscreen_core::ffi::QsSenderHandle;
        let data = [0x11u8; 64];
        for i in 0..200u32 {
            let rc = unsafe { qs_sender_send_video(h, i, i * 16, 0, 0, data.as_ptr(), data.len()) };
            if rc == QS_ERR_CLOSED {
                return rc;
            }
            thread::sleep(std::time::Duration::from_millis(1));
        }
        QS_OK
    });

    thread::sleep(std::time::Duration::from_millis(40));
    let sender_stop = Instant::now();
    unsafe {
        qs_sender_disconnect(sender);
        qs_sender_disconnect(sender); // double-disconnect must be safe no-op
    }
    assert_eq!(t_sev.join().unwrap(), QS_ERR_CLOSED);
    let send_rc = t_send.join().unwrap();
    assert!(send_rc == QS_ERR_CLOSED || send_rc == QS_OK);
    assert!(
        sender_stop.elapsed() < std::time::Duration::from_secs(2),
        "blocked sender poller must wake immediately on disconnect"
    );

    // Drain any queued frames/events from sender disconnect
    while unsafe { qs_receiver_poll_event(receiver, 50, tmp.as_mut_ptr(), tmp.len()) } == 1 {}
    let mut drain_f = QsMediaFrame::default();
    while unsafe { qs_receiver_poll_video_frame(receiver, 20, &mut drain_f) } == 1 {
        unsafe { qs_bytes_free(drain_f.data, drain_f.data_len) };
    }

    // 2. Receiver poll_event + poll_video + poll_audio vs qs_receiver_stop
    let t_ev = thread::spawn(move || {
        let mut buf = [0 as c_char; 512];
        let h = rx_raw as *mut quickscreen_core::ffi::QsReceiverHandle;
        unsafe { qs_receiver_poll_event(h, 5000, buf.as_mut_ptr(), buf.len()) }
    });
    let t_vid = thread::spawn(move || {
        let mut f = QsMediaFrame::default();
        let h = rx_raw as *mut quickscreen_core::ffi::QsReceiverHandle;
        unsafe { qs_receiver_poll_video_frame(h, 5000, &mut f) }
    });
    let t_aud = thread::spawn(move || {
        let mut f = QsMediaFrame::default();
        let h = rx_raw as *mut quickscreen_core::ffi::QsReceiverHandle;
        unsafe { qs_receiver_poll_audio_frame(h, 5000, &mut f) }
    });

    thread::sleep(std::time::Duration::from_millis(60));
    let started_stop = Instant::now();
    unsafe {
        qs_receiver_stop(receiver);
        qs_receiver_stop(receiver); // double-stop must be safe no-op
    }

    assert_eq!(t_ev.join().unwrap(), QS_ERR_CLOSED);
    assert_eq!(t_vid.join().unwrap(), QS_ERR_CLOSED);
    assert_eq!(t_aud.join().unwrap(), QS_ERR_CLOSED);
    assert!(
        started_stop.elapsed() < std::time::Duration::from_secs(2),
        "blocked receiver pollers must wake immediately instead of waiting out 5s timeout"
    );
}

#[test]
fn ffi_burst_video_frames_never_drop_receiver_lifecycle_events() {
    let bind_ip = CString::new("127.0.0.1").unwrap();
    let mut tcp_port: u16 = 0;
    let mut udp_port: u16 = 0;
    let receiver = unsafe {
        qs_receiver_start(
            bind_ip.as_ptr(),
            0,
            0,
            std::ptr::null(),
            QS_PREEMPT_LAST_WINS,
            &mut tcp_port,
            &mut udp_port,
        )
    };
    assert!(!receiver.is_null());

    let client_name = CString::new("Burst Mac").unwrap();
    let mut transport: u32 = 0;
    let sender = unsafe {
        qs_sender_connect(
            bind_ip.as_ptr(),
            tcp_port,
            client_name.as_ptr(),
            std::ptr::null(),
            1, // TCP fallback for deterministic 600-frame delivery
            &mut transport,
        )
    };
    assert!(!sender.is_null());

    // Flood 600 video frames (> 512 broadcast buffer!) without polling video_rx at all
    let payload = [0x42u8; 200];
    for i in 1..=600u32 {
        assert_eq!(
            unsafe {
                qs_sender_send_video(sender, i, i * 16, 0, 0, payload.as_ptr(), payload.len())
            },
            QS_OK
        );
    }

    let mode = CString::new("mirror").unwrap();
    assert_eq!(
        unsafe { qs_sender_switch_mode(sender, mode.as_ptr(), 1920, 1080, 60) },
        QS_OK
    );
    unsafe { qs_sender_disconnect(sender) };

    // All lifecycle events must survive the 600-frame burst intact!
    let started = poll_json_until(
        |buf| unsafe { qs_receiver_poll_event(receiver, 2000, buf.as_mut_ptr(), buf.len()) },
        "session_started",
    );
    assert_eq!(started["client_name"], "Burst Mac");

    let switched = poll_json_until(
        |buf| unsafe { qs_receiver_poll_event(receiver, 2000, buf.as_mut_ptr(), buf.len()) },
        "mode_switched",
    );
    assert_eq!(switched["mode"], "mirror");

    let ended = poll_json_until(
        |buf| unsafe { qs_receiver_poll_event(receiver, 2000, buf.as_mut_ptr(), buf.len()) },
        "session_ended",
    );
    assert_eq!(ended["reason"], "user_disconnect");

    unsafe { qs_receiver_stop(receiver) };
}

#[test]
fn ffi_external_busy_preempt_active_and_abrupt_eof() {
    let bind_ip = CString::new("127.0.0.1").unwrap();
    let mut tcp_port: u16 = 0;
    let mut udp_port: u16 = 0;
    let receiver = unsafe {
        qs_receiver_start(
            bind_ip.as_ptr(),
            0,
            0,
            std::ptr::null(),
            QS_PREEMPT_FIRST_LOCKED,
            &mut tcp_port,
            &mut udp_port,
        )
    };
    assert!(!receiver.is_null());

    let mut cert_buf = [0 as c_char; 80];
    assert_eq!(
        unsafe { qs_receiver_get_cert_sha256(receiver, cert_buf.as_mut_ptr(), cert_buf.len()) },
        QS_OK
    );
    let cert_sha = cbuf_to_string(&cert_buf);

    // 1. External busy under FirstLocked rejects BEFORE WELCOME with BUSY_LOCKED + cert sha256
    let alice = CString::new("Alice").unwrap();
    assert_eq!(
        unsafe { qs_receiver_set_external_busy(receiver, alice.as_ptr()) },
        QS_OK
    );

    let bob_name = CString::new("Bob Mac").unwrap();
    let params = QsSenderConnectParams {
        host_ip: bind_ip.as_ptr(),
        tcp_port,
        client_name: bob_name.as_ptr(),
        force_tcp_fallback: 1,
        connect_timeout_ms: 3000,
        ..QsSenderConnectParams::default()
    };
    let mut res_locked = QsConnectResult::default();
    let h_locked = unsafe { qs_sender_connect_ex(&params, &mut res_locked) };
    assert!(h_locked.is_null());
    assert_eq!(res_locked.status, QS_ERR_BUSY_LOCKED);
    assert_eq!(cbuf_to_string(&res_locked.current_caster), "Alice");
    assert_eq!(cbuf_to_string(&res_locked.server_cert_sha256), cert_sha);

    let mut ev_buf = [0 as c_char; 1024];
    assert_eq!(
        unsafe { qs_receiver_poll_event(receiver, 150, ev_buf.as_mut_ptr(), ev_buf.len()) },
        0,
        "external busy reject must not emit session_started"
    );

    // 2. Clear external busy -> connect succeeds
    assert_eq!(
        unsafe { qs_receiver_set_external_busy(receiver, std::ptr::null()) },
        QS_OK
    );
    let mut res_ok = QsConnectResult::default();
    let sender = unsafe { qs_sender_connect_ex(&params, &mut res_ok) };
    assert!(!sender.is_null());
    assert_eq!(res_ok.status, QS_OK);
    let sid = cbuf_to_string(&res_ok.session_id);

    let started = poll_json_until(
        |buf| unsafe { qs_receiver_poll_event(receiver, 2000, buf.as_mut_ptr(), buf.len()) },
        "session_started",
    );
    assert_eq!(started["session_id"], sid);

    // 3. Cross-engine preempt_active -> sender receives preempted, receiver receives session_ended("preempted_by_airplay")
    let airplay_caster = CString::new("Alice's iPhone").unwrap();
    assert_eq!(
        unsafe { qs_receiver_preempt_active(receiver, airplay_caster.as_ptr()) },
        QS_OK
    );

    let preempted = poll_json_until(
        |buf| unsafe { qs_sender_poll_event(sender, 2000, buf.as_mut_ptr(), buf.len()) },
        "preempted",
    );
    assert_eq!(preempted["by_client_name"], "Alice's iPhone");
    assert_eq!(
        unsafe { qs_sender_poll_event(sender, 150, ev_buf.as_mut_ptr(), ev_buf.len()) },
        0,
        "must not emit connection_lost after preempted"
    );

    let ended = poll_json_until(
        |buf| unsafe { qs_receiver_poll_event(receiver, 2000, buf.as_mut_ptr(), buf.len()) },
        "session_ended",
    );
    assert_eq!(ended["session_id"], sid);
    assert_eq!(ended["reason"], "preempted_by_airplay");
    unsafe { qs_sender_disconnect(sender) };

    // 4. LastWins with external busy set still admits incoming Direct sender; abrupt receiver stop emits connection_lost
    assert_eq!(
        unsafe { qs_receiver_update_policy(receiver, std::ptr::null(), QS_PREEMPT_LAST_WINS) },
        QS_OK
    );
    assert_eq!(
        unsafe { qs_receiver_set_external_busy(receiver, alice.as_ptr()) },
        QS_OK
    );
    let mut res_lw = QsConnectResult::default();
    let sender_lw = unsafe { qs_sender_connect_ex(&params, &mut res_lw) };
    assert!(!sender_lw.is_null());
    assert_eq!(res_lw.status, QS_OK);

    // Abrupt server stop without BYE -> sender receives connection_lost
    unsafe { qs_receiver_stop(receiver) };
    let lost = poll_json_until(
        |buf| unsafe { qs_sender_poll_event(sender_lw, 2000, buf.as_mut_ptr(), buf.len()) },
        "connection_lost",
    );
    assert_eq!(lost["type"], "connection_lost");
    unsafe { qs_sender_disconnect(sender_lw) };
}

#[test]
fn ffi_receiver_set_supported_codecs_negotiates_dynamically_and_validates_inputs() {
    let bind_ip = CString::new("127.0.0.1").unwrap();
    let mut tcp_port: u16 = 0;
    let mut udp_port: u16 = 0;
    let receiver = unsafe {
        qs_receiver_start(
            bind_ip.as_ptr(),
            0,
            0,
            std::ptr::null(),
            QS_PREEMPT_LAST_WINS,
            &mut tcp_port,
            &mut udp_port,
        )
    };
    assert!(!receiver.is_null());

    let h264_only = CString::new("h264").unwrap();
    let h265_and_h264 = CString::new("h265,h264").unwrap();
    let h265_only = CString::new("h265").unwrap();
    let empty_csv = CString::new("").unwrap();
    let blank_csv = CString::new(" ,  , ").unwrap();

    // Null handle / null csv / empty / blank csv rejected cleanly
    assert_eq!(
        unsafe { qs_receiver_set_supported_codecs(std::ptr::null_mut(), h264_only.as_ptr()) },
        QS_ERR_NULL_ARG
    );
    assert_eq!(
        unsafe { qs_receiver_set_supported_codecs(receiver, std::ptr::null()) },
        QS_ERR_NULL_ARG
    );
    assert_eq!(
        unsafe { qs_receiver_set_supported_codecs(receiver, empty_csv.as_ptr()) },
        QS_ERR_INVALID_INPUT
    );
    assert_eq!(
        unsafe { qs_receiver_set_supported_codecs(receiver, blank_csv.as_ptr()) },
        QS_ERR_INVALID_INPUT
    );

    // Restrict receiver dynamically to AVC-only ("h264")
    assert_eq!(
        unsafe { qs_receiver_set_supported_codecs(receiver, h264_only.as_ptr()) },
        QS_OK
    );

    let client_name = CString::new("FFI Codec Mac").unwrap();

    // 1. Sender offers "h265,h264" -> receiver selects "h264"
    let params_both = QsSenderConnectParams {
        host_ip: bind_ip.as_ptr(),
        tcp_port,
        client_name: client_name.as_ptr(),
        force_tcp_fallback: 1,
        supported_codecs_csv: h265_and_h264.as_ptr(),
        connect_timeout_ms: 3000,
        ..QsSenderConnectParams::default()
    };
    let mut res_both = QsConnectResult::default();
    let sender1 = unsafe { qs_sender_connect_ex(&params_both, &mut res_both) };
    assert!(!sender1.is_null());
    assert_eq!(res_both.status, QS_OK);
    assert_eq!(cbuf_to_string(&res_both.selected_codec), "h264");

    let started1 = poll_json_until(
        |buf| unsafe { qs_receiver_poll_event(receiver, 2000, buf.as_mut_ptr(), buf.len()) },
        "session_started",
    );
    assert_eq!(started1["selected_codec"], "h264");
    unsafe { qs_sender_disconnect(sender1) };

    // 2. Sender offers "h265" only -> AVC-only receiver falls back to "h264" (never "h265")
    let params_hevc_only = QsSenderConnectParams {
        supported_codecs_csv: h265_only.as_ptr(),
        ..params_both
    };
    let mut res_hevc = QsConnectResult::default();
    let sender2 = unsafe { qs_sender_connect_ex(&params_hevc_only, &mut res_hevc) };
    assert!(!sender2.is_null());
    assert_eq!(res_hevc.status, QS_OK);
    assert_eq!(cbuf_to_string(&res_hevc.selected_codec), "h264");
    unsafe { qs_sender_disconnect(sender2) };

    // 3. Re-enable "h265,h264" dynamically -> sender offering "h265,h264" negotiates "h265"
    assert_eq!(
        unsafe { qs_receiver_set_supported_codecs(receiver, h265_and_h264.as_ptr()) },
        QS_OK
    );
    let mut res_restored = QsConnectResult::default();
    let sender3 = unsafe { qs_sender_connect_ex(&params_both, &mut res_restored) };
    assert!(!sender3.is_null());
    assert_eq!(res_restored.status, QS_OK);
    assert_eq!(cbuf_to_string(&res_restored.selected_codec), "h265");
    unsafe { qs_sender_disconnect(sender3) };

    // 4. Stopped handle returns QS_ERR_CLOSED
    unsafe { qs_receiver_stop(receiver) };
    assert_eq!(
        unsafe { qs_receiver_set_supported_codecs(receiver, h264_only.as_ptr()) },
        QS_ERR_CLOSED
    );
}
