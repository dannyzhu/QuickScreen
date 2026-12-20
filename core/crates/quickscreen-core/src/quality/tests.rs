use super::*;
use crate::session::{ReceiverConfig, ReceiverServer, SenderClient, SenderConfig};
use tokio::net::TcpListener;

async fn pair(pin: Option<&str>) -> (ReceiverServer, Request, tokio::task::JoinHandle<()>) {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: "127.0.0.1:0".parse().unwrap(),
        udp_bind: "127.0.0.1:0".parse().unwrap(),
        pin: pin.map(String::from),
        ..Default::default()
    })
    .await
    .unwrap();
    let web = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let req = Request {
        action: "quick".into(),
        host: "127.0.0.1".into(),
        port: server.tcp_addr().port(),
        web_port: web.local_addr().unwrap().port(),
        device_id: "test-id".into(),
        max_res: "1920x1080".into(),
        ..Default::default()
    };
    let task = tokio::spawn(async move {
        while let Ok((mut s, _)) = web.accept().await {
            let mut buf = [0; 512];
            let _ = s.read(&mut buf).await;
            let _ = s
                .write_all(
                    b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{\"diagnostics_supported\":true}",
                )
                .await;
        }
    });
    server.diagnostics.set_identity("test-id");
    (server, req, task)
}
#[test]
fn bounded_input_and_stale_decode() {
    assert!(split_frames(&[0, 0, 0]).is_none());
    assert!(split_frames(&[0, 0, 0, 2, 1]).is_none());
    assert!(split_frames(&[0, 0, 0, 1, 1].repeat(MAX_FRAMES + 1)).is_none());
    let g = Arc::new(Gate::default());
    assert!(g.begin().is_none());
    g.enable(true);
    let a = g.begin().unwrap();
    assert!(g.begin().is_none());
    a.with(|r| r.frames.push_back(vec![1, 2])).unwrap();
    let mut id = 0;
    assert_eq!(g.poll(&mut id, &mut [0]), -2);
    assert_eq!(g.poll(&mut id, &mut [0; 2]), 2);
    assert_eq!(g.poll(&mut id, &mut [0; 2]), 0);
    a.with(|r| r.input_complete = true).unwrap();
    assert_eq!(g.poll(&mut id, &mut []), -3);
    assert_eq!(id, a.1);
    assert_eq!(g.report(id, 2, 1500, 0), 0);
    assert_eq!(g.report(id, 1, 100, 1), -1);
    g.enable(false);
    assert_eq!(g.report(id, 3, 1600, 0), -1);
    assert_eq!(g.poll(&mut id, &mut []), -1);
    g.enable(true);
    assert!(g.begin().is_none());
}
#[tokio::test]
async fn disabled_identity_busy_and_pin() {
    let (s, mut q, w) = pair(Some("1234")).await;
    let r = probe(&q, &[], 0).await.unwrap();
    assert!(r.reachable && !r.can_test && r.requires_pin);
    q.fingerprint = r.verified_fingerprint.unwrap();
    q.device_id = "unknown".into();
    assert!(probe(&q, &[], 0).await.unwrap().identity_mismatch);
    q.device_id = "test-id".into();
    s.diagnostics.enable(true);
    s.set_external_busy(Some("busy".into())).await;
    assert!(!probe(&q, &[], 0).await.unwrap().can_test);
    s.set_external_busy(None).await;
    q.action = "full".into();
    q.pin = "1235".into();
    let r = probe(&q, &[], 0).await.unwrap();
    assert!(r.summary.contains("PIN") && r.verified_fingerprint.is_none());
    assert!(s.diagnostics.0.lock().unwrap().run.is_none());
    q.fingerprint = "f".repeat(64);
    assert!(matches!(
        probe(&q, &[], 0).await,
        Err(SessionError::TlsUntrusted { .. })
    ));
    s.shutdown().await;
    w.abort();
}
async fn wait_active(g: &Arc<Gate>, expected: bool) {
    timeout(Duration::from_secs(2), async {
        while g.0.lock().unwrap().run.is_some() != expected {
            sleep(Duration::from_millis(10)).await
        }
    })
    .await
    .unwrap();
}
#[tokio::test]
async fn real_cast_always_wins() {
    let (s, mut q, w) = pair(None).await;
    s.diagnostics.enable(true);
    q.fingerprint = probe(&q, &[], 0)
        .await
        .unwrap()
        .verified_fingerprint
        .unwrap();
    q.action = "full".into();
    let diag = tokio::spawn(async move { probe(&q, &[], 0).await });
    wait_active(&s.diagnostics, true).await;
    let client = SenderClient::connect(s.tcp_addr(), SenderConfig::default())
        .await
        .unwrap();
    wait_active(&s.diagnostics, false).await;
    assert!(diag.await.unwrap().is_err());
    client.ping().await.unwrap();
    s.shutdown().await;
    w.abort();
}
#[tokio::test]
async fn cancel_releases_receiver() {
    let (s, q, w) = pair(None).await;
    s.diagnostics.enable(true);
    let fp = probe(&q, &[], 0)
        .await
        .unwrap()
        .verified_fingerprint
        .unwrap();
    let request = serde_json::json!({"action":"full","fingerprint":fp,"host":q.host,"port":q.port,"web_port":q.web_port,"device_id":q.device_id,"run_id":519});
    let task = tokio::task::spawn_blocking(move || run_json(&request.to_string(), &[], 0));
    wait_active(&s.diagnostics, true).await;
    run_json(r#"{"action":"cancel","run_id":519}"#, &[], 0);
    assert!(task.await.unwrap().contains("取消"));
    wait_active(&s.diagnostics, false).await;
    s.shutdown().await;
    w.abort();
}
#[tokio::test]
async fn authenticated_network_and_decoder_feedback() {
    let (s, mut q, w) = pair(Some("1234")).await;
    s.diagnostics.enable(true);
    q.fingerprint = probe(&q, &[], 0)
        .await
        .unwrap()
        .verified_fingerprint
        .unwrap();
    q.action = "full".into();
    q.pin = "1234".into();
    let g = s.diagnostics.clone();
    let sink = tokio::spawn(async move {
        let mut id = 0;
        while g.poll(&mut id, &mut [0; 16]) <= 0 {
            sleep(Duration::from_millis(4)).await
        }
        assert_eq!(g.report(id, 1, 5000, 1), 0);
    });
    let r = probe(&q, &[0, 0, 0, 4, 0, 0, 1, 5], 1000).await.unwrap();
    timeout(Duration::from_secs(1), sink)
        .await
        .unwrap()
        .unwrap();
    assert!(r.detail.contains("硬解 1/1") && r.detail.contains("UDP"));
    assert!(s.session_stats().await.is_none());
    wait_active(&s.diagnostics, false).await;
    s.shutdown().await;
    w.abort();
}
