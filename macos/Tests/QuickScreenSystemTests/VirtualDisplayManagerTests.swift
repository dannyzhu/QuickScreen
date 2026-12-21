import AppKit
import CoreGraphics
import XCTest
@testable import QuickScreenSystem
@testable import QuickScreenKit

private final class FakeVirtualDisplayRuntime: VirtualDisplayRuntime, @unchecked Sendable {
    private let lock = NSLock()
    var nextDisplayID: UInt32 = 4242
    var incrementDisplayIDPerCreation = false
    var createdConfigs: [VirtualDisplayConfiguration] = []
    var appliedSettings: [VirtualDisplaySettingsSpec] = []
    var destroyedTokens: [UInt32] = []
    var onDestroy: ((UInt32) -> Void)?

    func createDisplay(configuration: VirtualDisplayConfiguration) throws -> VirtualDisplayInstance {
        let id: UInt32 = lock.withLock {
            createdConfigs.append(configuration)
            let assigned = nextDisplayID
            if incrementDisplayIDPerCreation {
                nextDisplayID &+= 1
            }
            return assigned
        }
        return VirtualDisplayInstance(
            displayID: id,
            applySettings: { [weak self] settings in
                self?.lock.withLock {
                    self?.appliedSettings.append(settings)
                }
                return true
            },
            destroy: { [weak self] in
                let callback = self?.lock.withLock { () -> ((UInt32) -> Void)? in
                    self?.destroyedTokens.append(id)
                    return self?.onDestroy
                }
                callback?(id)
            }
        )
    }

    var destroyCount: Int {
        lock.withLock { destroyedTokens.count }
    }
}

private final class FakeDisplayMirrorController: DisplayMirrorControlling, @unchecked Sendable {
    private let lock = NSLock()
    var mirrorCalls: [(physicalDisplayID: UInt32, virtualDisplayID: UInt32)] = []
    var unmirrorCalls: [UInt32] = []
    var unmirrorPairedCalls: [(physicalDisplayID: UInt32, virtualDisplayID: UInt32)] = []
    var waitedRestorationCalls: [UInt32] = []
    var shouldFailMirror = false
    var onEvent: ((String) -> Void)?

    func mirrorDisplay(physicalDisplayID: UInt32, ontoVirtualDisplayID virtualDisplayID: UInt32) async throws -> UInt32 {
        let (shouldFail, callback) = lock.withLock { () -> (Bool, ((String) -> Void)?) in
            mirrorCalls.append((physicalDisplayID, virtualDisplayID))
            return (shouldFailMirror, onEvent)
        }
        callback?("mirror:\(physicalDisplayID)->\(virtualDisplayID)")
        if shouldFail {
            throw VirtualDisplayError.mirrorConfigurationFailed
        }
        return virtualDisplayID
    }

    func unmirrorDisplay(physicalDisplayID: UInt32) {
        let callback = lock.withLock { () -> ((String) -> Void)? in
            unmirrorCalls.append(physicalDisplayID)
            return onEvent
        }
        callback?("unmirror:\(physicalDisplayID)")
    }

    func waitForUnmirroredRestoration(physicalDisplayID: UInt32) async {
        let callback = lock.withLock { () -> ((String) -> Void)? in
            waitedRestorationCalls.append(physicalDisplayID)
            return onEvent
        }
        callback?("waitRestore:\(physicalDisplayID)")
    }
}

private final class PausableDisplayMirrorController: DisplayMirrorControlling, @unchecked Sendable {
    struct PendingMirror {
        let physicalDisplayID: UInt32
        let virtualDisplayID: UInt32
        let continuation: CheckedContinuation<UInt32, Error>
    }

    private let lock = NSLock()
    let pending = AsyncStream<PendingMirror>.makeStream()
    var pauseMirrorCalls = true
    var mirrorCalls: [(physicalDisplayID: UInt32, virtualDisplayID: UInt32)] = []
    var unmirrorCalls: [UInt32] = []
    var unmirrorPairedCalls: [(physicalDisplayID: UInt32, virtualDisplayID: UInt32)] = []
    var waitedRestorationCalls: [UInt32] = []

    func mirrorDisplay(physicalDisplayID: UInt32, ontoVirtualDisplayID virtualDisplayID: UInt32) async throws -> UInt32 {
        let shouldPause = lock.withLock { () -> Bool in
            mirrorCalls.append((physicalDisplayID, virtualDisplayID))
            return pauseMirrorCalls
        }
        guard shouldPause else {
            return virtualDisplayID
        }
        return try await withCheckedThrowingContinuation { continuation in
            pending.continuation.yield(
                PendingMirror(
                    physicalDisplayID: physicalDisplayID,
                    virtualDisplayID: virtualDisplayID,
                    continuation: continuation
                )
            )
        }
    }

    func unmirrorDisplay(physicalDisplayID: UInt32) {
        lock.withLock {
            unmirrorCalls.append(physicalDisplayID)
        }
    }

    func unmirrorDisplayIfPaired(physicalDisplayID: UInt32, expectedVirtualDisplayID: UInt32) {
        lock.withLock {
            unmirrorCalls.append(physicalDisplayID)
            unmirrorPairedCalls.append((physicalDisplayID, expectedVirtualDisplayID))
        }
    }

    func waitForUnmirroredRestoration(physicalDisplayID: UInt32) async {
        lock.withLock {
            waitedRestorationCalls.append(physicalDisplayID)
        }
    }

    var recordedUnmirrorCalls: [UInt32] {
        lock.withLock { unmirrorCalls }
    }

    var recordedWaitedRestorationCalls: [UInt32] {
        lock.withLock { waitedRestorationCalls }
    }
}

private final class MirrorRaceSpyScreenCapturer: ScreenCapturing, @unchecked Sendable {
    enum RecordedTarget: Equatable {
        case display(UInt32)
        case window(UInt32)
    }

    private let lock = NSLock()
    var startedTargets: [RecordedTarget] = []
    var stopCount = 0

    func startCapture(
        target: CaptureTarget,
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        onFrame: @escaping @Sendable (EncodedVideoFrame) -> Void,
        onFallbackAudioPacket: (@Sendable (EncodedAudioPacket) -> Void)?
    ) async throws {
        lock.withLock {
            switch target {
            case .display(let id, _):
                startedTargets.append(.display(id))
            case .window(let id, _):
                startedTargets.append(.window(id))
            }
        }
    }

    func requestKeyFrame() {}

