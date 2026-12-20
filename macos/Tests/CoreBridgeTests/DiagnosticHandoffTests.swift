import CoreBridge
import Foundation
import QuickScreenKit
@testable import QuickScreenSystem
import XCTest

/// Explicit opt-in only. Shows a silent synthetic test card for about two seconds.
final class DiagnosticHandoffTests: XCTestCase {
    private struct Status: Decodable {
        let device_id: String
        let lan_ip: String
        let control_port: UInt16
        let app_in_foreground: Bool
        let has_first_frame: Bool
        let diagnostics_v1: Bool
        let cast_state: String
    }

    @MainActor
    func testCastPreemptsDiagnosticStream() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["QS_QUALITY_HANDOFF"] == "1", let host = env["QS_QUALITY_TV"] else {
            throw XCTSkip("Requires QS_QUALITY_HANDOFF=1 and an idle QS_QUALITY_TV")
        }
        let url = try XCTUnwrap(URL(string: "http://\(host):9980/api/v1/bootstrap"))
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 3
        let http = URLSession(configuration: config)
        defer { http.invalidateAndCancel() }
        func status() async throws -> Status {
            let (data, response) = try await http.data(from: url)
            guard response.url == url else { throw URLError(.badServerResponse) }
            return try JSONDecoder().decode(Status.self, from: data)
        }
        let s = try await status()
        guard s.lan_ip == host, s.app_in_foreground, s.cast_state == "IDLE", s.diagnostics_v1 else {
            throw XCTSkip("Requires foreground idle receiver with diagnostics enabled")
        }
        let device = DiscoveredDevice(id: s.device_id, roomName: "", host: host, port: s.control_port)
        let quick = try await QualityBridge.check(device, full: false)
        guard !quick.requiresPin && quick.canTest else { throw XCTSkip("Receiver unavailable or requires PIN") }
        let fp = try XCTUnwrap(quick.verifiedFingerprint)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let store = TrustedDeviceCertStore(storageURL: temp)
        _ = store.verifyOrTrust(device: device, fingerprint: fp)
        let sender = RustCoreCastTransport(certStore: store)
        let sample = try QualityBridge.sample()
        var frames: [Data] = []
        var offset = 0
        while offset < sample.count {
            let length = sample[offset..<(offset + 4)].reduce(0) { $0 * 256 + Int($1) }
            offset += 4
            frames.append(sample.subdata(in: offset..<(offset + length)))
            offset += length
        }
        let probe = Task { try await QualityBridge.check(device, full: true, fingerprint: fp) }
        defer { probe.cancel() }
        try await Task.sleep(for: .milliseconds(950))
        let before = try await status()
        guard before.cast_state == "IDLE", before.app_in_foreground, !before.has_first_frame,
              before.device_id == s.device_id else { return XCTFail("TV no longer idle") }
        let during = try await QualityBridge.check(device, full: false, fingerprint: fp)
        guard during.reachable, !during.canTest else { return XCTFail("No active diagnostic to preempt") }
        let request = CastHandshakeRequest(clientID: "synthetic", clientName: "QuickScreen Test",
            supportedCodecs: [.h264], desiredMode: .mirror, width: 1280, height: 720, fps: 30, audioEnabled: false)
        guard case .welcome = try await sender.connect(device: device, request: request, eventHandler: { _ in }) else {
            return XCTFail("Cast not admitted")
        }
        do {
            for (i, data) in frames.enumerated() {
                await sender.sendVideoFrame(EncodedVideoFrame(frameID: UInt32(i + 1), ptsMs: UInt32(i * 1000 / 30),
                    isKeyFrame: i % 15 == 0, isCodecConfig: false, codec: .h264, annexBData: data))
                try await Task.sleep(for: .milliseconds(33))
            }
            let displayed = try await status()
            XCTAssertTrue(displayed.has_first_frame)
            let report = try await probe.value
            XCTAssertNil(report.suggestedHeight)
            XCTAssertFalse(report.reachable)
        } catch {
            await sender.disconnect(reason: .userDisconnect)
            throw error
        }
        await sender.disconnect(reason: .userDisconnect)
        for _ in 0..<20 {
            if try await status().cast_state == "IDLE" { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTFail("Did not return to idle")
    }
}
