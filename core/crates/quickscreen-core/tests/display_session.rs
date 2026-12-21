use quickscreen_core::session::{
    DisplayState, DisplayTarget, ReceiverConfig, ReceiverServer, SenderClient, SenderConfig,
};

async fn loopback() -> ReceiverServer {
    ReceiverServer::start(ReceiverConfig {
        tcp_bind: "127.0.0.1:0".parse().unwrap(),
        udp_bind: "127.0.0.1:0".parse().unwrap(),
        ..Default::default()
    })
    .await
    .unwrap()
}

fn display(id: &str) -> DisplayTarget {
    DisplayTarget {
        id: id.into(),
        width: 5120,
        height: 2880,
        logical_width: 2560,
        logical_height: 1440,
        hz: 60,
    }
}

#[tokio::test]
async fn tls_handshake_distinguishes_legacy_and_private_display_without_waiting_for_updates() {
    let rx = loopback().await;
    let client = SenderClient::connect(rx.tcp_addr(), SenderConfig::default())
        .await
        .unwrap();
    assert_eq!(client.display_state(), None);
    let state = DisplayState {
        current: Some(display("screen-a")),
        choices: Vec::new(),
    };
    assert!(rx.set_display_state(state.clone()).await);
    let client = SenderClient::connect(rx.tcp_addr(), SenderConfig::default())
        .await
        .unwrap();
    assert_eq!(client.display_state(), Some(state));
    client.bye("done").await.unwrap();
    rx.shutdown().await;
}

