import AppKit
import QuickScreenKit
@testable import QuickScreenSystem
import XCTest

final class ReceiverDisplayTests: XCTestCase {
    func testAirPlayFollowsPhysicalDisplayWithConservativeAutomaticLimits() {
        var prefs = MacReceiver.Settings()
        func mode(_ target: DisplayTarget?, hevc: Bool = true) -> AirPlayMirrorMode {
            .resolve(prefs, target: target, hardwareHEVC: hevc)
        }
        XCTAssertEqual(mode(studio.target), .init(width: 3840, height: 2160, fps: 60))
        XCTAssertEqual(mode(nil), .init(width: 1920, height: 1080, fps: 60))
        XCTAssertEqual(mode(wide.target), .init(width: 3440, height: 1440, fps: 60))
        prefs.airPlayFPS = "30"
        XCTAssertEqual(mode(studio.target), .init(width: 3840, height: 2160, fps: 30))
        prefs.airPlayFPS = "auto"
        prefs.airPlayResolution = "5k"
        XCTAssertEqual(mode(studio.target), .init(width: 5120, height: 2880, fps: 30))
        prefs.airPlayFPS = "60"
        XCTAssertEqual(mode(studio.target), .init(width: 5120, height: 2880, fps: 60))
        XCTAssertEqual(mode(studio.target, hevc: false), .init(width: 1920, height: 1080, fps: 60))
        XCTAssertEqual(mode(.init(hint: "3840x2160@30")), .init(width: 3840, height: 2160, fps: 30))
        XCTAssertEqual(mode(.init(hint: "2560x1440@60")), .init(width: 2560, height: 1440, fps: 60))
        prefs.airPlayResolution = "2k"
        XCTAssertEqual(mode(studio.target), .init(width: 2560, height: 1440, fps: 60))
        prefs.airPlayResolution = "4k"
        XCTAssertEqual(mode(.init(hint: "2880x5120@60")), .init(width: 2160, height: 3840, fps: 60))
        XCTAssertEqual(mode(.init(hint: "3456x2234@120")), .init(width: 3340, height: 2160, fps: 60))
        prefs.airPlayResolution = "1080p"
        prefs.airPlayFPS = "30"
        XCTAssertEqual(mode(studio.target), .init(width: 1920, height: 1080, fps: 30))
    }

    private let studio = ReceiverMonitor(number: 21, name: "Private", frame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
        target: DisplayTarget(id: "studio", width: 5120, height: 2880, logicalWidth: 2560, logicalHeight: 1440, hz: 60))
    private let wide = ReceiverMonitor(number: 22, name: "Private", frame: CGRect(x: 2560, y: 0, width: 3440, height: 1440),
        target: DisplayTarget(id: "wide", width: 3440, height: 1440, logicalWidth: 3440, logicalHeight: 1440, hz: 100))

