import CoreBridge
import QuickScreenKit
import XCTest
@testable import QuickScreenSystem

@MainActor final class ReceiverAudioMetricsTests: XCTestCase {
    private func link(_ extra: String = "", transport: String = "udp") throws -> RustDirectReceiver.LinkStats {
        let json = """
        {"transport":"\(transport)","encoder":"hardware","nack_sent_packets":1,"force_idr_count":2,"rx_packets":3,
         "peer_name":"private speaker"\(extra)}
        """
        return try JSONDecoder().decode(RustDirectReceiver.LinkStats.self, from: Data(json.utf8))
    }

    func testDirectAudioRateUsesWirePayloadDeltaNotDecodedPCM() throws {
        var metrics = ReceiverAudioMetrics()
        let first = try link(#","rx_audio_wire_bytes":100000"#)
        metrics.sample(first, now: 0)
        XCTAssertNil(metrics.kbps)
        let last = try link(#","rx_audio_wire_bytes":132000"#)
        metrics.sample(last, now: 2)
        XCTAssertEqual(metrics.kbps, 128)
        metrics.sample(last, now: 2.01)
        XCTAssertEqual(metrics.kbps, 128)
        metrics.sample(first, now: 3)
        XCTAssertNil(metrics.kbps, "Counter reset must not look like an enormous unsigned delta")
        metrics.sample(nil, now: 4)
        metrics.sample(last, now: 5)
        XCTAssertNil(metrics.kbps, "Do not carry throughput across mute and reconnect")
    }

    func testDirectAudioRowsIncludeTimingLossAndPlaybackOnlyWhenProvided() throws {
        let current = try link("""
        ,"audio_transport":"udp","audio_codec":"opus","rx_audio_wire_bytes":16000,
         "audio_sample_rate":32000,"audio_target_kbps":112,
         "rx_audio_wire_frames":50,"audio_decode_us":350,"audio_decode_errors":1,"audio_gaps":2,
         "rx_audio_late":3,"rx_audio_reordered":4,"rx_audio_plc":5,"audio_jitter_us":1500,
         "audio_jitter_buffer_ms":40
        """)
        var metrics = ReceiverAudioMetrics()
        metrics.sample(try link(#","rx_audio_wire_bytes":0"#), now: 1)
        metrics.sample(current, now: 2)
        var stats = DirectPlayback.Stats()
        stats.state = "播放中"
        stats.bufferedMs = 62
        stats.avSkewMs = -21
        stats.underruns = 2
        stats.lastUnderrunMs = 7
        stats.discontinuityJoins = 3
        stats.outputLatencyMs = 11
        stats.videoCatchupDrops = 8
        stats.targetBufferMs = 75
        stats.catchupRate = 1.025
        stats.catchupMs = 280
        stats.jitterMs = 13.5
        let common = Array(repeating: "—", count: 13)
        let rows = metrics.lines(link: current, playback: stats)
        let hud = ReceiverHUD.text(common + rows)
        for text in ["音频通道:", "UDP", "Opus", "48 kHz 双声道", "128 kbps", "50 帧",
                     "0.35 ms", "错误 1", "缺口 2", "迟到 3", "乱序 4", "补偿 5",
                     "抖动 1.5 ms", "网络缓冲 40 ms", "播放中", "62 ms", "输出 11 ms",
                     "欠载 2", "最近 7 ms", "断点平滑 3", "画面滞后 21 ms", "追赶丢帧 8",
                     "32 kHz 等效", "目标 112 kbps", "目标 75 ms", "1.025×", "280 ms", "13.5 ms"] {
            XCTAssertTrue(hud.contains(text), "Missing \(text) in \(hud)")
        }
        let panel = ReceiverHUD()
        panel.update(hud)
        for area in [NSRect(x: 0, y: 0, width: 320, height: 180),
                     NSRect(x: 0, y: 0, width: 1920, height: 1080)] {
            panel.place(in: area)
            XCTAssertTrue(area.contains(panel.frame))
            XCTAssertLessThanOrEqual(panel.frame.height, area.height * 0.70)
            XCTAssertTrue(panel.stringValue.contains("声画同步:"))
        }
        XCTAssertFalse(hud.contains("private speaker"))
        XCTAssertFalse(ReceiverHUD.text(common).contains("音频通道"))
        XCTAssertFalse(ReceiverHUD.text(common + rows, standby: true).contains("音频通道"))
        stats.avSkewMs = 31
        XCTAssertTrue(metrics.lines(link: current, playback: stats).joined().contains("画面超前 31 ms"))
    }

    func testLegacyAndUnknownAudioStatsNeverEchoPeerFieldsOrInventBitrate() throws {
        let metrics = ReceiverAudioMetrics()
        let playback = DirectPlayback.Stats()
        for value in [try link(), try link(#","audio_transport":"private-address","audio_codec":"private-name""#)] {
            let text = metrics.lines(link: value, playback: playback).joined()
            XCTAssertFalse(text.contains("private"))
            XCTAssertFalse(text.contains("kbps"))
            XCTAssertFalse(text.contains("Opus"))
        }
        for (raw, label) in [("tls", "TLS"), ("shared", "共享")] {
            let value = try link(#","audio_transport":"\#(raw)","audio_codec":"pcm16""#)
            let text = metrics.lines(link: value, playback: playback).joined()
            XCTAssertTrue(text.contains(label) && text.contains("PCM16"))
        }
    }

    func testDirectHUDSeparatesRoutesModesAndMeasuredPayloadRates() throws {
        let start = try link(#","rx_video_bytes":0,"rx_audio_wire_bytes":0"#)
        let link = try link("""
        ,"video_sender":"192.168.8.10:40123","video_receiver":"192.168.8.65:9871",
        "video_quality":"original","video_bitrate_mode":"abr","video_fps":60,
        "video_target_kbps":36000,"video_limit_kbps":40000,"rx_video_bytes":1500000,
        "audio_sender":"[2001:db8::1]:50222","audio_receiver":"[2001:db8::2]:9870",
        "audio_transport":"tls","audio_codec":"opus","audio_sample_rate":48000,
        "audio_target_kbps":160,"rx_audio_wire_bytes":16000
        """)
        var video = ReceiverVideoMetrics(), audio = ReceiverAudioMetrics()
        video.sample(start, now: 1)
        video.sample(link, now: 2)
        audio.sample(start, now: 1)
        audio.sample(link, now: 2)
        let rows = video.lines(link: link, showEndpoints: true)
        XCTAssertTrue(rows.route.contains("视频 UDP · 192.168.8.10:40123 → 192.168.8.65:9871"))
        XCTAssertFalse(rows.route.contains("50222"))
        for item in ["超清原画", "ABR", "60 fps", "目标 36 Mbps", "初始建议 40 Mbps"] {
            XCTAssertTrue(rows.profile.contains(item), rows.profile)
        }
        XCTAssertTrue(rows.bitrate.contains("实收 12.00 Mbps"))
        let ar = audio.lines(link: link, playback: .init(), showEndpoints: true)
        XCTAssertTrue(ar[0].contains("独立 TCP/TLS · [2001:db8::1]:50222 → [2001:db8::2]:9870"))
        XCTAssertFalse(ar[0].contains("40123"))
        for item in ["Opus", "受限 VBR", "48 kHz", "目标 160 kbps", "实收 128 kbps"] {
            XCTAssertTrue(ar[1].contains(item), ar[1])
        }
        let rowsForHUD = Array(repeating: "—", count: 7) + ["Direct", "—", rows.route, rows.profile + rows.bitrate, "—", "—"] + ar
        let panel = ReceiverHUD()
        panel.update(ReceiverHUD.text(rowsForHUD, direct: true))
        XCTAssertTrue(panel.stringValue.contains("视频链路:"))
        for area in [NSRect(x: 0, y: 0, width: 320, height: 180), NSRect(x: 0, y: 0, width: 960, height: 540)] {
            panel.place(in: area)
            XCTAssertTrue(area.contains(panel.frame))
            XCTAssertLessThanOrEqual(panel.frame.height, area.height * 0.70)
            XCTAssertTrue(panel.stringValue.contains("音频档位:"))
            XCTAssertTrue(panel.stringValue.contains("声画同步:"))
        }
        let standby = ReceiverHUD.text(rowsForHUD, standby: true)
        XCTAssertFalse(standby.contains("50222") || standby.contains("40123"))
        XCTAssertFalse(video.lines(link: link, showEndpoints: false).route.contains("40123"))
        XCTAssertFalse(audio.lines(link: link, playback: .init()).joined().contains("50222"))
    }

    func testDirectRoutesUseOnlyNumericMediaSocketsAndKnownEnums() throws {
        let video = ReceiverVideoMetrics(), audio = ReceiverAudioMetrics()
        for (transport, shared, tier, mode, title) in [
            ("tcp_fallback", "TCP/TLS", "smooth", "cbr", "流畅"),
            ("udp", "UDP", "hd", "vbr", "高清")
        ] {
            let data = try link("""
            ,"video_sender":"[fe80::2%4]:55001","video_receiver":"[::1]:9870",
             "video_bitrate_mode":"\(mode)","video_quality":"\(tier)",
             "audio_transport":"shared","audio_codec":"pcm16"
            """, transport: transport)
            let rows = video.lines(link: data, showEndpoints: true)
            XCTAssertTrue(rows.profile.contains(title) && rows.profile.contains(mode.uppercased()))
            XCTAssertTrue(rows.route.contains(shared) && rows.route.contains("[fe80::2%4]:55001"))
            let ar = audio.lines(link: data, playback: .init(), showEndpoints: true)
            XCTAssertTrue(ar[0].contains("共享 " + shared))
            XCTAssertTrue(ar[0].contains("未知 → 未知"))
            XCTAssertFalse(ar[0].contains("55001"), "No substitution of a video or control port")
            XCTAssertTrue(ar[1].contains("PCM16") && ar[1].contains("CBR"))
        }
        let legacy = video.lines(link: try link(), showEndpoints: true)
        XCTAssertTrue(legacy.route.contains("未知 → 未知"))
        XCTAssertFalse(legacy.profile.contains("Mbps"))
        for bad in ["private:80", "127.0.0.1:65536", "127.0.0.1:0", "[::]:90", "0.0.0.0:9871",
                    "http://private:123", "10.0.0.1:21/private", "[::1%private]:80", "10.0.0.1\\u0000private:80"] {
            let data = try link("""
            ,"video_sender":"\(bad)","video_receiver":"\(bad)","video_quality":"private","video_bitrate_mode":"private",
            "audio_sender":"\(bad)","audio_receiver":"\(bad)","audio_transport":"private","audio_codec":"private"
            """, transport: "private")
            let rows = video.lines(link: data, showEndpoints: true)
            let ar = audio.lines(link: data, playback: .init(), showEndpoints: true)
            XCTAssertTrue(rows.route.contains("未知 → 未知"), rows.route)
            XCTAssertTrue(ar[0].contains("未知 → 未知"), ar[0])
            XCTAssertFalse((rows.profile + rows.route + ar.joined()).contains("private"))
        }
    }

    func testAirPlayMirrorDistinguishesVideoTCPAndDecodedAudioFromWireRates() {
        var metrics = ReceiverStreamMetrics()
        metrics.video(100, codec: .h264, key: true, pts: 0)
        metrics.audio(176400, rate: 44100)
        let rows = metrics.lines(direct: nil, picture: nil, output: 0)
        XCTAssertTrue(rows[0].contains("视频 TCP") && rows[0].contains("音频 RTP/UDP"))
        XCTAssertTrue(rows.joined().contains("解码后 PCM"))
        XCTAssertFalse(rows.joined().contains("QuickScreen Direct"))
    }

    func testLoopbackMediaSocketsAppearOnlyInActiveDirectDebugAndClearOnStandby() async throws {
        for tcp in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let session = MacReceivingSession(directory: root, display: ReceiverWindow(present: false))
            defer { session.stop(); try? FileManager.default.removeItem(at: root) }
            let receiver = session.service
            var settings = receiver.settings
            settings.debug = false
            settings.muted = true
            settings.showStandby = true
            try receiver.save(settings)
            // Only test the network and overlay here, with no hardware I/O.
            receiver.onVideo = { _, _ in }
            try session.start(host: "127.0.0.1", port: 0)
            let sender = RustCoreCastTransport(forceTcpFallback: tcp)
            let request = CastHandshakeRequest(clientID: "private", clientName: "private", supportedCodecs: [.h264],
                desiredMode: .mirror, width: 1280, height: 720, fps: 30, audioEnabled: true)
            guard case .welcome = try await sender.connect(device: XCTUnwrap(receiver.endpoint), request: request,
                                                           eventHandler: { _ in }) else { return XCTFail("Expected Direct") }
            await sender.sendVideoProfile(.init(tier: .high, targetKbps: 6450, fps: 24))
            await sender.sendVideoFrame(.init(frameID: 8, ptsMs: 1, isKeyFrame: true, isCodecConfig: false,
                                              codec: .h264, annexBData: Data([0,0,0,1,0x65,1])))
            for n in 0..<8 {
                await sender.sendAudioPacket(.init(ptsMs: UInt32(n * 10), payload: Data(count: 1920)))
                try await Task.sleep(for: .milliseconds(10))
            }
            for _ in 0..<50 where !receiver.connected || receiver.linkStats()?.audio_sender == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(session.display.debugText.isEmpty)
            let link = try XCTUnwrap(receiver.linkStats())
            let videoSender = try XCTUnwrap(link.video_sender)
            let audioSender = try XCTUnwrap(link.audio_sender)
            settings.debug = true
            try receiver.save(settings)
            let hud = session.display.debugText
            XCTAssertTrue(hud.contains(tcp ? "视频 TCP/TLS" : "视频 UDP"), hud)
            for value in [videoSender, audioSender, try XCTUnwrap(link.video_receiver), try XCTUnwrap(link.audio_receiver),
                          "高清", "6450 kbps", "24 fps", "ABR", "Opus"] {
                XCTAssertTrue(hud.contains(value), hud)
            }
            XCTAssertFalse(hud.contains("private"))
            settings.debug = false
            try receiver.save(settings)
            XCTAssertTrue(session.display.debugText.isEmpty)
            settings.debug = true
            try receiver.save(settings)
            try await sender.sendSetAudio(enabled: false)
            for _ in 0..<50 where receiver.audioEnabled { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertFalse(receiver.audioEnabled)
            XCTAssertFalse(session.display.debugText.contains("音频通道:"))
            XCTAssertTrue(session.display.debugText.contains(videoSender))
            await sender.disconnect(reason: .userDisconnect)
            for _ in 0..<100 where receiver.connected { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(session.display.debugText.contains("等待投屏"))
            XCTAssertFalse(session.display.debugText.contains(videoSender) || session.display.debugText.contains(audioSender))
        }
    }
}
