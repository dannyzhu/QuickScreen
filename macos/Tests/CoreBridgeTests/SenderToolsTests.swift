import CoreBridge
import QuickScreenKit
import XCTest
@testable import QuickScreenSystem

@MainActor final class SenderToolsTests: XCTestCase {
    private let a = DiscoveredDevice(id: "a", roomName: "", host: "192.168.0.1")
    private let b = DiscoveredDevice(id: "b", roomName: "", host: "192.168.0.2")

    nonisolated private static func report(_ id: String, full: Bool = false, mismatch: Bool = false) -> QualityReport {
        QualityReport(
            summary: id, detail: "", suggestedHeight: full ? 1080 : nil, suggestedFps: full ? 30 : nil,
            canTest: !mismatch, requiresPin: false, identityMismatch: mismatch, localOnly: false,
            reachable: !mismatch, verifiedFingerprint: mismatch ? nil : "fp-" + id
        )
    }

    private func rig(_ performCheck: @escaping SenderTools.Check = { device, full, _, _ in
        SenderToolsTests.report(device.id, full: full)
    }) -> (SenderTools, CastController, EncoderPreferences) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let certs = TrustedDeviceCertStore(storageURL: url.appendingPathComponent("certs"))
        let encoder = EncoderPreferences()
        let controller = CastController(
            virtualDisplay: VirtualDisplayManager(),
            screenCapturer: ScreenCaptureEngine(),
            audioCapturer: SystemAudioTapEngine(),
            transport: RustCoreCastTransport()
        )
        let sender = SenderTools(controller: controller, certs: certs, encoder: encoder,
                                 preferences: DevicePreferences(url: url.appendingPathComponent("prefs")),
                                 performCheck: performCheck)
        return (sender, controller, encoder)
    }

    func testSwitchTargetCancelsLateResultAndBusyReceiverRejectsFull() async throws {
        let gate = AsyncStream<CheckedContinuation<QualityReport, Never>>.makeStream()
        let (sender, controller, _) = rig { device, full, _, _ in
            if device.id == "a" { return await withCheckedContinuation { gate.continuation.yield($0) } }
            return Self.report(device.id, full: full)
        }
        sender.select(a)
        let first = try XCTUnwrap(sender.check)
        var events = gate.stream.makeAsyncIterator()
        let delayed = await events.next()
        var busy = b
        busy.isBusy = true
        sender.select(busy)
        await sender.check?.value
        delayed?.resume(returning: Self.report("a"))
        await first.value
        XCTAssertTrue(first.isCancelled)
        XCTAssertEqual(sender.report?.summary, "b")
        sender.run(full: true)
        XCTAssertFalse(sender.running)
        XCTAssertEqual(controller.state, .idle)
    }

    func testSavedSelectionOneTimeAdviceAndReapplyAfterIPChange() async {
        let (sender, controller, encoder) = rig()
        sender.select(a)
        await sender.check?.value
        controller.selectedPreset = .uhd4KHiDPI
        controller.selectedMode = .extend
        sender.automatic = false
        sender.fixedFPS = 24
        sender.save()
        sender.run(full: true)
        await sender.check?.value
        XCTAssertEqual(controller.selectedPreset, .uhd4KHiDPI)
        XCTAssertEqual(encoder.fps, 24)
        sender.useRecommendation(save: false)
        XCTAssertEqual(controller.selectedPreset, .hd1080p60)
        XCTAssertEqual(encoder.fps, 30)
        XCTAssertEqual(controller.state, .idle)
        sender.ended()
        XCTAssertEqual(controller.selectedPreset, .uhd4KHiDPI)
        XCTAssertEqual(encoder.fps, 24)
        sender.select(b)
        await sender.check?.value
        controller.selectedMode = .appWindow
        controller.selectedWindowID = 123
        sender.automatic = true
        sender.save()
        var moved = a
        moved.host = "192.168.0.3"
        sender.select(moved)
        await sender.check?.value
        XCTAssertEqual(controller.selectedMode, .extend)
        XCTAssertEqual(controller.selectedPreset, .uhd4KHiDPI)
        XCTAssertFalse(encoder.automatic)
        sender.run(full: true)
        await sender.check?.value
        sender.useRecommendation(save: true)
        sender.select(b)
        await sender.check?.value
        XCTAssertEqual(controller.selectedMode, .appWindow)
        XCTAssertNil(controller.selectedWindowID)
        XCTAssertTrue(encoder.automatic)
        sender.select(a)
        await sender.check?.value
        XCTAssertEqual(controller.selectedPreset, .hd1080p60)
        XCTAssertEqual(encoder.fps, 30)
    }

    func testDesktopDiagnosticsCannotChangeTargetOrSaveSettings() async {
        let (sender, controller, _) = rig()
        sender.select(a)
        await sender.check?.value
        controller.selectedPreset = .uhd4KHiDPI
        sender.save()
        sender.inspect(b)
        await sender.check?.value
        XCTAssertEqual(sender.diagnosticEndpoint?.id, b.id)
        XCTAssertEqual(sender.report?.summary, b.id)
        XCTAssertFalse(sender.canSave)
        sender.run(full: true)
        await sender.check?.value
        XCTAssertNil(sender.suggested)
        sender.finishInspection()
        XCTAssertEqual(sender.target?.id, a.id)
        XCTAssertEqual(sender.saved?.values.extended, .uhd4KHiDPI)
        XCTAssertNil(sender.report)
        XCTAssertEqual(controller.state, .idle)
    }

    func testMismatchAndNetworkChangesInvalidateAdviceWithoutDeletingPreferences() async {
        let (sender, controller, _) = rig { device, full, _, _ in
            Self.report(device.id, full: full, mismatch: device.host.hasSuffix(".3"))
        }
        sender.select(a)
        await sender.check?.value
        controller.selectedPreset = .uhd4KHiDPI
        sender.save()
        sender.run(full: true)
        await sender.check?.value
        XCTAssertNotNil(sender.suggested)
        sender.invalidate()
        XCTAssertNil(sender.suggested)
        var changed = a
        changed.host = "192.168.0.3"
        sender.select(changed)
        await sender.check?.value
        XCTAssertFalse(sender.canSave)
        XCTAssertNil(sender.saved)
        sender.select(a)
        await sender.check?.value
        XCTAssertEqual(controller.selectedPreset, .uhd4KHiDPI)
    }
}