    func stopCapture() async {
        lock.withLock { stopCount += 1 }
    }

    var lastTarget: RecordedTarget? {
        lock.withLock { startedTargets.last }
    }

    var allTargets: [RecordedTarget] {
        lock.withLock { startedTargets }
    }
}

private final class MirrorRaceSpyAudioCapturer: AudioCapturing, @unchecked Sendable {
    func startCapture(
        scope: AudioCaptureScope,
        muteLocalOutput: Bool,
        onAudioPacket: @escaping @Sendable (EncodedAudioPacket) -> Void
    ) async throws {}
    func updateMuteLocalOutput(_ muted: Bool) throws {}
    func stopCapture() {}
}

private final class MirrorRaceFakeTransport: CastTransporting, @unchecked Sendable {
    private let lock = NSLock()
    var switchModeCalls: [CastMode] = []
    var disconnectReasons: [DisconnectReason] = []

    func connect(
        device: DiscoveredDevice,
        request: CastHandshakeRequest,
        eventHandler: @escaping @Sendable (TransportEvent) -> Void
    ) async throws -> HandshakeOutcome {
        .welcome(SessionWelcome(
            sessionID: "sess-mirror-race",
            sessionToken: "tok-mirror-race",
            selectedCodec: .h265,
            udpMediaPort: 9871,
            initialBitrateKbps: 16000,
            gracePeriodSeconds: 15
        ))
    }

    func submitPin(_ pin: String) async throws -> SessionWelcome {
        SessionWelcome(
            sessionID: "sess-pin",
            sessionToken: "tok-pin",
            selectedCodec: .h265,
            udpMediaPort: 9871,
            initialBitrateKbps: 16000,
            gracePeriodSeconds: 15
        )
    }

    func resumeSession(device: DiscoveredDevice, sessionID: String, sessionToken: String) async throws -> SessionResumeOK {
        SessionResumeOK(udpMediaPort: 9871)
    }

    func sendSwitchMode(mode: CastMode, width: Int, height: Int, fps: Int) async throws {
        lock.withLock { switchModeCalls.append(mode) }
    }

    func sendSetAudio(enabled: Bool) async throws {}
    func sendVideoFrame(_ frame: EncodedVideoFrame) async {}
    func sendAudioPacket(_ packet: EncodedAudioPacket) async {}

    func disconnect(reason: DisconnectReason) async {
        lock.withLock { disconnectReasons.append(reason) }
    }
}

final class VirtualDisplayManagerTests: XCTestCase {
    func testMatchedDisplayCreatesNonStandardModeAndHiDPIBacking() throws {
        let target = DisplayTarget(id:"uw", width:5120,height:2160,logicalWidth:3200,logicalHeight:1350,hz:60)
        let config = VirtualDisplayConfiguration.make(deviceID:"id", name:"Screen", preset:try XCTUnwrap(target.fit()).preset)
        XCTAssertEqual(config.settings.targetBackingWidth,6400)
        XCTAssertEqual(config.settings.targetBackingHeight,2700)
        XCTAssertEqual(config.settings.targetLogicalWidth,3200)
        XCTAssertEqual(config.settings.targetLogicalHeight,1350)
        XCTAssertEqual(config.sizeInMillimeters.width / config.sizeInMillimeters.height, 5120.0 / 2160, accuracy:0.001)
    }

    func testDeterministicSerialNumberHashFromDeviceID() {
        let s1 = VirtualDisplayConfiguration.serialNumber(forDeviceID: "qs-8f4a21c9")
        let s2 = VirtualDisplayConfiguration.serialNumber(forDeviceID: "qs-8f4a21c9")
        let s3 = VirtualDisplayConfiguration.serialNumber(forDeviceID: "qs-9999aaaa")

        XCTAssertNotEqual(s1, 0)
        XCTAssertEqual(s1, s2)
        XCTAssertNotEqual(s1, s3)
    }

    func testConfigurationPresetsFor1080p4KAnd4KHiDPI() {
        let hd = VirtualDisplayConfiguration.make(deviceID: "qs-1", name: "Room 302", preset: .hd1080p60)
        XCTAssertFalse(hd.settings.hiDPI)
        XCTAssertEqual(hd.maxPixelsWide, 1920)
        XCTAssertEqual(hd.maxPixelsHigh, 1080)
        XCTAssertEqual(hd.settings.modes, [VirtualDisplayModeSpec(width: 1920, height: 1080, refreshRate: 60)])

        let uhd = VirtualDisplayConfiguration.make(deviceID: "qs-1", name: "Room 302", preset: .uhd4K60)
        XCTAssertFalse(uhd.settings.hiDPI)
        XCTAssertEqual(uhd.maxPixelsWide, 3840)
        XCTAssertEqual(uhd.maxPixelsHigh, 2160)
        XCTAssertEqual(uhd.settings.modes, [VirtualDisplayModeSpec(width: 3840, height: 2160, refreshRate: 60)])

        let hiDPI = VirtualDisplayConfiguration.make(deviceID: "qs-1", name: "Room 302", preset: .uhd4KHiDPI)
        XCTAssertTrue(hiDPI.settings.hiDPI)
        XCTAssertEqual(hiDPI.maxPixelsWide, 3840)
        XCTAssertEqual(hiDPI.maxPixelsHigh, 2160)
        XCTAssertEqual(hiDPI.settings.targetLogicalWidth, 1920)
        XCTAssertEqual(hiDPI.settings.targetLogicalHeight, 1080)
        XCTAssertEqual(hiDPI.settings.targetBackingWidth, 3840)
        XCTAssertEqual(hiDPI.settings.targetBackingHeight, 2160)
        XCTAssertEqual(hiDPI.settings.modes, [
            VirtualDisplayModeSpec(width: 3840, height: 2160, refreshRate: 60),
            VirtualDisplayModeSpec(width: 1920, height: 1080, refreshRate: 60)
        ])

        let hiDPI2K = VirtualDisplayConfiguration.make(deviceID: "qs-1", name: "Room 302", preset: .uhd4K2KHiDPI)
        XCTAssertTrue(hiDPI2K.settings.hiDPI)
        XCTAssertEqual(hiDPI2K.maxPixelsWide, 5120)
        XCTAssertEqual(hiDPI2K.maxPixelsHigh, 2880)
        XCTAssertEqual(hiDPI2K.settings.targetLogicalWidth, 2560)
        XCTAssertEqual(hiDPI2K.settings.targetLogicalHeight, 1440)
        XCTAssertEqual(hiDPI2K.settings.targetBackingWidth, 5120)
        XCTAssertEqual(hiDPI2K.settings.targetBackingHeight, 2880)
        XCTAssertEqual(hiDPI2K.settings.modes, [
            VirtualDisplayModeSpec(width: 5120, height: 2880, refreshRate: 60),
            VirtualDisplayModeSpec(width: 2560, height: 1440, refreshRate: 60)
        ])
    }

