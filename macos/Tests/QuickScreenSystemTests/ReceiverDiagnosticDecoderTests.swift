import Foundation
import QuickScreenSystem
import XCTest

@MainActor
final class ReceiverDiagnosticDecoderTests: XCTestCase {
    func testRevokingInFlightPreflightStopsDiagnosticsWithoutAdmittingCast() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let receiver = MacReceiver(directory: directory)
        defer { receiver.stop() }
        var starts = 0
        var pictures = 0
        var audio = 0
        receiver.onStart = { starts += 1 }
        receiver.onVideo = { _, _ in pictures += 1 }
        receiver.onAudio = { _ in audio += 1 }
        try receiver.start(host: "127.0.0.1", port: 0)
        var settings = receiver.settings
        settings.diagnostics = true
        try receiver.save(settings)
        let target = try XCTUnwrap(receiver.endpoint)
        let quick = try await QualityBridge.check(target, full: false)
        XCTAssertTrue(quick.canTest)
        XCTAssertTrue(quick.detail.contains("离屏"), quick.detail)
        let fp = try XCTUnwrap(quick.verifiedFingerprint)
        let full = Task { try await QualityBridge.check(target, full: true, fingerprint: fp) }
        defer { full.cancel() }
        // Wait until the receiver has actually granted the test. Issuing a
        // second quick check observes the existing exclusive diagnostic lease.
        var busy = false
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(100))
            let status = try await QualityBridge.check(target, full: false)
            if !status.canTest && status.reachable { busy = true; break }
        }
        XCTAssertTrue(busy)
        settings.diagnostics = false
        try receiver.save(settings)
        let revoked = try await full.value
        XCTAssertFalse(revoked.detail.contains("60/60"))
        XCTAssertNil(revoked.suggestedHeight)
        let disabled = try await QualityBridge.check(target, full: false)
        XCTAssertFalse(disabled.canTest)
        XCTAssertTrue(disabled.reachable)
        XCTAssertFalse(receiver.connected)
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(pictures, 0)
        XCTAssertEqual(audio, 0)
    }
}
