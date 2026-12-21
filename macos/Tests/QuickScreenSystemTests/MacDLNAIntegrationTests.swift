import AVFoundation
import AppKit
import QuickScreenSystem
import XCTest

final class MacDLNAIntegrationTests: XCTestCase {
    @MainActor
    func testSessionPlaysThenStopsAndReleasesDLNAWhenPINEnabled() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["QS_LAN_TEST"] == "1", env["QS_TEST_DLNA_SESSION"] == "1" else {
            throw XCTSkip("LAN test requires QS_LAN_TEST=1 and QS_TEST_DLNA_SESSION=1")
        }
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let s = MacReceivingSession(directory: root, display: ReceiverWindow(present: false))
        defer { s.stop() }
        var config = s.service.settings
        config.name = "QuickScreen DLNA Test"
        config.presentation = "silent"
        config.airPlay = false
        config.dlna = true
        config.volume = 61
        try s.service.save(config)
        try s.start()
        let ip = try XCTUnwrap(s.dlna.controlURL?.host)
        XCTAssertTrue(s.dlnaReady)
        XCTAssertFalse(s.airReady)
        XCTAssertNil(s.display.window)
        let media = try LocalMedia(host: ip)
        defer { media.finish() }
        func play() async throws {
            _ = try await soap(s.dlna, "SetAVTransportURI", "<CurrentURI>\(media.url.absoluteString)</CurrentURI>")
            _ = try await soap(s.dlna, "Play", "<Speed>1</Speed>")
            for _ in 0..<80 where s.player.position == 0 { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertGreaterThan(s.player.position, 0)
            XCTAssertEqual(s.source, "DLNA")
            XCTAssertTrue(s.service.busy)
            XCTAssertTrue(s.player.isActive)
            XCTAssertNotNil(s.display.window)
        }
        try await play()
        XCTAssertEqual(s.player.volume, 0.61, accuracy: 0.01)
        _ = try await soap(s.dlna, "SetVolume", "<DesiredVolume>25</DesiredVolume>", service: "RenderingControl")
        XCTAssertEqual(s.player.volume, 0.25, accuracy: 0.01)
        config.debug = true
        try s.service.save(config)
        XCTAssertEqual(s.player.volume, 0.25, accuracy: 0.01)
        XCTAssertTrue(s.display.debugText.contains("DLNA 视频投屏"))
        XCTAssertTrue(s.display.debugText.contains("传输统计:"))
        XCTAssertFalse(s.display.debugText.contains(media.url.absoluteString))
        _ = try await soap(s.dlna, "Stop")
        XCTAssertTrue(s.display.debugText.isEmpty)
        XCTAssertFalse(s.service.busy)
        XCTAssertFalse(s.player.isActive)
        XCTAssertEqual(s.source, "")
        XCTAssertNil(s.display.window)
        XCTAssertTrue(s.dlnaReady)
        try await play()
        config.pin = "1234"
        try s.service.save(config)
        XCTAssertTrue(s.enabled)
        XCTAssertFalse(s.dlnaReady)
        XCTAssertNil(s.dlna.controlURL)
        XCTAssertFalse(s.player.isActive)
        XCTAssertNil(s.display.window)
        XCTAssertFalse(s.service.busy)
        XCTAssertEqual(s.source, "")
    }
}
