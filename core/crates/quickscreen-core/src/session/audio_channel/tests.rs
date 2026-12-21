use super::*;

fn signal(id: u32) -> Vec<u8> {
    (0..480)
        .flat_map(|i| {
            let t = (i + id * 480) as f64 * std::f64::consts::TAU / 48000.;
            let l = (12000. * (437. * t).sin() + 3200. * (2500. * t).sin()) as i16;
            let r = (12000. * (859. * t).sin() + 2600. * (3100. * t).sin()) as i16;
            [l, r].into_iter().flat_map(i16::to_le_bytes)
        })
        .collect()
}

#[test]
fn stereo_profiles_preserve_pitch_and_bound_payload() {
    for (i, hz) in RATES.into_iter().enumerate() {
        let mut encoder = Packetizer::new(hz).unwrap();
        let mut rx = playout::Playout::new(true);
        let mut stats = AudioStats::default();
        let mut bytes = 0;
        let mut samples = vec![];
        let mut elapsed = Duration::ZERO;
        let mut decoded = 0;
        for id in 0..200 {
            let pcm = signal(id);
            let now = Instant::now();
            let r = encoder.push(id, id * 10, &pcm).unwrap().pop().unwrap();
            elapsed += now.elapsed();
            bytes += r.payload.len();
            assert_eq!(r.profile, Some(i));
            rx.insert(r, now, &mut stats);
            let (n, pts, out) = rx.pop(now, &mut stats).unwrap();
            decoded += stats.audio_decode_us;
            assert_eq!(n, id);
            assert!(pts.abs_diff(id * 10) <= 4);
            assert_eq!(out.len(), 1920);
            samples.extend(
                out.chunks_exact(2)
                    .map(|p| i16::from_le_bytes([p[0], p[1]])),
            );
        }
        let kbps = bytes as f64 * 0.004;
        println!(
            "{hz}Hz {kbps:.1} kbps, enc {:.1} us dec {:.1} us / 10 ms",
            elapsed.as_secs_f64() * 5000.,
            decoded as f64 / 200.
        );
        assert!(kbps <= KBPS[i] as f64 * 1.2);
        assert_eq!(stats.audio_decode_errors, 0);
        for (ch, pitch) in [437, 859].into_iter().enumerate() {
            let v: Vec<_> = samples[ch..].iter().step_by(2).copied().collect();
            // Mixed tones can cross zero many times per cycle. Measure each
            // channel's fundamental directly, allowing for the codec delay.
            let amplitude = |freq: usize| {
                let (mut re, mut im) = (0., 0.);
                for (n, &val) in v.iter().enumerate() {
                    let (sin, cos) =
                        (n as f64 * freq as f64 * std::f64::consts::TAU / 48000.).sin_cos();
                    re += cos * val as f64;
                    im += sin * val as f64;
                }
                re.hypot(im) * 2. / v.len() as f64
            };
            assert!(amplitude(pitch) > 7500., "{hz}Hz ch {ch} tone too weak");
            assert!(
                amplitude(437 + 859 - pitch) < 3000.,
                "{hz}Hz ch {ch} crosstalk"
            );
        }
    }
}

#[test]
fn reorders_conceals_and_drops_stale_without_waiting_on_bursts() {
    let mut rx = playout::Playout::new(true);
    let mut stats = AudioStats::default();
    let mut codec = Packetizer::new(24000).unwrap();
    let start = Instant::now();
    let mut packets: Vec<_> = (0..22)
        .map(|i| Some(codec.push(i, i * 10, &signal(i)).unwrap().pop().unwrap()))
        .collect();
    let mut packet = |i: usize| packets[i].take().unwrap();
    let mut insert = |rx: &mut playout::Playout, i, ms, s: &mut AudioStats| {
        rx.insert(packet(i), start + Duration::from_millis(ms), s)
    };
    insert(&mut rx, 0, 0, &mut stats);
    assert_eq!(rx.pop(start, &mut stats).unwrap().0, 0);
    insert(&mut rx, 2, 21, &mut stats);
    assert!(rx
        .pop(start + Duration::from_millis(22), &mut stats)
        .is_none());
    insert(&mut rx, 1, 23, &mut stats);
    for i in 1..=2 {
        assert_eq!(
            rx.pop(start + Duration::from_millis(23), &mut stats)
                .unwrap()
                .0,
            i
        );
    }
    insert(&mut rx, 4, 41, &mut stats);
    let due = rx.deadline().unwrap();
    let plc = rx.pop(due, &mut stats).unwrap();
    assert_eq!((plc.0, plc.1, plc.2.len()), (3, 27, 1920));
    assert_eq!(rx.pop(due, &mut stats).unwrap().0, 4);
    insert(&mut rx, 3, 78, &mut stats);
    for i in 5..22 {
        insert(&mut rx, i, 250, &mut stats);
        assert_eq!(
            rx.pop(start + Duration::from_millis(250), &mut stats)
                .unwrap()
                .0,
            i as u32
        );
    }
    assert_eq!(
        (stats.audio_gaps, stats.rx_audio_plc, stats.rx_audio_late),
        (1, 1, 1)
    );
    assert!(stats.audio_jitter_us > 0);
}