    func testAutoSelectsLargestOverlapAndHoldsThePhysicalModeUntilFullscreen() {
        var route = ReceiverDisplayRoute()
        route.update([studio, wide], window: CGRect(x: 2500, y: 130, width: 300, height: 200))
        XCTAssertEqual(route.state.current, wide.target)
        XCTAssertEqual(route.state.choices, [])
        route.casting = true
        let pip = CGRect(x: 0, y: 0, width: 400, height: 225)
        route.update([studio, wide], window: pip)
        XCTAssertEqual(route.state.current, wide.target)
        route.update([studio, wide], window: studio.frame, enteredFullscreen: true)
        XCTAssertEqual(route.state.current, studio.target)
        route.update([studio, wide], window: wide.frame)
        XCTAssertEqual(route.state.current, studio.target)
    }
}
extension ReceiverDisplayTests {
    func testPinnedLossNeverRedirectsToAnotherMonitorEvenAfterModeChange() {
        var route = ReceiverDisplayRoute()
        route.preference = studio.id
        route.update([wide, studio], window: wide.frame)
        XCTAssertEqual(route.state.current, studio.target)
        route.casting = true
        route.update([wide], window: wide.frame, enteredFullscreen: true)
        XCTAssertNil(route.state.current)
        let rotated = ReceiverMonitor(number: 30, name: "Private", frame: studio.frame,
            target: DisplayTarget(id: "studio", width: 2880, height: 5120, logicalWidth: 1440, logicalHeight: 2560, hz: 60))
        route.update([wide, rotated], window: wide.frame)
        XCTAssertEqual(route.state.current, rotated.target)
        route.preference = "primary"
        route.update([wide, rotated], window: studio.frame)
        XCTAssertEqual(route.state.current, wide.target)
    }
}
extension ReceiverDisplayTests {
    func testRemoteSelectionIsExplicitlyAuthorizedAndSessionOnly() throws {
        var route = ReceiverDisplayRoute()
        route.casting = true
        route.preference = studio.id
        route.update([studio, wide], window: nil)
        XCTAssertFalse(route.select(wide.id))
        route.allowed = true
        XCTAssertFalse(route.select("made-up"))
        XCTAssertTrue(route.select(wide.id))
        route.update([studio, wide], window: studio.frame)
        XCTAssertEqual(route.state.current, wide.target)
        XCTAssertEqual(route.state.choices, [studio.target, wide.target])
        let payload = try JSONEncoder().encode(route.state)
        XCTAssertFalse(String(decoding: payload, as: UTF8.self).contains("Private"))
        route.allowed = false
        route.update([studio, wide], window: wide.frame)
        XCTAssertEqual(route.state.current, studio.target)
        XCTAssertEqual(route.state.choices, [])
        route.allowed = true
        XCTAssertTrue(route.select(wide.id))
        route.casting = false
        route.update([studio, wide], window: wide.frame)
        XCTAssertEqual(route.state.current, studio.target)
        XCTAssertFalse(route.select(wide.id))
    }
}
extension ReceiverDisplayTests {
    @MainActor func testBootstrapIsAnonymousAndNeverReportsWindowOrPiPSize() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = MacReceivingSession(directory: dir, display: ReceiverWindow(present: false))
        defer { session.stop(); try? FileManager.default.removeItem(at: dir) }
        var settings = session.service.settings
        XCTAssertFalse(settings.allowDisplaySelection)
        XCTAssertEqual(settings.outputScreen, "auto")
        let monitor = try XCTUnwrap(session.monitors.first)
        settings.outputScreen = monitor.id
        settings.allowDisplaySelection = true
        settings.showStandby = true
        try session.service.save(settings)
        try session.start(host: "127.0.0.1", port: 0)
        let d = try XCTUnwrap(session.service.endpoint)
        let expected = monitor.target
        let hint = "\(expected.width)x\(expected.height)@\(expected.hz)"
        XCTAssertEqual(d.displayPixels, hint)
        XCTAssertEqual(session.displayState.current, expected)
        XCTAssertEqual(session.displayState.choices.count, session.monitors.count)
        session.display.pictureInPicture = true
        XCTAssertEqual(session.displayState.current, expected)
        let address = try XCTUnwrap(URL(string: "http://127.0.0.1:\(try XCTUnwrap(d.webPort))/api/v1/bootstrap"))
        let (data, _) = try await URLSession.shared.data(from: address)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["display_px"] as? String, hint)
        XCTAssertNil(json["choices"])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(monitor.id))
        XCTAssertEqual(MacReceiver(directory: dir).settings.outputScreen, monitor.id)
        settings.allowDisplaySelection = false
        try session.service.save(settings)
        XCTAssertTrue(session.displayState.choices.isEmpty)
    }
}
extension ReceiverDisplayTests {
    @MainActor func testWindowCrossingKeepsModeUntilFullscreenThenRestoresPinnedOutputAfterLoss() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let output = ReceiverWindow(present: false)
        let session = MacReceivingSession(directory: dir, display: output)
        defer { session.stop(); try? FileManager.default.removeItem(at: dir) }
        let screens = session.monitors
        guard screens.count >= 2 else { throw XCTSkip("Two physical displays required") }
        let a = screens[0], b = screens[1]
        var settings = session.service.settings
        settings.showStandby = true
        try session.service.save(settings)
        try session.start(host: "127.0.0.1", port: 0)
        session.service.onStart?()
        let w = try XCTUnwrap(output.window)
        w.setFrameOrigin(NSPoint(x: b.frame.midX - 200, y: b.frame.midY - 150))
        output.windowDidChangeScreen(Notification(name: NSWindow.didChangeScreenNotification, object: w))
        XCTAssertEqual(session.displayState.current, a.target)
        output.windowWillEnterFullScreen(Notification(name: NSWindow.willEnterFullScreenNotification, object: w))
        output.windowDidEnterFullScreen(Notification(name: NSWindow.didEnterFullScreenNotification, object: w))
        try await Task.sleep(for: .milliseconds(1150))
        XCTAssertEqual(session.displayState.current, b.target)
        settings.outputScreen = a.id
        try session.service.save(settings)
        XCTAssertEqual(session.displayState.current, a.target)
        session.readMonitors = { [b] }
        session.refresh()
        XCTAssertNil(session.displayState.current)
        XCTAssertTrue(output.screenUnavailable)
        XCTAssertNil(output.window)
        session.readMonitors = { screens }
        session.refresh()
        XCTAssertFalse(output.screenUnavailable)
        XCTAssertEqual(session.displayState.current, a.target)
        session.endSession()
        XCTAssertTrue(output.showingStandby)
    }
}
extension ReceiverDisplayTests {
    @MainActor func testAutoRestoresAcceptedMonitorAcrossSilentRestart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = MacReceivingSession(directory: dir, display: ReceiverWindow(present: false))
        let screens = session.monitors
        guard screens.count > 1 else { throw XCTSkip("Two physical displays required") }
        session.readMonitors = { Array(screens.reversed()) }
        var settings = session.service.settings
        settings.showStandby = true
        try session.service.save(settings)
        try session.start(host: "127.0.0.1", port: 0)
        let window = try XCTUnwrap(session.display.window)
        let b = screens[1]
        window.setFrameOrigin(NSPoint(x: b.frame.midX - 200, y: b.frame.midY - 150))
        session.refresh()
        XCTAssertEqual(session.displayState.current, b.target)
        settings.showStandby = false
        try session.service.save(settings)
        session.stop()
        let next = MacReceivingSession(directory: dir, display: ReceiverWindow(present: false))
        XCTAssertEqual(next.displayState.current, b.target)
        XCTAssertEqual(next.service.settings.outputScreen, "auto")
        XCTAssertNil(next.display.window)
    }
}