extension SenderToolsTests {
    func testFullCheckUsesQuickCheckCertificateAndDoesNotAdoptSettingsAfterCancellation() async throws {
        let gate = AsyncStream<CheckedContinuation<QualityReport, Never>>.makeStream()
        let (sender, controller, _) = rig { device, full, _, expected in
            if full {
                XCTAssertEqual(expected, "fp-a")
                return await withCheckedContinuation { gate.continuation.yield($0) }
            }
            return Self.report(device.id)
        }
        sender.select(a)
        await sender.check?.value
        controller.selectedPreset = .uhd4KHiDPI
        sender.run(full: true)
        let test = try XCTUnwrap(sender.check)
        var events = gate.stream.makeAsyncIterator()
        let delayed = await events.next()
        sender.cancel()
        delayed?.resume(returning: Self.report("a", full: true))
        await test.value
        XCTAssertNil(sender.report)
        XCTAssertNil(sender.suggested)
        XCTAssertEqual(controller.selectedPreset, .uhd4KHiDPI)
    }

    func testFixed4KRequiresExplicitAcceptanceWhenLimitedAndReturnsWhenSupportRestored() async {
        let (sender, controller, _) = rig()
        sender.select(a)
        await sender.check?.value
        controller.selectedPreset = .uhd4K60
        sender.automatic = false
        sender.save()
        var limited = a
        limited.maxResolution = "1920x1080@60"
        sender.select(b)
        sender.select(limited)
        await sender.check?.value
        XCTAssertTrue(sender.conflict)
        let blocked = await sender.prepare(limited)
        XCTAssertFalse(blocked)
        sender.acceptAvailable()
        let permitted = await sender.prepare(limited)
        XCTAssertTrue(permitted)
        XCTAssertEqual(controller.selectedPreset, .hd1080p60)
        XCTAssertEqual(sender.saved?.values.extended, .uhd4K60)
        sender.select(b)
        sender.select(a)
        await sender.check?.value
        XCTAssertEqual(controller.selectedPreset, .uhd4K60)
    }
}
