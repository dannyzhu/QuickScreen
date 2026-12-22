import AVFoundation
import XCTest
@testable import QuickScreenSystem

@MainActor
final class AirPlayRecoveryTests: XCTestCase {
    private func fixture(_ media: LocalMedia, player: ReceiverPlayer) throws -> AVPlayerItem {
        let body = """
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=320x180
            media.m3u8?private=fixture

            """
        try Data(body.utf8).write(to: media.directory.appendingPathComponent("master.m3u8"))
        let port = UInt16(try XCTUnwrap(media.url.port))
        let url = try XCTUnwrap(URL(string: "http://localhost:\(port)/master.m3u8"))
        XCTAssertTrue(player.playAirPlayPlaylist(url, port: port))
        return try XCTUnwrap(player.player.currentItem)
    }

    func testFCUPFailedRenditionRetriesInSameSessionWithLatestPhoneIntent() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let p = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player: p.player)
        defer { p.stop(); layer.player = nil }
        var starts = 0, ends = 0
        p.onStart = { starts += 1 }
        p.onEnd = { ends += 1 }
        let first = try fixture(media, player: p)
        for _ in 0..<80 where p.heights.isEmpty || p.position < 0.1 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(first.startsOnFirstEligibleVariant)
        p.selectHeight(180)
        p.rate = 1.5
        p.muted = true
        for _ in 0..<2 {
            NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: first)
        }
        try await Task.sleep(for: .milliseconds(60))
        p.pause()
        p.seek(5)
        for _ in 0..<80 where p.player.currentItem === first || !p.isReady || abs(p.position - 5) > 0.2 {
            if !p.isActive { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let second = try XCTUnwrap(p.player.currentItem)
        XCTAssertFalse(first === second)
        XCTAssertFalse(second.startsOnFirstEligibleVariant)
        XCTAssertEqual(second.preferredMaximumResolution.height, 180)
        XCTAssertEqual(p.selectedHeight, 180)
        XCTAssertEqual(p.rate, 1.5)
        XCTAssertTrue(p.muted)
        XCTAssertFalse(p.isPlaying)
        XCTAssertEqual(p.position, 5, accuracy: 0.2)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(ends, 0)
        p.resume()
        for _ in 0..<40 where p.position < 5.2 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(p.position, 5.1)
        NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: second)
        try await Task.sleep(for: .milliseconds(50))
        p.stop()
        try await Task.sleep(for: .milliseconds(1000))
        XCTAssertFalse(p.isActive)
        XCTAssertEqual(ends, 1)
    }
}

extension AirPlayRecoveryTests {
    func testHTTP503RenditionRemovedFromMasterRecoversWithoutEnding() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let p = ReceiverPlayer(allowLoopback: true)
        let layer = AVPlayerLayer(player: p.player)
        defer { p.stop(); layer.player = nil }
        let master = media.directory.appendingPathComponent("master.m3u8")
        let body = """
            #EXTM3U
            #EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=320x180
            pending.m3u8

            """
        try Data(body.utf8).write(to: master)
        let port = UInt16(try XCTUnwrap(media.url.port))
        let url = try XCTUnwrap(URL(string: "http://localhost:\(port)/master.m3u8"))
        var ends = 0
        p.onEnd = { ends += 1 }
        XCTAssertTrue(p.playAirPlayPlaylist(url, port: port))
        let seen = media.directory.appendingPathComponent("pending-seen").path
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: seen) {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: seen))
        try Data(body.replacingOccurrences(of: "pending", with: "media").utf8).write(to: master, options: .atomic)
        for _ in 0..<100 where p.position < 0.2 && p.isActive { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(p.position, 0.1)
        XCTAssertEqual(ends, 0)
    }

    func testStartupHUDAndContinuousOutputSurviveRecovery() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let p = ReceiverPlayer(allowLoopback: true)
        let output = ReceiverWindow(present: false)
        p.onStart = { [weak p] in if let p { output.showMedia(p, fullscreen: false) } }
        defer { p.stop(); output.hide() }
        let first = try fixture(media, player: p)
        let window = try XCTUnwrap(output.window)
        let view = try XCTUnwrap(window.contentView)
        window.setFrameOrigin(NSPoint(x: -50000, y: -50000))
        window.orderBack(nil)
        view.layoutSubtreeIfNeeded()
        for _ in 0..<80 where output.pictureSize == nil || p.position < 0.3 {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(output.pictureSize)
        let line = try XCTUnwrap(p.startupHUD)
        for field in ["清单", "首分片", "解码", "显示", "估算", "ms"] { XCTAssertTrue(line.contains(field), line) }
        if #available(macOS 15, *) {
            XCTAssertTrue(line.contains("FCUP 137 ms"), line)
            XCTAssertFalse(line.contains("—"), line)
        } else {
            XCTAssertTrue(line.contains("清单 —") && line.contains("首分片 —"), line)
        }
        let text = ReceiverHUD.text(Array(repeating: "设备", count: 7) + p.mediaHUD(source: "AirPlay"), startup: line)
        XCTAssertTrue(text.contains("起播累计: " + line))
        XCTAssertFalse(text.contains("音频通道"))
        XCTAssertFalse(line.contains("private") || line.contains("fixture") || line.contains("http"))
        NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: first)
        for _ in 0..<80 where p.player.currentItem === first || !p.isReady || p.position < 0.8 {
            try await Task.sleep(for: .milliseconds(50))
        }
        let second = try XCTUnwrap(p.player.currentItem)
        XCTAssertFalse(first === second)
        XCTAssertTrue(window.contentView === view)
        XCTAssertTrue(second.outputs.contains { $0 is AVPlayerItemVideoOutput })
        XCTAssertFalse(first.outputs.contains { $0 is AVPlayerItemVideoOutput })
        let updated = try XCTUnwrap(p.startupHUD)
        XCTAssertTrue(updated.contains("回退 1"), updated)
        p.stop()
        XCTAssertTrue(p.mediaHUD(source: "AirPlay").isEmpty)
        XCTAssertNil(p.startupHUD)
    }
}

extension AirPlayRecoveryTests {
    func testRecoveryIsBoundedAndDoesNotRestartAfterNaturalEndOrReplacement() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let p = ReceiverPlayer(allowLoopback: true)
        defer { p.stop() }
        var item = try fixture(media, player: p)
        var ends = 0
        p.onEnd = { ends += 1 }
        for attempt in 1...3 {
            NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: item)
            for _ in 0..<40 where p.player.currentItem === item {
                try await Task.sleep(for: .milliseconds(50))
            }
            if attempt < 3 {
                item = try XCTUnwrap(p.player.currentItem)
                XCTAssertTrue(p.startupHUD?.contains("回退 \(attempt)") == true)
            }
        }
        XCTAssertFalse(p.isActive)
        XCTAssertEqual(ends, 1)

        item = try fixture(media, player: p)
        XCTAssertTrue(p.startupHUD?.contains("回退 0") == true)
        NotificationCenter.default.post(name: .AVPlayerItemDidPlayToEndTime, object: item)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(p.isActive)
        XCTAssertEqual(ends, 2)

        item = try fixture(media, player: p)
        NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: item)
        try await Task.sleep(for: .milliseconds(50))
        p.play(media.url)
        let replacement = try XCTUnwrap(p.player.currentItem)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(p.player.currentItem === replacement)
        XCTAssertFalse(p.isFCUP)
        NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: replacement)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(p.isActive)
    }
}