#[tokio::test]
async fn audio_udp_blackhole_backfills_over_tls_then_recovers() {
    let server = ReceiverServer::start(ReceiverConfig {
        tcp_bind: "127.0.0.1:0".parse().unwrap(),
        udp_bind: "127.0.0.1:0".parse().unwrap(),
        ..Default::default()
    })
    .await
    .unwrap();
    let mut events = server.subscribe_events();
    let sender = SenderClient::connect(server.tcp_addr(), SenderConfig::default())
        .await
        .unwrap();
    let blackhole = UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let mut dest = None;
    for id in 0..38 {
        if id == 8 || id == 23 {
            let mut c = sender.audio.as_ref().unwrap().lock().await;
            let r = c.link.as_mut().unwrap().udp.as_mut().unwrap();
            if id == 8 {
                assert!(r.confirmed);
                dest = Some(r.udp.peer_addr().unwrap());
                r.udp
                    .connect(blackhole.local_addr().unwrap())
                    .await
                    .unwrap();
            } else {
                assert!(!r.confirmed);
                r.udp.connect(dest.unwrap()).await.unwrap();
                r.next_probe = Instant::now();
            }
        }
        if id == 30 {
            assert!(sender.set_audio_quality(48000).await);
        }
        sender
            .send_audio_frame(id, 100 + 10 * id, &signal(id))
            .await
            .unwrap();
        tokio::time::sleep(Duration::from_millis(10)).await;
        if id == 7 || id == 20 || id == 29 || id == 30 {
            let stats = serde_json::to_value(server.session_stats().await.unwrap()).unwrap();
            let c = sender.audio.as_ref().unwrap().lock().await;
            let link = c.link.as_ref().unwrap();
            let (source, dest) = if id == 20 {
                let tcp = link.tls.get_ref().0;
                (tcp.local_addr().unwrap(), tcp.peer_addr().unwrap())
            } else {
                let udp = &link.udp.as_ref().unwrap().udp;
                (udp.local_addr().unwrap(), udp.peer_addr().unwrap())
            };
            assert_eq!(stats["audio_sender"], source.to_string());
            assert_eq!(stats["audio_receiver"], dest.to_string());
            assert_ne!(stats["audio_sender"], stats["video_sender"]);
            assert_eq!(
                stats["audio_transport"],
                if id == 20 { "tls" } else { "udp" }
            );
        }
    }
    let mut ids = vec![];
    while let Ok(e) = events.try_recv() {
        if let ReceiverEvent::AudioFrame(f) = e {
            ids.push(f.frame_id);
        }
    }
    assert_eq!(ids, (0..38).collect::<Vec<_>>());
    let stats = server.session_stats().await.unwrap().audio;
    assert_eq!(stats.rx_audio_plc, 0);
    assert_eq!(stats.audio_sample_rate, 48000);
    {
        let mut channel = sender.audio.as_ref().unwrap().lock().await;
        channel.link = Some(channel.connect(&sender.server_cert_sha256).await.unwrap());
    }
    let opened = server.session_stats().await.unwrap().audio;
    assert!(opened.audio_sender.is_none() && opened.audio_receiver.is_none());
    sender.send_audio_frame(38, 480, &signal(38)).await.unwrap();
    timeout(Duration::from_secs(1), async {
        while !matches!(events.recv().await, Ok(ReceiverEvent::AudioFrame(_))) {}
    })
    .await
    .unwrap();
    assert!(server
        .session_stats()
        .await
        .unwrap()
        .audio
        .audio_sender
        .is_some());
    sender.set_audio(false).await.unwrap();
    sender.ping().await.unwrap();
    let cleared = serde_json::to_value(server.session_stats().await.unwrap()).unwrap();
    assert!(cleared["audio_sender"].is_null() && cleared["audio_receiver"].is_null());
    sender.bye("done").await.unwrap();
    server.shutdown().await;
}
