import AVFoundation
import XCTest
@testable import QuickScreenSystem

@MainActor
final class ReceiverMediaMetricsTests: XCTestCase {
    func testLocalHLSReportsOnlyNumbersAndKnownLabelsAndResetsOnStop() async throws {
        let clip = try LocalMedia()
        defer { clip.finish() }
        let master = """
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=320x180,CODECS="avc1.42C00D"
            media.m3u8?private=fixture

            """
        try Data(master.utf8).write(to: clip.directory.appendingPathComponent("private.m3u8"))
        let address = clip.url.deletingLastPathComponent().appendingPathComponent("private.m3u8")
        let p = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player: p.player)
        defer { p.stop(); layer.player = nil }
        XCTAssertTrue(p.mediaHUD(source: "AirPlay").isEmpty)
        p.play(address)
        _ = p.mediaHUD(source: "AirPlay")
        for _ in 0..<80 where p.position < 0.6 || p.heights.isEmpty || !layer.isReadyForDisplay {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertGreaterThan(p.position, 0.5)
        let values = p.mediaHUD(source: "AirPlay")
        guard values.count == 6 else { return XCTFail("Expected six media rows") }
        XCTAssertTrue(values[0].contains("AirPlay") && values[0].contains("HLS · 入口 HTTP"))
        XCTAssertTrue(values[1].contains("320×180") && values[1].contains("H.264"))
        XCTAssertTrue(values[1].contains("fps") && values[1].contains("丢帧") && values[1].contains("缓冲"))
        XCTAssertTrue(values[2].contains("H.264") && values[2].contains("180p"))
        XCTAssertTrue(values[3].contains("带宽") && values[3].contains("码率"))
        XCTAssertTrue(values[4].contains("RTT") && values[4].contains("抖动"))
        XCTAssertTrue(values[5].contains("请求") && values[5].contains("停顿"))
        for forbidden in ["private", "fixture", "127.0.0.1", "http://", "m3u8"] {
            XCTAssertFalse(values.joined().contains(forbidden))
        }
        XCTAssertEqual(values, p.mediaHUD(source: "AirPlay"))
        p.pause()
        XCTAssertTrue(p.mediaHUD(source: "AirPlay")[0].contains("暂停"))
        p.stop()
        XCTAssertTrue(p.mediaHUD(source: "AirPlay").isEmpty)
    }

    func testMediaHUDNeverLabelsRelayOrControlEndpointAsMediaSocket() {
        XCTAssertEqual(ReceiverMediaMetrics.delivery(hls: true, helper: true, scheme: "http"), "HLS · FCUP 转交")
        XCTAssertEqual(ReceiverMediaMetrics.delivery(hls: true, helper: false, scheme: "HTTPS"), "HLS · 入口 HTTPS")
        XCTAssertEqual(ReceiverMediaMetrics.delivery(hls: false, helper: false, scheme: "http"), "入口 HTTP")
        XCTAssertEqual(ReceiverMediaMetrics.delivery(hls: true, helper: false, scheme: "private://secret"), "HLS")
        XCTAssertEqual(ReceiverMediaMetrics.delivery(hls: false, helper: false, scheme: nil), "协议未知")
    }

    func testMediaBitratesDistinguishAdvertisedAndObservedAndAvoidInventingAudioForMuxedStreams() {
        let split = ReceiverMediaMetrics.rateLine(advertised: 5_000_000, video: 4_000_000, audio: 128_000,
                                                 current: 6_000_000, bandwidth: 8_000_000)
        for part in ["标称码率 5.0 Mbps", "视频均值 4.0 Mbps", "音频均值 128 kbps", "实时拉流 6.0 Mbps", "带宽 8.0 Mbps"] {
            XCTAssertTrue(split.contains(part), split)
        }
        let muxed = ReceiverMediaMetrics.rateLine(advertised: nil, video: 4_000_000, audio: -1, current: 0, bandwidth: .nan)
        XCTAssertTrue(muxed.contains("媒体均值 4.0 Mbps") && muxed.contains("实时拉流 0.0 Mbps"))
        XCTAssertFalse(muxed.contains("视频均值") || muxed.contains("音频均值") || muxed.contains("nan"))
    }

