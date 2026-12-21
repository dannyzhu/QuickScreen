import Foundation
import CoreBridge
import QuickScreenKit
@testable import QuickScreenSystem
import XCTest

@MainActor final class ReceiverDisplayIntegrationTests: XCTestCase {
    func testDirectReportsCurrentOutputThenOffersRemoteChoicesOnlyWithConsent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = MacReceivingSession(directory: root, display: ReceiverWindow(present: false))
        defer { session.stop(); try? FileManager.default.removeItem(at: root) }
        try session.start(host: "127.0.0.1", port: 0)
        let sender = RustCoreCastTransport()
        let request = CastHandshakeRequest(clientID: "test", clientName: "test", supportedCodecs: [.h264],
            desiredMode: .extend, width: 1920, height: 1080, fps: 60, audioEnabled: false)
        guard case .welcome = try await sender.connect(device: XCTUnwrap(session.service.endpoint),
           request: request, eventHandler: { _ in }) else { return XCTFail("Expected Direct") }
        func snapshot() throws -> DisplayState {
            try JSONDecoder().decode(DisplayState.self, from: XCTUnwrap(sender.displayStateJSON()))
        }
        let first = try snapshot()
        XCTAssertNotNil(first.current)
        XCTAssertTrue(first.choices.isEmpty)
        var settings = session.service.settings
        settings.allowDisplaySelection = true
        try session.service.save(settings)
        for _ in 0..<100 where try snapshot().choices.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let choices = try snapshot().choices
        XCTAssertEqual(choices.count, session.monitors.count)
        if let target = choices.first(where: { $0 != first.current }) {
            try await sender.selectDisplay(id: target.id)
            for _ in 0..<100 where try snapshot().current != target { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(try snapshot().current, target)
            session.refresh()
            XCTAssertEqual(session.displayState.current, target)
            XCTAssertEqual(session.service.settings.outputScreen, "auto")
        }
        settings.allowDisplaySelection = false
        try session.service.save(settings)
        for _ in 0..<100 where try snapshot() != first { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try snapshot(), first)
        await sender.disconnect(reason: .userDisconnect)
    }
}
