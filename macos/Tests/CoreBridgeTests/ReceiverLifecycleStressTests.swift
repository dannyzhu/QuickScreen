import AppKit
import CoreBridge
import QuickScreenKit
@testable import QuickScreenSystem
import XCTest

/// QS_RECEIVER_STRESS=1 swift test --filter ReceiverLifecycleStressTests
/// Real Direct transport and rendering on loopback. No desktop capture, audio or visible Space.
@MainActor
final class ReceiverLifecycleStressTests: XCTestCase {
    private func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    private func report(_ label: String, _ values: [UInt64]) {
        let sorted = values.sorted()
        guard let last = sorted.last else { return }
        func ms(_ ns: UInt64) -> String { String(format: "%.2f", Double(ns) / 1e6) }
        print("[receiver stress] \(label) n=\(sorted.count) p50=\(ms(sorted[(sorted.count - 1) / 2]))ms " +
            "p95=\(ms(sorted[(sorted.count * 95 - 1) / 100]))ms max=\(ms(last))ms")
    }

    func testOneHundredSyntheticCastsAndColdReceiverRestart() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QS_RECEIVER_STRESS"] == "1")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let accessUnits = try QualityBridge.sample()
        let size = accessUnits.prefix(4).reduce(0) { $0 * 256 + Int($1) }
        guard size > 0, accessUnits.count >= 4 + size else { return XCTFail("Missing AVC key frame") }
        let frame = EncodedVideoFrame(frameID: 1, ptsMs: 0, isKeyFrame: true,
            isCodecConfig: false, codec: .h264, annexBData: accessUnits.subdata(in: 4..<(4 + size)))
        let started = now()
        var handshake = [UInt64](), firstPicture = [UInt64](), cleared = [UInt64]()
        var identity: String?
        for batch in 0..<2 {
            let display = ReceiverWindow(present: false)
            let session = MacReceivingSession(directory: directory, display: display)
            defer { session.stop() }
            XCTAssertFalse(session.enabled)
            XCTAssertNil(display.window)
            try session.start(host: "127.0.0.1", port: 0)
            let target = try XCTUnwrap(session.service.endpoint)
            if let identity { XCTAssertEqual(target.id, identity) }
            identity = target.id
            for i in (batch * 50)..<((batch + 1) * 50) {
                let mode = CastMode.allCases[i % 3]
                var config = session.service.settings
                config.presentation = ["silent", "fullscreen", "standby"][(i / 3) % 3]
                try session.service.save(config)
                let standby = config.presentation == "standby"
                let original = display.window
                XCTAssertEqual(original != nil, standby, "cycle \(i)")
                let sender = RustCoreCastTransport(forceTcpFallback: i % 2 == 0)
                let request = CastHandshakeRequest(clientID: "synthetic", clientName: "Synthetic",
                    supportedCodecs: [.h264], desiredMode: mode, width: 1280, height: 720, fps: 30, audioEnabled: false)
                let start = now()
                guard case .welcome = try await sender.connect(device: target, request: request, eventHandler: { _ in })
                else { return XCTFail("Handshake failed in cycle \(i)") }
                handshake.append(now() - start)
                await sender.sendVideoFrame(frame)
                for _ in 0..<500 where session.frameCount == 0 { try await Task.sleep(for: .milliseconds(4)) }
                guard session.frameCount > 0, let surface = display.window else {
                    await sender.disconnect(reason: .userDisconnect)
                    return XCTFail("No first frame in cycle \(i), \(mode), \(config.presentation)")
                }
                firstPicture.append(now() - start)
                XCTAssertFalse(surface.isVisible)
                XCTAssertEqual(session.service.mode, mode.rawValue)
                XCTAssertEqual(display.pictureSize, NSSize(width: 1280, height: 720))
                if standby { XCTAssertTrue(original === surface) }
                let end = now()
                await sender.disconnect(reason: .userDisconnect)
                for _ in 0..<500 where session.service.connected { try await Task.sleep(for: .milliseconds(4)) }
                guard !session.service.connected else { return XCTFail("Still casting in cycle \(i)") }
                cleared.append(now() - end)
                XCTAssertEqual(session.frameCount, 0)
                XCTAssertTrue(session.source.isEmpty)
                XCTAssertNil(display.pictureSize)
                if standby { XCTAssertTrue(original === display.window) }
                else { XCTAssertNil(display.window) }
            }
        }
        report("handshake", handshake)
        report("connect-to-first-frame-submission", firstPicture)
        report("disconnect-to-clear", cleared)
        report("100 cycles including receiver restart", [now() - started])
        XCTAssertEqual(cleared.count, 100)
    }
}