    func testVirtualDisplayManagerLifecycleCreateUpdateAndDestroy() throws {
        let runtime = FakeVirtualDisplayRuntime()
        let manager = VirtualDisplayManager(runtime: runtime)

        let handle = try manager.createDisplay(forDeviceID: "qs-8f4a21c9", name: "302 观澜会议室", preset: .uhd4KHiDPI)
        XCTAssertEqual(handle.displayID, 4242)
        XCTAssertEqual(handle.serialNumber, VirtualDisplayConfiguration.serialNumber(forDeviceID: "qs-8f4a21c9"))
        XCTAssertEqual(manager.activeDisplay, handle)
        XCTAssertEqual(runtime.createdConfigs.count, 1)
        XCTAssertTrue(runtime.createdConfigs[0].settings.hiDPI)

        try manager.updatePreset(.hd1080p60)
        XCTAssertEqual(manager.activeDisplay?.preset, .hd1080p60)
        XCTAssertEqual(runtime.appliedSettings.count, 1)
        XCTAssertFalse(runtime.appliedSettings[0].hiDPI)

        manager.destroyDisplay()
        XCTAssertNil(manager.activeDisplay)
        XCTAssertEqual(runtime.destroyedTokens, [4242])
    }

    func testCoreGraphicsPrivateVirtualDisplayClassesExistOnMacOS() {
        XCTAssertTrue(CoreGraphicsVirtualDisplayRuntime.isSupportedOnCurrentHost())
    }

    func testCoreGraphicsRuntimeRepeatedCreateUpdateAndDestroySameDeviceWithoutLeak() throws {
        let manager = VirtualDisplayManager()

        // Cycle 1
        let h1 = try manager.createDisplay(forDeviceID: "manual-127.0.0.1-9870", name: "127.0.0.1", preset: .hd1080p60)
        XCTAssertNotEqual(h1.displayID, 0)

        // Live preset upgrade & downgrade
        try manager.updatePreset(.uhd4KHiDPI)
        XCTAssertEqual(manager.activeDisplay?.preset, .uhd4KHiDPI)
        try manager.updatePreset(.hd1080p60)
        XCTAssertEqual(manager.activeDisplay?.preset, .hd1080p60)

        // Destroy
        manager.destroyDisplay()
        XCTAssertNil(manager.activeDisplay)

        // Cycle 2 (exact same forDeviceID in same process)
        let h2 = try manager.createDisplay(forDeviceID: "manual-127.0.0.1-9870", name: "127.0.0.1", preset: .hd1080p60)
        XCTAssertNotEqual(h2.displayID, 0)
        manager.destroyDisplay()
        XCTAssertNil(manager.activeDisplay)
    }

    func testPhysicalDisplayFilterExcludesQuickScreenVirtualDisplayIDs() {
        XCTAssertTrue(PhysicalDisplayEnumerator.isQuickScreenVirtualDisplay(vendorID: 0x5153, productID: 0x1001))
        XCTAssertFalse(PhysicalDisplayEnumerator.isQuickScreenVirtualDisplay(vendorID: 0x0610, productID: 0xa05d))
    }

    func testMakeMirror16x9ConfigurationUsesDistinctSerialAnd2xHiDPI1080pMode() {
        let config = VirtualDisplayConfiguration.makeMirror16x9(deviceID: "qs-1", name: "Room 302")
        XCTAssertNotEqual(config.serialNumber, VirtualDisplayConfiguration.serialNumber(forDeviceID: "qs-1"))
        XCTAssertEqual(config.maxPixelsWide, 3840)
        XCTAssertEqual(config.maxPixelsHigh, 2160)
        XCTAssertEqual(config.sizeInMillimeters, CGSize(width: 600, height: 338))
        XCTAssertTrue(config.settings.hiDPI)
        XCTAssertEqual(config.settings.modes, [
            VirtualDisplayModeSpec(width: 3840, height: 2160, refreshRate: 60),
            VirtualDisplayModeSpec(width: 1920, height: 1080, refreshRate: 60)
        ])
    }

