import CoreBridge
import QuickScreenKit
import XCTest

@MainActor final class DirectVideoProfileTests: XCTestCase {
    func testProfileReachesDirectStatsEvenWhenDesktopIsStatic() async throws {
        for tcp in [false, true] {
            let receiver = try RustCoreLoopbackReceiver()
            defer { receiver.stop() }
            let sender = RustCoreCastTransport(forceTcpFallback: tcp)
            let device = DiscoveredDevice(id: "profile", roomName: "Test", host: "127.0.0.1", port: receiver.tcpPort)
            let request = CastHandshakeRequest(clientID: "test", clientName: "test", supportedCodecs: [.h264],
                desiredMode: .mirror, width: 1280, height: 720, fps: 30, audioEnabled: false)
            guard case .welcome = try await sender.connect(device: device, request: request, eventHandler: { _ in })
            else { return XCTFail("Expected Direct") }
            let control: any CastTransporting = sender
            for tier in StreamQualityTier.allCases {
                let profile = DirectVideoProfile(tier: tier, targetKbps: 6450, fps: 24)
                await control.sendVideoProfile(profile)
                _ = try sender.pingRttMicroseconds()
                let stats = try XCTUnwrap(receiver.linkStats())
                XCTAssertEqual(stats.video_quality, profile.quality)
                XCTAssertEqual(stats.video_bitrate_mode, "abr")
                XCTAssertEqual(stats.video_target_kbps, 6450)
                XCTAssertEqual(stats.video_fps, 24)
            }
            await sender.disconnect(reason: .userDisconnect)
        }
    }
}