#[tokio::test]
async fn live_hotplug_and_resume_deliver_latest_state_only_to_owning_sender() {
    use std::time::Duration;
    let rx = loopback().await;
    let first = SenderClient::connect(rx.tcp_addr(), SenderConfig::default())
        .await
        .unwrap();
    let second = SenderClient::connect(rx.tcp_addr(), SenderConfig::default())
        .await
        .unwrap();
    let lost = DisplayState {
        current: None,
        choices: Vec::new(),
    };
    assert!(rx.set_display_state(lost.clone()).await);
    tokio::time::timeout(Duration::from_secs(1), async {
        while second.display_state() != Some(lost.clone()) {
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("hotplug notification");
    assert_eq!(first.display_state(), None);

    let welcome = second.welcome().clone();
    second.drop_abruptly();
    let attached = DisplayState {
        current: Some(display("external")),
        choices: Vec::new(),
    };
    assert!(rx.set_display_state(attached.clone()).await);
    let resumed = SenderClient::resume(
        rx.tcp_addr(),
        welcome.session_id,
        welcome.session_token,
        true,
        Duration::from_millis(300),
    )
    .await
    .unwrap();
    assert_eq!(resumed.display_state(), Some(attached));
    resumed.bye("done").await.unwrap();
    rx.shutdown().await;
}

#[tokio::test]
async fn receiver_authorizes_only_explicit_choices_and_revocation_takes_effect_live() {
    use quickscreen_core::session::ReceiverEvent;
    use std::time::Duration;
    let rx = loopback().await;
    let mut events = rx.subscribe_control_events();
    let mut state = DisplayState {
        current: Some(display("screen-a")),
        choices: vec![display("screen-b")],
    };
    assert!(rx.set_display_state(state.clone()).await);
    let sender = SenderClient::connect(rx.tcp_addr(), SenderConfig::default())
        .await
        .unwrap();
    assert!(sender.select_display("screen-a").await.is_err());
    sender.select_display("screen-b").await.unwrap();
    tokio::time::timeout(Duration::from_secs(1), async {
        loop {
            if let ReceiverEvent::SelectDisplay { session_id, id } = events.recv().await.unwrap() {
                assert_eq!(session_id, sender.welcome().session_id);
                assert_eq!(id, "screen-b");
                break;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(
        sender.display_state(),
        Some(state.clone()),
        "requests never commit screen changes"
    );
    state.choices.clear();
    assert!(rx.set_display_state(state.clone()).await);
    tokio::time::timeout(Duration::from_secs(1), async {
        while sender.display_state() != Some(state.clone()) {
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    assert!(sender.select_display("screen-b").await.is_err());
    sender.bye("done").await.unwrap();
    rx.shutdown().await;
}

#[test]
fn ffi_validates_display_json_and_routes_only_allowed_selection_to_receiver() {
    use quickscreen_core::ffi::*;
    use std::ffi::{CStr, CString};

    let loopback = CString::new("127.0.0.1").unwrap();
    let mut tcp = 0;
    let mut udp = 0;
    let mut transport = 0;
    let invalid = CString::new(r#"{"current":{"id":"screen","width":0,"height":1080,"logicalWidth":100,"logicalHeight":100,"hz":60}}"#).unwrap();
    let valid = CString::new(r#"{"current":null,"choices":[{"id":"monitor","width":3440,"height":1440,"logicalWidth":3440,"logicalHeight":1440,"hz":60}]}"#).unwrap();
    unsafe {
        let server = qs_receiver_start(
            loopback.as_ptr(),
            0,
            0,
            std::ptr::null(),
            QS_PREEMPT_LAST_WINS,
            &mut tcp,
            &mut udp,
        );
        assert!(!server.is_null());
        assert_eq!(
            qs_receiver_set_display_state(server, invalid.as_ptr()),
            QS_ERR_INVALID_INPUT
        );
        assert_eq!(qs_receiver_set_display_state(server, valid.as_ptr()), QS_OK);
        let client = qs_sender_connect(
            loopback.as_ptr(),
            tcp,
            loopback.as_ptr(),
            std::ptr::null(),
            0,
            &mut transport,
        );
        assert!(!client.is_null());
        let mut out = [0; 2048];
        assert_eq!(
            qs_sender_display_state_json(client, out.as_mut_ptr(), 1),
            QS_ERR_BUFFER_TOO_SMALL
        );
        assert_eq!(
            qs_sender_display_state_json(client, out.as_mut_ptr(), out.len()),
            1
        );
        assert_eq!(CStr::from_ptr(out.as_ptr()), valid.as_c_str());
        assert_eq!(
            qs_sender_select_display(client, loopback.as_ptr()),
            QS_ERR_INVALID_INPUT
        );
        assert_eq!(
            qs_sender_select_display(client, CString::new("monitor").unwrap().as_ptr()),
            QS_OK
        );
        let mut selected = false;
        for _ in 0..4 {
            assert_eq!(
                qs_receiver_poll_event(server, 1000, out.as_mut_ptr(), out.len()),
                1
            );
            let event: serde_json::Value =
                serde_json::from_slice(CStr::from_ptr(out.as_ptr()).to_bytes()).unwrap();
            if event["type"] == "select_display" {
                assert_eq!(event["id"], "monitor");
                assert!(event["session_id"].is_string());
                selected = true;
                break;
            }
        }
        assert!(selected);
        qs_sender_disconnect(client);
        qs_receiver_stop(server);
    }
}

#[tokio::test]
async fn preempted_sender_forgets_private_choices_before_delivering_the_event() {
    use quickscreen_core::session::SenderEvent;
    use std::time::Duration;
    let rx = loopback().await;
    let state = DisplayState {
        current: Some(display("internal")),
        choices: vec![display("external")],
    };
    assert!(rx.set_display_state(state.clone()).await);
    let client = SenderClient::connect(rx.tcp_addr(), SenderConfig::default())
        .await
        .unwrap();
    assert_eq!(client.display_state(), Some(state));
    let mut events = client.subscribe_events();
    assert!(rx.preempt_active("next").await);
    let event = tokio::time::timeout(Duration::from_secs(2), events.recv())
        .await
        .unwrap()
        .unwrap();
    assert!(matches!(event, SenderEvent::Preempted { .. }));
    assert_eq!(client.display_state(), None);
    assert!(client.select_display("external").await.is_err());
    rx.shutdown().await;
}

#[tokio::test(flavor = "current_thread")]
async fn revocation_rejects_in_flight_request_even_if_sender_has_not_seen_update() {
    use quickscreen_core::session::ReceiverEvent;
    let rx = loopback().await;
    let mut state = DisplayState {
        current: Some(display("internal")),
        choices: vec![display("external")],
    };
    assert!(rx.set_display_state(state.clone()).await);
    let client = SenderClient::connect(rx.tcp_addr(), SenderConfig::default())
        .await
        .unwrap();
    let mut events = rx.subscribe_control_events();
    // Queue on this task, then revoke before yielding to the client writer.
    client.select_display("external").await.unwrap();
    state.choices.clear();
    assert!(rx.set_display_state(state).await);
    client.ping().await.expect("control stream drained");
    while let Ok(event) = events.try_recv() {
        assert!(!matches!(event, ReceiverEvent::SelectDisplay { .. }));
    }
    client.bye("done").await.unwrap();
    rx.shutdown().await;
}