    @MainActor
    func testCoreGraphicsRuntimeMirror16x9ComesOnlineInWindowServerWithRetina1080pMode() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if let ev = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.05), inMode: .default, dequeue: true) {
            app.sendEvent(ev)
        }

        let config = VirtualDisplayConfiguration.makeMirror16x9(deviceID: "tdd-online-verify", name: "OnlineVerify")
        let instance = try CoreGraphicsVirtualDisplayRuntime().createDisplay(configuration: config)
        defer {
            instance.destroy()
            let teardownEnd = Date().addingTimeInterval(0.25)
            while Date() < teardownEnd {
                if let ev = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.05), inMode: .default, dequeue: true) {
                    app.sendEvent(ev)
                }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }

        var isOnline = false
        var mode: CGDisplayMode?
        for _ in 0..<25 {
            if let ev = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.1), inMode: .default, dequeue: true) {
                app.sendEvent(ev)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))

            var count: UInt32 = 0
            if CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 {
                var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
                if CGGetOnlineDisplayList(count, &ids, &count) == .success,
                   ids.prefix(Int(count)).contains(instance.displayID) {
                    isOnline = true
                    if let currentMode = CGDisplayCopyDisplayMode(instance.displayID), currentMode.width > 0 {
                        mode = currentMode
                        break
                    }
                }
            }
        }

        XCTAssertTrue(isOnline, "16:9 HiDPI virtual display should come online in WindowServer")

        XCTAssertEqual(mode?.width, 1920)
        XCTAssertEqual(mode?.height, 1080)
        XCTAssertEqual(mode?.pixelWidth, 3840)
        XCTAssertEqual(mode?.pixelHeight, 2160)

        var cfg: CGDisplayConfigRef?
        XCTAssertEqual(CGBeginDisplayConfiguration(&cfg), .success)
        let configRef = try XCTUnwrap(cfg)
        XCTAssertEqual(CGConfigureDisplayMirrorOfDisplay(configRef, CGMainDisplayID(), instance.displayID), .success)
        XCTAssertEqual(CGCancelDisplayConfiguration(configRef), .success)
    }

    @MainActor
    func testCoreGraphicsRuntimeLivePresetTransitionsActivateExactPixelModes() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if let ev = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.05), inMode: .default, dequeue: true) {
            app.sendEvent(ev)
        }

        let manager = VirtualDisplayManager()
        let handle = try manager.createDisplay(
            forDeviceID: "tdd-live-preset-transitions",
            name: "LivePresetVerify",
            preset: .hd1080p60
        )
        defer {
            manager.destroyDisplay()
            let teardownEnd = Date().addingTimeInterval(0.25)
            while Date() < teardownEnd {
                if let ev = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.05), inMode: .default, dequeue: true) {
                    app.sendEvent(ev)
                }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }

        func pumpAndReadCurrentMode(
            expectedLogicalW: Int,
            expectedLogicalH: Int,
            expectedPixelW: Int,
            expectedPixelH: Int
        ) -> CGDisplayMode? {
            let deadline = Date().addingTimeInterval(1.0)
            var lastMode: CGDisplayMode?
            while Date() < deadline {
                if let ev = app.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) {
                    app.sendEvent(ev)
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                if let mode = CGDisplayCopyDisplayMode(handle.displayID) {
                    lastMode = mode
                    if mode.width == expectedLogicalW,
                       mode.height == expectedLogicalH,
                       mode.pixelWidth == expectedPixelW,
                       mode.pixelHeight == expectedPixelH {
                        return mode
                    }
                }
            }
            return lastMode
        }

        let targets = [
            DisplayTarget(id:"uw",width:5120,height:2160,logicalWidth:3200,logicalHeight:1350,hz:60),
            DisplayTarget(id:"p",width:2160,height:3840,logicalWidth:1080,logicalHeight:1920,hz:60),
            DisplayTarget(id:"m",width:3456,height:2234,logicalWidth:1728,logicalHeight:1117,hz:120)
        ]
        let transitions: [(preset: VirtualDisplayPreset, applyUpdate: Bool)] = [
            (.hd1080p60, false),
            (.uhd4K60, true),
            (.uhd4KHiDPI, true),
            (.uhd4K2KHiDPI, true),
            (try XCTUnwrap(targets[0].fit()).preset, true),
            (try XCTUnwrap(targets[1].fit()).preset, true),
            (try XCTUnwrap(targets[2].fit()).preset, true),
            (.hd1080p60, true)
        ]

        for step in transitions {
            if step.applyUpdate {
                do { try manager.updatePreset(step.preset) } catch { return XCTFail("Mode \(step.preset) failed: \(error)") }
            }
            let mode = pumpAndReadCurrentMode(
                expectedLogicalW: step.preset.logicalWidth,
                expectedLogicalH: step.preset.logicalHeight,
                expectedPixelW: step.preset.backingPixelWidth,
                expectedPixelH: step.preset.backingPixelHeight
            )
            XCTAssertEqual(
                mode?.width,
                step.preset.logicalWidth,
                "Preset \(step.preset.rawValue) logical width mismatch"
            )
            XCTAssertEqual(
                mode?.height,
                step.preset.logicalHeight,
                "Preset \(step.preset.rawValue) logical height mismatch"
            )
            XCTAssertEqual(
                mode?.pixelWidth,
                step.preset.backingPixelWidth,
                "Preset \(step.preset.rawValue) backing pixel width mismatch"
            )
            XCTAssertEqual(
                mode?.pixelHeight,
                step.preset.backingPixelHeight,
                "Preset \(step.preset.rawValue) backing pixel height mismatch"
            )
        }
    }

    func testStartHardwareMirror16x9ConfiguresMirrorAndUnmirrorsOnDestroy() async throws {
        var events: [String] = []
        let runtime = FakeVirtualDisplayRuntime()
        runtime.onDestroy = { id in
            events.append("destroy:\(id)")
        }
        let mirrorController = FakeDisplayMirrorController()
        mirrorController.onEvent = { event in
            events.append(event)
        }
        let manager = VirtualDisplayManager(runtime: runtime, mirrorController: mirrorController)

        let handle = try await manager.startHardwareMirror16x9(physicalDisplayID: 1, forDeviceID: "qs-1", name: "Room")
        XCTAssertEqual(handle.displayID, 4242)
        XCTAssertEqual(runtime.createdConfigs.count, 1)
        XCTAssertTrue(runtime.createdConfigs[0].settings.hiDPI)
        XCTAssertEqual(mirrorController.mirrorCalls.count, 1)
        XCTAssertEqual(mirrorController.mirrorCalls[0].physicalDisplayID, 1)
        XCTAssertEqual(mirrorController.mirrorCalls[0].virtualDisplayID, 4242)
        XCTAssertTrue(manager.isHardwareMirrorActive)
        XCTAssertEqual(manager.mirroredPhysicalDisplayID, 1)
        XCTAssertEqual(manager.activeDisplay, handle)

        await manager.stopAndDestroyDisplayAsync()
        XCTAssertEqual(mirrorController.unmirrorCalls, [1])
        XCTAssertEqual(mirrorController.waitedRestorationCalls, [1])
        XCTAssertEqual(runtime.destroyedTokens, [4242])
        XCTAssertFalse(manager.isHardwareMirrorActive)
        XCTAssertNil(manager.mirroredPhysicalDisplayID)
        XCTAssertNil(manager.activeDisplay)

        let unmirrorIndex = try XCTUnwrap(events.firstIndex(of: "unmirror:1"))
        let destroyIndex = try XCTUnwrap(events.firstIndex(of: "destroy:4242"))
        XCTAssertLessThan(unmirrorIndex, destroyIndex, "Physical display must be unmirrored BEFORE destroying virtual display")

        // Rollback check: if mirrorDisplay throws, created virtual display instance is immediately destroyed
        mirrorController.shouldFailMirror = true
        do {
            _ = try await manager.startHardwareMirror16x9(physicalDisplayID: 1, forDeviceID: "qs-1", name: "Room")
            XCTFail("Expected mirrorConfigurationFailed error")
        } catch let error as VirtualDisplayError {
            XCTAssertEqual(error, .mirrorConfigurationFailed)
        }
        XCTAssertEqual(runtime.destroyedTokens, [4242, 4242])
        XCTAssertNil(manager.activeDisplay)
        XCTAssertFalse(manager.isHardwareMirrorActive)
        XCTAssertNil(manager.mirroredPhysicalDisplayID)
    }

    func testStopDuringPausedMirrorSetupImmediatelyTearsDownAndIgnoresStaleCompletion() async throws {
        let runtime = FakeVirtualDisplayRuntime()
        let mirrorController = PausableDisplayMirrorController()
        let manager = VirtualDisplayManager(runtime: runtime, mirrorController: mirrorController)

        let mirrorTask = Task {
            try await manager.startHardwareMirror16x9(physicalDisplayID: 100, forDeviceID: "qs-1", name: "Room")
        }

        var pendingIter = mirrorController.pending.stream.makeAsyncIterator()
        let nextPaused = await pendingIter.next()
        let paused = try XCTUnwrap(nextPaused)
        XCTAssertEqual(paused.physicalDisplayID, 100)
        XCTAssertEqual(paused.virtualDisplayID, 4242)

        // Stop while mirrorDisplay is suspended: must immediately unmirror & destroy without deadlocking
        await manager.stopAndDestroyDisplayAsync()
        XCTAssertEqual(mirrorController.recordedUnmirrorCalls, [100])
        XCTAssertEqual(mirrorController.recordedWaitedRestorationCalls, [100])
        XCTAssertEqual(runtime.destroyCount, 1)
        XCTAssertNil(manager.activeDisplay)
        XCTAssertFalse(manager.isHardwareMirrorActive)
        XCTAssertNil(manager.mirroredPhysicalDisplayID)

        // Late mirror completion MUST throw CancellationError, leave state empty, and NEVER double-destroy!
        paused.continuation.resume(returning: 4242)
        do {
            _ = try await mirrorTask.value
            XCTFail("Expected CancellationError for stale mirror completion")
        } catch is CancellationError {
            // Expected
        }

        XCTAssertNil(manager.activeDisplay)
        XCTAssertFalse(manager.isHardwareMirrorActive)
        XCTAssertNil(manager.mirroredPhysicalDisplayID)
        XCTAssertEqual(runtime.destroyCount, 1)
    }

    func testCreateDisplayDuringPausedMirrorSetupReplacesTopologyWithoutStaleOverwrite() async throws {
        let runtime = FakeVirtualDisplayRuntime()
        runtime.incrementDisplayIDPerCreation = true
        let mirrorController = PausableDisplayMirrorController()
        let manager = VirtualDisplayManager(runtime: runtime, mirrorController: mirrorController)

        let mirrorTask = Task {
            try await manager.startHardwareMirror16x9(physicalDisplayID: 100, forDeviceID: "qs-1", name: "Room")
        }

        var pendingIter = mirrorController.pending.stream.makeAsyncIterator()
        let nextPaused = await pendingIter.next()
        let paused = try XCTUnwrap(nextPaused)
        XCTAssertEqual(paused.virtualDisplayID, 4242)

        // Switch to normal extend virtual display while mirror setup is paused
        let extendHandle = try manager.createDisplay(forDeviceID: "qs-1", name: "Extend", preset: .hd1080p60)
        XCTAssertEqual(extendHandle.displayID, 4243)
        XCTAssertEqual(runtime.destroyedTokens, [4242])
        XCTAssertEqual(mirrorController.recordedUnmirrorCalls, [100])

        // Stale mirror returns -> must NOT overwrite extend display 4243 or destroy 4242 twice
        paused.continuation.resume(returning: 4242)
        do {
            _ = try await mirrorTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }

        XCTAssertEqual(manager.activeDisplay?.displayID, 4243)
        XCTAssertFalse(manager.isHardwareMirrorActive)
        XCTAssertNil(manager.mirroredPhysicalDisplayID)
        XCTAssertEqual(runtime.destroyedTokens, [4242])
    }

    func testVerifyMirrored16x9TopologyChecksMirrorRelationshipAnd16x9LogicalAndPixelSizes() {
        // 1. Valid: physical mirrors virtual, virtual active, 16:9 HiDPI (1920x1080 logical, 3840x2160 pixel)
        XCTAssertEqual(
            CoreGraphicsDisplayMirrorController.verifyMirrored16x9Topology(
                physicalDisplayID: 100,
                virtualDisplayID: 4242,
                activeIDs: [4242],
                isPhysicalInMirrorSet: true,
                physicalMirrorMaster: 4242,
                virtualMirrorMaster: 0,
                logicalSize: (1920, 1080),
                pixelSize: (3840, 2160)
            ),
            4242
        )

        // 2. Valid: virtual mirrors physical, physical active, 16:9 1080p
        XCTAssertEqual(
            CoreGraphicsDisplayMirrorController.verifyMirrored16x9Topology(
                physicalDisplayID: 100,
                virtualDisplayID: 4242,
                activeIDs: [100],
                isPhysicalInMirrorSet: true,
                physicalMirrorMaster: 0,
                virtualMirrorMaster: 100,
                logicalSize: (1920, 1080),
                pixelSize: (1920, 1080)
            ),
            100
        )

        // 3. Reject: physical not in mirror set (virtual display online as independent desktop!)
        XCTAssertNil(
            CoreGraphicsDisplayMirrorController.verifyMirrored16x9Topology(
                physicalDisplayID: 100,
                virtualDisplayID: 4242,
                activeIDs: [100, 4242],
                isPhysicalInMirrorSet: false,
                physicalMirrorMaster: 4242,
                virtualMirrorMaster: 0,
                logicalSize: (1920, 1080),
                pixelSize: (3840, 2160)
            )
        )

        // 4. Reject: physical mirrors an unrelated third display (999), not our virtual display
        XCTAssertNil(
            CoreGraphicsDisplayMirrorController.verifyMirrored16x9Topology(
                physicalDisplayID: 100,
                virtualDisplayID: 4242,
                activeIDs: [4242, 999],
                isPhysicalInMirrorSet: true,
                physicalMirrorMaster: 999,
                virtualMirrorMaster: 0,
                logicalSize: (1920, 1080),
                pixelSize: (3840, 2160)
            )
        )

        // 5. Reject: candidate display not in activeIDs
        XCTAssertNil(
            CoreGraphicsDisplayMirrorController.verifyMirrored16x9Topology(
                physicalDisplayID: 100,
                virtualDisplayID: 4242,
                activeIDs: [200],
                isPhysicalInMirrorSet: true,
                physicalMirrorMaster: 4242,
                virtualMirrorMaster: 0,
                logicalSize: (1920, 1080),
                pixelSize: (3840, 2160)
            )
        )

        // 6. Reject: non-16:9 logical dimensions (e.g. MacBook 16:10 notch 1512x982)
        XCTAssertNil(
            CoreGraphicsDisplayMirrorController.verifyMirrored16x9Topology(
                physicalDisplayID: 100,
                virtualDisplayID: 4242,
                activeIDs: [4242],
                isPhysicalInMirrorSet: true,
                physicalMirrorMaster: 4242,
                virtualMirrorMaster: 0,
                logicalSize: (1512, 982),
                pixelSize: (3840, 2160)
            )
        )

        // 7. Reject: non-16:9 pixel dimensions (e.g. 3024x1964)
        XCTAssertNil(
            CoreGraphicsDisplayMirrorController.verifyMirrored16x9Topology(
                physicalDisplayID: 100,
                virtualDisplayID: 4242,
                activeIDs: [4242],
                isPhysicalInMirrorSet: true,
                physicalMirrorMaster: 4242,
                virtualMirrorMaster: 0,
                logicalSize: (1920, 1080),
                pixelSize: (3024, 1964)
            )
        )

        // 8. Reject: nil or zero sizes
        XCTAssertNil(
            CoreGraphicsDisplayMirrorController.verifyMirrored16x9Topology(
                physicalDisplayID: 100,
                virtualDisplayID: 4242,
                activeIDs: [4242],
                isPhysicalInMirrorSet: true,
                physicalMirrorMaster: 4242,
                virtualMirrorMaster: 0,
                logicalSize: nil,
                pixelSize: (3840, 2160)
            )
        )
        XCTAssertNil(
            CoreGraphicsDisplayMirrorController.verifyMirrored16x9Topology(
                physicalDisplayID: 100,
                virtualDisplayID: 4242,
                activeIDs: [4242],
                isPhysicalInMirrorSet: true,
                physicalMirrorMaster: 4242,
                virtualMirrorMaster: 0,
                logicalSize: (1920, 0),
                pixelSize: (3840, 2160)
            )
        )
    }

    func testMirrorVerificationFailureRollsBackVirtualDisplayAndExposesClearUserError() async {
        let runtime = FakeVirtualDisplayRuntime()
        let mirrorController = FakeDisplayMirrorController()
        mirrorController.shouldFailMirror = true
        let manager = VirtualDisplayManager(runtime: runtime, mirrorController: mirrorController)

        do {
            _ = try await manager.startHardwareMirror16x9(physicalDisplayID: 100, forDeviceID: "qs-1", name: "Room")
            XCTFail("Expected mirrorConfigurationFailed")
        } catch let error as VirtualDisplayError {
            XCTAssertEqual(error, .mirrorConfigurationFailed)
            XCTAssertTrue(error.localizedDescription.contains("16:9"))
            XCTAssertTrue(error.localizedDescription.contains("恢复"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(runtime.destroyCount, 1)
        XCTAssertEqual(mirrorController.unmirrorCalls, [100])
        XCTAssertFalse(manager.isHardwareMirrorActive)
        XCTAssertNil(manager.activeDisplay)
        XCTAssertNil(manager.mirroredPhysicalDisplayID)
        XCTAssertTrue(VirtualDisplayError.applySettingsFailed.localizedDescription.contains("恢复"))
    }

    @MainActor
    private func makeMirrorRaceRig() -> (
        controller: CastController,
        manager: VirtualDisplayManager,
        runtime: FakeVirtualDisplayRuntime,
        mirrorController: PausableDisplayMirrorController,
        capturer: MirrorRaceSpyScreenCapturer,
        transport: MirrorRaceFakeTransport,
        tv: DiscoveredDevice,
        window: ShareableWindowInfo
    ) {
        let runtime = FakeVirtualDisplayRuntime()
        let mirrorController = PausableDisplayMirrorController()
        let manager = VirtualDisplayManager(runtime: runtime, mirrorController: mirrorController)
        let capturer = MirrorRaceSpyScreenCapturer()
        let audio = MirrorRaceSpyAudioCapturer()
        let transport = MirrorRaceFakeTransport()
        let window = ShareableWindowInfo(
            id: 501,
            title: "Roadmap.key",
            appName: "Keynote",
            bundleIdentifier: "com.apple.iWork.Keynote",
            owningPID: 4201,
            width: 1920,
            height: 1080,
            isOnScreen: true
        )
        let controller = CastController(
            virtualDisplay: manager,
            screenCapturer: capturer,
            audioCapturer: audio,
            transport: transport,
            physicalDisplaysProvider: {
                [PhysicalDisplayInfo(id: 100, name: "Built-in Retina", width: 3024, height: 1964, isMain: true)]
            },
            shareableWindowsProvider: { [window] }
        )
        let tv = DiscoveredDevice(
            id: "qs-tv-race",
            roomName: "竞态验证电视",
            host: "192.168.1.90",
            port: 9870
        )
        return (controller, manager, runtime, mirrorController, capturer, transport, tv, window)
    }

    @MainActor
    func testCastControllerDisconnectDuringPausedMirror16x9SetupRestoresTopologyAndExactDestroyOnce() async throws {
        let rig = makeMirrorRaceRig()
        rig.controller.selectedMode = .mirror
        rig.controller.mirrorAspectMode = .fit16x9

        let connectTask = Task {
            await rig.controller.connect(to: rig.tv)
        }

        var pendingIter = rig.mirrorController.pending.stream.makeAsyncIterator()
        let nextPaused = await pendingIter.next()
        let paused = try XCTUnwrap(nextPaused)

        await rig.controller.disconnect()
        XCTAssertEqual(rig.controller.state, .idle)
        XCTAssertFalse(rig.manager.isHardwareMirrorActive)
        XCTAssertNil(rig.manager.activeDisplay)
        XCTAssertEqual(rig.mirrorController.recordedUnmirrorCalls, [100])
        XCTAssertEqual(rig.runtime.destroyCount, 1)

        paused.continuation.resume(returning: 4242)
        await connectTask.value

        XCTAssertEqual(rig.controller.state, .idle)
        XCTAssertNil(rig.controller.lastError)
        XCTAssertFalse(rig.manager.isHardwareMirrorActive)
        XCTAssertNil(rig.manager.activeDisplay)
        XCTAssertTrue(rig.capturer.allTargets.isEmpty)
        XCTAssertEqual(rig.runtime.destroyCount, 1)
    }

    @MainActor
    func testCastControllerSleepDuringPausedMirror16x9SetupRestoresTopologyAndExactDestroyOnce() async throws {
        let rig = makeMirrorRaceRig()
        rig.controller.selectedMode = .mirror
        rig.controller.mirrorAspectMode = .fit16x9

        let connectTask = Task {
            await rig.controller.connect(to: rig.tv)
        }

        var pendingIter = rig.mirrorController.pending.stream.makeAsyncIterator()
        let nextPaused = await pendingIter.next()
        let paused = try XCTUnwrap(nextPaused)

        await rig.controller.handleSystemSleepOrScreenLock()
        XCTAssertEqual(rig.controller.state, .idle)
        XCTAssertFalse(rig.manager.isHardwareMirrorActive)
        XCTAssertNil(rig.manager.activeDisplay)
        XCTAssertEqual(rig.mirrorController.recordedUnmirrorCalls, [100])
        XCTAssertEqual(rig.runtime.destroyCount, 1)

        paused.continuation.resume(returning: 4242)
        await connectTask.value

        XCTAssertEqual(rig.controller.state, .idle)
        XCTAssertNil(rig.controller.lastError)
        XCTAssertFalse(rig.manager.isHardwareMirrorActive)
        XCTAssertNil(rig.manager.activeDisplay)
        XCTAssertTrue(rig.capturer.allTargets.isEmpty)
        XCTAssertEqual(rig.runtime.destroyCount, 1)
    }

    @MainActor
    func testCastControllerSwitchBackToKeepNativeDuringPausedMirror16x9SetupKeepsNativeTargetAndExactDestroyOnce() async throws {
        let rig = makeMirrorRaceRig()
        rig.controller.selectedMode = .mirror
        rig.controller.mirrorAspectMode = .keepNative

        await rig.controller.connect(to: rig.tv)
        XCTAssertEqual(rig.capturer.lastTarget, .display(100))

        // Start switching to .fit16x9 -> suspends inside mirrorDisplay
        let fitTask = Task {
            await rig.controller.updateMirrorAspectMode(to: .fit16x9)
        }

        var pendingIter = rig.mirrorController.pending.stream.makeAsyncIterator()
        let nextPaused = await pendingIter.next()
        let paused = try XCTUnwrap(nextPaused)

        // While suspended, user switches back to .keepNative
        await rig.controller.updateMirrorAspectMode(to: .keepNative)
        XCTAssertEqual(rig.capturer.lastTarget, .display(100))
        XCTAssertFalse(rig.manager.isHardwareMirrorActive)
        XCTAssertNil(rig.manager.activeDisplay)
        XCTAssertEqual(rig.mirrorController.recordedUnmirrorCalls, [100])
        XCTAssertEqual(rig.runtime.destroyCount, 1)

        // Late .fit16x9 mirror completion arrives -> MUST NOT overwrite capture target or state!
        paused.continuation.resume(returning: 4242)
        await fitTask.value

        guard case .streaming(let session) = rig.controller.state else {
            return XCTFail("Expected active streaming in keepNative, got \(rig.controller.state)")
        }
        XCTAssertEqual(session.mode, .mirror)
        XCTAssertEqual(session.displayID, 100)
        XCTAssertEqual(rig.capturer.lastTarget, .display(100))
        XCTAssertFalse(rig.capturer.allTargets.contains(.display(4242)))
        XCTAssertFalse(rig.manager.isHardwareMirrorActive)
        XCTAssertNil(rig.manager.activeDisplay)
        XCTAssertNil(rig.controller.lastError)
        XCTAssertEqual(rig.runtime.destroyCount, 1)

        await rig.controller.disconnect()
    }

    @MainActor
    func testCastControllerSwitchToAppWindowDuringPausedMirror16x9SetupKeepsWindowTargetAndExactDestroyOnce() async throws {
        let rig = makeMirrorRaceRig()
        rig.controller.selectedMode = .mirror
        rig.controller.mirrorAspectMode = .keepNative

        await rig.controller.refreshShareableWindows()
        await rig.controller.selectShareableWindow(rig.window)
        await rig.controller.connect(to: rig.tv)
        XCTAssertEqual(rig.capturer.lastTarget, .display(100))

        // Start switching to .fit16x9 -> suspends inside mirrorDisplay
        let fitTask = Task {
            await rig.controller.updateMirrorAspectMode(to: .fit16x9)
        }

        var pendingIter = rig.mirrorController.pending.stream.makeAsyncIterator()
        let nextPaused = await pendingIter.next()
        let paused = try XCTUnwrap(nextPaused)

        // While suspended, user switches to .appWindow (privacy-critical single window!)
        await rig.controller.switchMode(to: .appWindow)
        XCTAssertEqual(rig.capturer.lastTarget, .window(501))
        XCTAssertFalse(rig.manager.isHardwareMirrorActive)
        XCTAssertNil(rig.manager.activeDisplay)
        XCTAssertEqual(rig.mirrorController.recordedUnmirrorCalls, [100])
        XCTAssertEqual(rig.runtime.destroyCount, 1)

        // Late .fit16x9 mirror completion arrives -> MUST NOT overwrite window capture with full screen!
        paused.continuation.resume(returning: 4242)
        await fitTask.value

        guard case .streaming(let session) = rig.controller.state else {
            return XCTFail("Expected active streaming in appWindow, got \(rig.controller.state)")
        }
        XCTAssertEqual(session.mode, .appWindow)
        XCTAssertEqual(session.windowID, 501)
        XCTAssertEqual(rig.capturer.lastTarget, .window(501))
        XCTAssertFalse(rig.capturer.allTargets.contains(.display(4242)))
        XCTAssertFalse(rig.manager.isHardwareMirrorActive)
        XCTAssertNil(rig.manager.activeDisplay)
        XCTAssertNil(rig.controller.lastError)
        XCTAssertEqual(rig.runtime.destroyCount, 1)

        await rig.controller.disconnect()
    }

    @MainActor
    func testCastControllerStaleMirrorFailureAfterSwitchToAppWindowDoesNotTearDownNewStream() async throws {
        let rig = makeMirrorRaceRig()
        rig.controller.selectedMode = .mirror
        rig.controller.mirrorAspectMode = .keepNative

        await rig.controller.refreshShareableWindows()
        await rig.controller.selectShareableWindow(rig.window)
        await rig.controller.connect(to: rig.tv)

        let fitTask = Task {
            await rig.controller.updateMirrorAspectMode(to: .fit16x9)
        }

        var pendingIter = rig.mirrorController.pending.stream.makeAsyncIterator()
        let nextPaused = await pendingIter.next()
        let paused = try XCTUnwrap(nextPaused)

        await rig.controller.switchMode(to: .appWindow)
        XCTAssertEqual(rig.capturer.lastTarget, .window(501))
        XCTAssertEqual(rig.runtime.destroyCount, 1)

        // Stale mirror task throws mirrorConfigurationFailed AFTER appWindow is already streaming
        paused.continuation.resume(throwing: VirtualDisplayError.mirrorConfigurationFailed)
        await fitTask.value

        guard case .streaming(let session) = rig.controller.state else {
            return XCTFail("Stale mirror failure must not tear down active appWindow stream, got \(rig.controller.state)")
        }
        XCTAssertEqual(session.mode, .appWindow)
        XCTAssertEqual(session.windowID, 501)
        XCTAssertNil(rig.controller.lastError)
        XCTAssertFalse(rig.manager.isHardwareMirrorActive)
        XCTAssertEqual(rig.runtime.destroyCount, 1)

        await rig.controller.disconnect()
    }

    // MARK: - M2 Regression: Stale Mirror Timeout/Completion Must Not Unmirror Newer Mirror

    func testM2StaleMirrorFailureDoesNotUnmirrorOrDestroyNewerMirrorOnSamePhysicalDisplay() async throws {
        let runtime = FakeVirtualDisplayRuntime()
        runtime.nextDisplayID = 4001
        runtime.incrementDisplayIDPerCreation = true
        let mirrorController = PausableDisplayMirrorController()
        let manager = VirtualDisplayManager(runtime: runtime, mirrorController: mirrorController)

        // 1. Start #1 .fit16x9 (vID = 4001) on physical display 100 -> pauses inside mirrorDisplay
        let mirrorTask1 = Task {
            try await manager.startHardwareMirror16x9(physicalDisplayID: 100, forDeviceID: "qs-1", name: "Room")
        }

        var pendingIter = mirrorController.pending.stream.makeAsyncIterator()
        let nextPaused1 = await pendingIter.next()
        let paused1 = try XCTUnwrap(nextPaused1)
        XCTAssertEqual(paused1.physicalDisplayID, 100)
        XCTAssertEqual(paused1.virtualDisplayID, 4001)

        // 2. Switch to .keepNative (tears down #1)
        await manager.stopAndDestroyDisplayAsync()
        XCTAssertNil(manager.activeDisplay)
        XCTAssertFalse(manager.isHardwareMirrorActive)
        XCTAssertEqual(runtime.destroyedTokens, [4001])

        // 3. Start #2 .fit16x9 (vID = 4002) on the SAME physical display 100 and establish it
        mirrorController.pauseMirrorCalls = false
        let handle2 = try await manager.startHardwareMirror16x9(physicalDisplayID: 100, forDeviceID: "qs-1", name: "Room")
        XCTAssertEqual(handle2.displayID, 4002)
        XCTAssertEqual(manager.activeDisplay?.displayID, 4002)
        XCTAssertTrue(manager.isHardwareMirrorActive)
        XCTAssertEqual(manager.mirroredPhysicalDisplayID, 100)

        let unmirrorCountAfter2Established = mirrorController.recordedUnmirrorCalls.count

        // 4. Stale #1 fails/times out -> MUST NOT unmirror 100, MUST NOT destroy 4002, #2 remains active!
        paused1.continuation.resume(throwing: VirtualDisplayError.mirrorConfigurationFailed)
        do {
            _ = try await mirrorTask1.value
            XCTFail("Expected mirrorConfigurationFailed for stale #1")
        } catch let error as VirtualDisplayError {
            XCTAssertEqual(error, .mirrorConfigurationFailed)
        }

        XCTAssertEqual(manager.activeDisplay?.displayID, 4002)
        XCTAssertTrue(manager.isHardwareMirrorActive)
        XCTAssertEqual(manager.mirroredPhysicalDisplayID, 100)
        XCTAssertEqual(runtime.destroyedTokens, [4001], "Virtual display 4002 must NOT be destroyed")
        XCTAssertEqual(
            mirrorController.recordedUnmirrorCalls.count,
            unmirrorCountAfter2Established,
            "Physical display 100 must NOT be unmirrored after #2 is established"
        )

        await manager.stopAndDestroyDisplayAsync()
    }

    func testM2StaleMirrorLateSuccessDoesNotUnmirrorOrDestroyNewerMirrorOnSamePhysicalDisplay() async throws {
        let runtime = FakeVirtualDisplayRuntime()
        runtime.nextDisplayID = 4001
        runtime.incrementDisplayIDPerCreation = true
        let mirrorController = PausableDisplayMirrorController()
        let manager = VirtualDisplayManager(runtime: runtime, mirrorController: mirrorController)

        let mirrorTask1 = Task {
            try await manager.startHardwareMirror16x9(physicalDisplayID: 100, forDeviceID: "qs-1", name: "Room")
        }

        var pendingIter = mirrorController.pending.stream.makeAsyncIterator()
        let nextPaused1 = await pendingIter.next()
        let paused1 = try XCTUnwrap(nextPaused1)
        XCTAssertEqual(paused1.virtualDisplayID, 4001)

        await manager.stopAndDestroyDisplayAsync()
        XCTAssertEqual(runtime.destroyedTokens, [4001])

        mirrorController.pauseMirrorCalls = false
        let handle2 = try await manager.startHardwareMirror16x9(physicalDisplayID: 100, forDeviceID: "qs-1", name: "Room")
        XCTAssertEqual(handle2.displayID, 4002)

        let unmirrorCountAfter2Established = mirrorController.recordedUnmirrorCalls.count

        // Stale #1 completes late -> MUST NOT unmirror 100 or destroy 4002
        paused1.continuation.resume(returning: 4001)
        do {
            _ = try await mirrorTask1.value
            XCTFail("Expected CancellationError for stale #1")
        } catch is CancellationError {
            // Expected
        }

        XCTAssertEqual(manager.activeDisplay?.displayID, 4002)
        XCTAssertTrue(manager.isHardwareMirrorActive)
        XCTAssertEqual(manager.mirroredPhysicalDisplayID, 100)
        XCTAssertEqual(runtime.destroyedTokens, [4001])
        XCTAssertEqual(mirrorController.recordedUnmirrorCalls.count, unmirrorCountAfter2Established)

        await manager.stopAndDestroyDisplayAsync()
    }
}