    func testQualityDoesNotReportExcellentForStallsOrMissingCounters() {
        XCTAssertEqual(ReceiverMediaMetrics.quality(drops: nil, buffering: false), "—")
        XCTAssertEqual(ReceiverMediaMetrics.quality(drops: 0, buffering: false), "优秀")
        XCTAssertEqual(ReceiverMediaMetrics.quality(drops: 3, buffering: false), "良好")
        XCTAssertEqual(ReceiverMediaMetrics.quality(drops: 11, buffering: false), "一般")
        XCTAssertEqual(ReceiverMediaMetrics.quality(drops: 0, buffering: true), "较差")
    }

    func testCountersRejectUnknownValuesAndHandleAdaptiveSwitch() {
        var counters = MediaTransferWindow()
        let initial = counters.sample([.init(bytes: 1000, requests: 2, dropped: 3, stalls: 0)], at: 1)
        XCTAssertNil(initial.bitsPerSecond)
        XCTAssertNil(initial.newDrops)
        let second = counters.sample([.init(bytes: 1000, requests: 2, dropped: 3, stalls: 0),
                                      .init(bytes: 250000, requests: 2, dropped: 1, stalls: 1)], at: 3)
        XCTAssertEqual(second.bitsPerSecond, 1_000_000)
        XCTAssertEqual(second.newDrops, 1)
        XCTAssertEqual(second.dropped, 4)
        XCTAssertEqual(second.requests, 4)
        XCTAssertEqual(second.stalls, 1)
        let reset = counters.sample([.init(bytes: 1000, requests: 1, dropped: 0, stalls: 0)], at: 4)
        XCTAssertNil(reset.bitsPerSecond)
        XCTAssertNil(reset.newDrops)
        let unknown = counters.sample([.init(bytes: -1, requests: -1, dropped: -1, stalls: -1)], at: 5)
        XCTAssertNil(unknown.bitsPerSecond)
        XCTAssertNil(unknown.dropped)
        XCTAssertNil(unknown.requests)
        XCTAssertNil(unknown.stalls)
    }

    func testSingleMediaDLNAHLSWithoutMasterFindsActiveVideoFormat() async throws {
        let clip = try LocalMedia()
        defer { clip.finish() }
        let p = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player: p.player)
        defer { p.stop(); layer.player = nil }
        p.play(clip.url)
        for _ in 0..<80 where p.position < 0.4 || !layer.isReadyForDisplay {
            try await Task.sleep(for: .milliseconds(100))
        }
        let initial = p.mediaHUD(source: "DLNA")
        XCTAssertEqual(initial.count, 6)
        try await Task.sleep(for: .milliseconds(1200))
        let rows = p.mediaHUD(source: "DLNA")
        guard rows.count == 6 else { return XCTFail("Missing rows") }
        XCTAssertTrue(rows[0].contains("DLNA") && rows[0].contains("入口 HTTP"))
        XCTAssertTrue(rows[1].contains("H.264") && rows[1].contains("累计"))
        XCTAssertTrue(rows[3].contains("实时拉流"))
        XCTAssertTrue(rows[5].contains("已收"))
        XCTAssertFalse(rows.joined().contains("127.0.0.1"))
    }
}

extension ReceiverMediaMetricsTests {
    func testPresentationOffsetAndJitterUseItemTimeAndDiscardSeekOutliers() {
        let stats = ReceiverMediaMetrics()
        XCTAssertNil(stats.offsetMS)
        stats.presented(target: 10.013, actual: 10)
        stats.presented(target: 10.051, actual: 10.04)
        XCTAssertEqual(stats.offsetMS ?? -1, 12, accuracy: 0.01)
        XCTAssertEqual(stats.jitterMS ?? -1, 2, accuracy: 0.01)
        stats.presented(target: 55, actual: 12)
        stats.presented(target: .nan, actual: 2)
        XCTAssertNil(stats.offsetMS)
        XCTAssertNil(stats.jitterMS)
    }
}
