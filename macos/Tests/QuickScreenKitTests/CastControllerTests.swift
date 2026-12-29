import XCTest
@testable import QuickScreenKit

private final class SpyVirtualDisplayManager: VirtualDisplayManaging, @unchecked Sendable {
    var createdCalls: [(deviceID: String, name: String, preset: VirtualDisplayPreset)] = []
    var hardwareMirrorsStarted: [(physicalDisplayID: UInt32, deviceID: String, name: String)] = []
    var rejectNextMode = false
    var updatedPresets: [VirtualDisplayPreset] = []
    var destroyCount = 0
    var asyncDestroyCount = 0
    var activeDisplay: VirtualDisplayHandle?
    var isHardwareMirrorActive: Bool = false
    var mirroredPhysicalDisplayID: UInt32?
    var pauseAsyncDestroy = false
    let pendingAsyncDestroy = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
    var pauseMirror = false
    let pendingMirror = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()

    func createDisplay(forDeviceID deviceID: String, name: String, preset: VirtualDisplayPreset) throws -> VirtualDisplayHandle {
        createdCalls.append((deviceID, name, preset))
        isHardwareMirrorActive = false
        mirroredPhysicalDisplayID = nil
        let handle = VirtualDisplayHandle(
            displayID: 9001,
            serialNumber: 0x12345678,
            deviceID: deviceID,
            preset: preset
        )
        activeDisplay = handle
        return handle
    }

    func startHardwareMirror16x9(
        physicalDisplayID: UInt32,
        forDeviceID deviceID: String,
        name: String
    ) async throws -> VirtualDisplayHandle {
        hardwareMirrorsStarted.append((physicalDisplayID, deviceID, name))
        if pauseMirror {
            pauseMirror = false
            await withCheckedContinuation { continuation in
                pendingMirror.continuation.yield(continuation)
            }
        }
        let handle = VirtualDisplayHandle(
            displayID: 9002,
            serialNumber: 0x87654321,
            deviceID: deviceID,
            preset: .hd1080p60
        )
        activeDisplay = handle
        isHardwareMirrorActive = true
        mirroredPhysicalDisplayID = physicalDisplayID
        return handle
    }

    func updatePreset(_ preset: VirtualDisplayPreset) throws {
        if rejectNextMode { rejectNextMode = false; throw TransportError.connectionFailed("unsupported mode") }
        updatedPresets.append(preset)
        if let current = activeDisplay {
            activeDisplay = VirtualDisplayHandle(
                displayID: current.displayID,
                serialNumber: current.serialNumber,
                deviceID: current.deviceID,
                preset: preset
            )
        }
    }

    func destroyDisplay() {
        destroyCount += 1
        activeDisplay = nil
        isHardwareMirrorActive = false
        mirroredPhysicalDisplayID = nil
    }

    func stopAndDestroyDisplayAsync() async {
        asyncDestroyCount += 1
        if pauseAsyncDestroy {
            await withCheckedContinuation { continuation in
                pendingAsyncDestroy.continuation.yield(continuation)
            }
        }
        destroyDisplay()
    }
}

private final class SpyScreenCapturer: ScreenCapturing, @unchecked Sendable {
    var hardwareHEVC = true
    func supportsHardwareHEVC(width: Int, height: Int, fps: Int) -> Bool { hardwareHEVC }
    enum RecordedTarget: Equatable {
        case display(UInt32)
        case window(UInt32)
    }

    var startedDisplays: [(displayID: UInt32, width: Int, height: Int, fps: Int, codec: VideoCodec, preservesAspectRatio: Bool)] = []
    var startedTargets: [(target: RecordedTarget, width: Int, height: Int, fps: Int, codec: VideoCodec, hasFallbackAudio: Bool)] = []
    var startedQualityTiers: [StreamQualityTier] = []
    var qualityUpdates: [(bitrateKbps: Int, quality: Float)] = []
    var windowClosedHandlers: [UInt32: @Sendable () -> Void] = [:]
    var fallbackAudioHandlers: [(@Sendable (EncodedAudioPacket) -> Void)?] = []
    var videoFrameHandlers: [@Sendable (EncodedVideoFrame) -> Void] = []
    var failNextStart = false
    var keyFrameRequestCount = 0
    var stopCount = 0
    var pauseStart = false
    let startGate = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
    var pauseStop = false
    let stopGate = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()

    func startCapture(
        target: CaptureTarget,
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        onFrame: @escaping @Sendable (EncodedVideoFrame) -> Void,
        onFallbackAudioPacket: (@Sendable (EncodedAudioPacket) -> Void)?
    ) async throws {
        try await startCapture(
            target: target,
            width: width,
            height: height,
            fps: fps,
            codec: codec,
            qualityTier: .high,
            onFrame: onFrame,
            onFallbackAudioPacket: onFallbackAudioPacket
        )
    }

    func startCapture(
        target: CaptureTarget,
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        qualityTier: StreamQualityTier,
        onFrame: @escaping @Sendable (EncodedVideoFrame) -> Void,
        onFallbackAudioPacket: (@Sendable (EncodedAudioPacket) -> Void)?
    ) async throws {
        if pauseStart {
            pauseStart = false
            await withCheckedContinuation { continuation in
                startGate.continuation.yield(continuation)
            }
        }
        if failNextStart { throw TransportError.connectionLost }
        startedQualityTiers.append(qualityTier)
        videoFrameHandlers.append(onFrame)
        fallbackAudioHandlers.append(onFallbackAudioPacket)
        switch target {
        case .display(let id, let preservesAspectRatio):
            startedDisplays.append((id, width, height, fps, codec, preservesAspectRatio))
            startedTargets.append((.display(id), width, height, fps, codec, onFallbackAudioPacket != nil))
        case .window(let id, let onClosed):
            startedTargets.append((.window(id), width, height, fps, codec, onFallbackAudioPacket != nil))
            windowClosedHandlers[id] = onClosed
        }
    }

    func updateEncodingQuality(bitrateKbps: Int, quality: Float) {
        qualityUpdates.append((bitrateKbps, quality))
    }

    func requestKeyFrame() {
        keyFrameRequestCount += 1
    }

    func stopCapture() async {
        if pauseStop {
            pauseStop = false
            await withCheckedContinuation { continuation in
                stopGate.continuation.yield(continuation)
            }
        }
        stopCount += 1
    }
}

private final class SpyAudioCapturer: AudioCapturing, @unchecked Sendable {
    var startCalls: [(scope: AudioCaptureScope, muteLocalOutput: Bool)] = []
    var startMuteStates: [Bool] { startCalls.map(\.muteLocalOutput) }
    var startScopes: [AudioCaptureScope] { startCalls.map(\.scope) }
    var updatedMuteStates: [Bool] = []
    var stopCount = 0
    var isRunning = false
    var primaryTapActive = true
    var failAudioStart = false
    var pauseThenFail = false
    let startGate = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
    var emitPacket: (@Sendable (EncodedAudioPacket) -> Void)?

    var isPrimaryTapActive: Bool { primaryTapActive }

    func startCapture(
        scope: AudioCaptureScope,
        muteLocalOutput: Bool,
        onAudioPacket: @escaping @Sendable (EncodedAudioPacket) -> Void
    ) async throws {
        startCalls.append((scope, muteLocalOutput))
        if pauseThenFail {
            pauseThenFail = false
            await withCheckedContinuation { startGate.continuation.yield($0) }
            throw TransportError.connectionLost
        }
        if failAudioStart { throw TransportError.connectionLost }
        emitPacket = onAudioPacket
        isRunning = true
    }

    func updateMuteLocalOutput(_ muted: Bool) throws {
        updatedMuteStates.append(muted)
    }

    func stopCapture() {
        if isRunning {
            stopCount += 1
            isRunning = false
        }
    }
}

/// Suspend one send until the test explicitly releases it. The peer stream
/// can then prove progress without relying on relative network delays.
private actor MediaSendProbe {
    let blockedID: UInt32?
    private var hold: CheckedContinuation<Void, Never>?
    private var released = false
    private var startedCount = 0
    private var delivered: [UInt32] = []
    private var cancelled: [UInt32] = []

    init(blocking id: UInt32? = nil) { blockedID = id }

    func send(_ id: UInt32) async {
        startedCount += 1
        if id == blockedID && !released {
            await withCheckedContinuation { hold = $0 }
        }
        if Task.isCancelled { cancelled.append(id) } else { delivered.append(id) }
    }

    func release() {
        released = true
        hold?.resume()
        hold = nil
    }

    func expect(_ expected: [UInt32], held: Bool = false, cancelled expectedCancelled: [UInt32] = [],
                file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while (held && hold == nil || delivered.count < expected.count || cancelled.count < expectedCancelled.count)
                && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertEqual(hold != nil, held, file: file, line: line)
        XCTAssertEqual(delivered, expected, file: file, line: line)
        XCTAssertEqual(cancelled, expectedCancelled, file: file, line: line)
        XCTAssertEqual(startedCount, expected.count + expectedCancelled.count + (held ? 1 : 0), file: file, line: line)
    }
}

private final class FakeCastTransport: CastTransporting, @unchecked Sendable {
    var output: DisplayState?
    var requests = [String]()
    func displayStateJSON() -> Data? { output.flatMap { try? JSONEncoder().encode($0) } }
    func selectDisplay(id: String) async throws { requests.append(id) }
    private let profileLock = NSLock()
    private var profiles: [DirectVideoProfile] = []
    var videoProfiles: [DirectVideoProfile] { profileLock.withLock { profiles } }
    var blockProfile: MediaSendProbe?
    func sendVideoProfile(_ profile: DirectVideoProfile) async {
        let count = profileLock.withLock {
            profiles.append(profile)
            return profiles.count
        }
        if let blockProfile { await blockProfile.send(UInt32(count)) }
    }
    var holdHandshake = false
    let pending = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
    var failAudioCommand = false
    var nextOutcome: HandshakeOutcome = .welcome(SessionWelcome(
        sessionID: "sess-1",
        sessionToken: "tok-abc",
        selectedCodec: .h265,
        udpMediaPort: 9871,
        initialBitrateKbps: 16000,
        gracePeriodSeconds: 15
    ))
    var pinWelcome = SessionWelcome(
        sessionID: "sess-pin",
        sessionToken: "tok-pin",
        selectedCodec: .h264,
        udpMediaPort: 9871,
        initialBitrateKbps: 12000,
        gracePeriodSeconds: 15
    )
    var submittedPins: [String] = []
    var resumeAttempts = 0
    var succeedResumeOnAttempt: Int? = nil
    var resumeDelay: Duration? = nil
    var switchModeCalls: [(mode: CastMode, width: Int, height: Int, fps: Int)] = []
    var setAudioCalls: [Bool] = []
    var qualityCalls: [DirectAudioQuality] = []
    var sentVideoFrames: [EncodedVideoFrame] = []
    var videoSendDelay: Duration? = nil
    var videoProbe: MediaSendProbe?
    var audioProbe: MediaSendProbe?
    var sentAudioPackets: [EncodedAudioPacket] = []
    var disconnectReasons: [DisconnectReason] = []
    var lastConnectRequest: CastHandshakeRequest?
    var connectedDeviceID: String?
    var eventHandler: (@Sendable (TransportEvent) -> Void)?
    var allEventHandlers: [@Sendable (TransportEvent) -> Void] = []

    func connect(
        device: DiscoveredDevice,
        request: CastHandshakeRequest,
        eventHandler: @escaping @Sendable (TransportEvent) -> Void
    ) async throws -> HandshakeOutcome {
        self.lastConnectRequest = request
        self.eventHandler = eventHandler
        self.allEventHandlers.append(eventHandler)
        if holdHandshake {
            await withCheckedContinuation { continuation in
                pending.continuation.yield(continuation)
            }
        }
        if case .welcome = nextOutcome {
            self.connectedDeviceID = device.id
        }
        return nextOutcome
    }

    func submitPin(_ pin: String) async throws -> SessionWelcome {
        submittedPins.append(pin)
        return pinWelcome
    }

    func resumeSession(device: DiscoveredDevice, sessionID: String, sessionToken: String) async throws -> SessionResumeOK {
        resumeAttempts += 1
        if let delay = resumeDelay {
            try await Task.sleep(for: delay)
        }
        if let target = succeedResumeOnAttempt, resumeAttempts >= target {
            return SessionResumeOK(udpMediaPort: 9871)
        }
        throw TransportError.connectionLost
    }

    func sendSwitchMode(mode: CastMode, width: Int, height: Int, fps: Int) async throws {
        switchModeCalls.append((mode, width, height, fps))
    }

    func sendSetAudio(enabled: Bool) async throws {
        setAudioCalls.append(enabled)
        if failAudioCommand { throw TransportError.connectionLost }
    }

    func sendAudioQuality(_ quality: DirectAudioQuality) async throws {
        qualityCalls.append(quality)
    }

    func sendVideoFrame(_ frame: EncodedVideoFrame) async {
        if let videoProbe { return await videoProbe.send(frame.frameID) }
        if let delay = videoSendDelay {
            try? await Task.sleep(for: delay)
        }
        sentVideoFrames.append(frame)
    }
    func sendAudioPacket(_ packet: EncodedAudioPacket) async {
        if let audioProbe { return await audioProbe.send(packet.ptsMs) }
        sentAudioPackets.append(packet)
    }

    func disconnect(reason: DisconnectReason) async {
        connectedDeviceID = nil
        disconnectReasons.append(reason)
    }

    func emit(_ event: TransportEvent) {
        eventHandler?(event)
    }
}

@MainActor
final class CastControllerTests: XCTestCase {
    private let sampleTV = DiscoveredDevice(
        id: "qs-8f4a21c9",
        roomName: "302 观澜会议室",
        organizationName: "Wujie Studio",
        host: "192.168.1.88",
        port: 9870
    )

    private let sampleWindows: [ShareableWindowInfo] = [
        ShareableWindowInfo(
            id: 501,
            title: "Q4 Product Roadmap — Keynote",
            appName: "Keynote",
            bundleIdentifier: "com.apple.iWork.Keynote",
            owningPID: 4201,
            width: 2880,
            height: 1800,
            isOnScreen: true
        ),
        ShareableWindowInfo(
            id: 502,
            title: "QuickScreen Demo - Safari",
            appName: "Safari",
            bundleIdentifier: "com.apple.Safari",
            owningPID: 4202,
            width: 1201,
            height: 801,
            isOnScreen: true
        ),
        ShareableWindowInfo(
            id: 503,
            title: "Mini Calculator",
            appName: "Calculator",
            bundleIdentifier: "com.apple.calculator",
            owningPID: 4203,
            width: 220,
            height: 180,
            isOnScreen: true
        )
    ]

    private func makeController(
        vdisplay: SpyVirtualDisplayManager = SpyVirtualDisplayManager(),
        capture: SpyScreenCapturer = SpyScreenCapturer(),
        audio: SpyAudioCapturer = SpyAudioCapturer(),
        transport: FakeCastTransport = FakeCastTransport(),
        windows: [ShareableWindowInfo]? = nil,
        tickInterval: Duration = .milliseconds(10)
    ) -> (CastController, SpyVirtualDisplayManager, SpyScreenCapturer, SpyAudioCapturer, FakeCastTransport) {
        let providedWindows = windows ?? sampleWindows
        let controller = CastController(
            virtualDisplay: vdisplay,
            screenCapturer: capture,
            audioCapturer: audio,
            transport: transport,
            physicalDisplaysProvider: {
                [
                    PhysicalDisplayInfo(id: 100, name: "Built-in Retina", width: 3024, height: 1964, isMain: true),
                    PhysicalDisplayInfo(id: 200, name: "Studio Display", width: 5120, height: 2880, isMain: false)
                ]
            },
            shareableWindowsProvider: { providedWindows },
            graceTickInterval: tickInterval
        )
        return (controller, vdisplay, capture, audio, transport)
    }

    func testRejectedRemoteModePreservesWorkingDesktopAndConnection() async throws {
        let (controller, manager, capture, audio, wire) = makeController()
        let wide = DisplayTarget(id:"wide",width:3440,height:1440,logicalWidth:3440,logicalHeight:1440,hz:60)
        let tall = DisplayTarget(id:"tall",width:2160,height:3840,logicalWidth:1080,logicalHeight:1920,hz:60)
        wire.output = DisplayState(current:wide)
        controller.audioToTVEnabled = true
        await controller.connect(to:sampleTV)
        manager.rejectNextMode = true
        wire.output = DisplayState(current:tall)
        await controller.refreshRemoteDisplay()
        XCTAssertTrue(controller.isCasting)
        XCTAssertEqual(manager.activeDisplay?.preset.pixelWidth,3440)
        XCTAssertEqual(capture.startedDisplays.last?.height,1440)
        XCTAssertEqual(audio.startMuteStates,[true])
        XCTAssertNotNil(controller.lastError)
        await controller.disconnect()
    }

    func testHiDPIPresetSurvivesDisplayHandshakeAndLiveScaleChanges() async throws {
        let (controller, display, capture, audio, wire) = makeController()
        // Legacy preset chosen before the receiver supplies its real display.
        await controller.updateExtendPreset(to: .uhd4KHiDPI)
        wire.output = DisplayState(current: DisplayTarget(id: "mini", width: 5120, height: 2880,
                                                         logicalWidth: 2560, logicalHeight: 1440, hz: 60))
        controller.audioToTVEnabled = true
        await controller.connect(to: sampleTV)
        XCTAssertEqual(controller.desktopScale, 200)
        XCTAssertEqual(display.activeDisplay?.preset.logicalWidth, 1920)
        for (scale, logical, backing) in [(200, 1920, 3840), (150, 2560, 5120), (100, 3840, 3840)] {
            await controller.updateDesktop(shortEdge: 0, scale: scale)
            let mode = try XCTUnwrap(display.activeDisplay?.preset)
            XCTAssertEqual(mode.isHiDPI, scale != 100)
            XCTAssertEqual(mode.logicalWidth, logical)
            XCTAssertEqual(mode.backingPixelWidth, backing)
            XCTAssertEqual(capture.startedDisplays.last?.width, 3840)
            XCTAssertEqual(capture.startedDisplays.last?.height, 2160)
        }
        XCTAssertEqual(audio.startMuteStates, [true])
        await controller.disconnect()
    }

    func testAuthenticatedScreenOverridesDiscoveryAndSwitchesWithoutAudioRestart() async throws {
        let (controller, vdisplay, capture, audio, wire) = makeController()
        let wide = DisplayTarget(id:"wide",width:3440,height:1440,logicalWidth:3440,logicalHeight:1440,hz:60)
        let tall = DisplayTarget(id:"tall",width:2160,height:3840,logicalWidth:1080,logicalHeight:1920,hz:60)
        var device = sampleTV
        device.displayPixels = "2560x1600@60"
        wire.output = DisplayState(current:wide)
        controller.audioToTVEnabled = true
        await controller.connect(to:device)
        XCTAssertEqual(wire.lastConnectRequest?.width,2560)
        XCTAssertEqual(vdisplay.createdCalls.first?.preset.pixelWidth,3440)
        XCTAssertEqual(capture.startedDisplays.last?.height,1440)
        await controller.selectRemoteDisplay("tall")
        XCTAssertTrue(wire.requests.isEmpty)
        wire.output = DisplayState(current:wide,choices:[wide,tall])
        await controller.refreshRemoteDisplay()
        await controller.selectRemoteDisplay("tall")
        XCTAssertEqual(wire.requests,["tall"])
        XCTAssertTrue(vdisplay.updatedPresets.isEmpty)
        wire.output = DisplayState(current:nil,choices:[tall])
        await controller.refreshRemoteDisplay()
        XCTAssertNil(controller.desktopFit(for:device))
        XCTAssertTrue(vdisplay.updatedPresets.isEmpty)
        XCTAssertTrue(controller.isCasting)
        wire.output = DisplayState(current:tall,choices:[wide,tall])
        await controller.refreshRemoteDisplay()
        XCTAssertEqual(vdisplay.updatedPresets.last?.pixelHeight,3840)
        XCTAssertEqual(capture.startedDisplays.last?.width,2160)
        XCTAssertEqual(capture.startedDisplays.last?.height,3840)
        XCTAssertEqual(audio.startMuteStates,[true])
        await controller.updateDesktop(shortEdge:1080, scale:100)
        XCTAssertEqual(vdisplay.updatedPresets.last?.logicalHeight,1920)
        XCTAssertEqual(capture.startedDisplays.last?.width,1080)
        XCTAssertEqual(audio.startMuteStates,[true])
        await controller.disconnect()
        XCTAssertNil(controller.remoteDisplay)
    }

    func testExtendMode4KHiDPICreatesVirtualDisplayCapturesAndMutesLocalAudio() async throws {
        let (controller, vdisplay, capture, audio, _) = makeController()
        controller.selectedMode = .extend
        controller.selectedPreset = .uhd4KHiDPI
        controller.audioToTVEnabled = true
        controller.dualAudioEnabled = false

        await controller.connect(to: sampleTV)

        guard case .streaming(let session) = controller.state else {
            return XCTFail("Expected streaming state, got \(controller.state)")
        }
        XCTAssertEqual(session.device.id, "qs-8f4a21c9")
        XCTAssertEqual(session.codec, .h265)
        XCTAssertEqual(vdisplay.createdCalls.count, 1)
        XCTAssertEqual(vdisplay.createdCalls[0].deviceID, "qs-8f4a21c9")
        XCTAssertEqual(vdisplay.createdCalls[0].preset, .uhd4KHiDPI)
        XCTAssertEqual(capture.startedDisplays.first?.displayID, 9001)
        XCTAssertEqual(capture.startedDisplays.first?.width, 3840)
        XCTAssertEqual(capture.startedDisplays.first?.height, 2160)
        XCTAssertEqual(audio.startMuteStates, [true])
    }

    func testPinRequiredFlowAuthenticatesAndStartsStreaming() async throws {
        let transport = FakeCastTransport()
        transport.nextOutcome = .pinChallenge(nonce: "nonce-42")
        let (controller, _, capture, _, _) = makeController(transport: transport)
        controller.selectedMode = .mirror

        await controller.connect(to: sampleTV)
        XCTAssertEqual(controller.state, .pinRequired(device: sampleTV, nonce: "nonce-42"))
        XCTAssertTrue(capture.startedDisplays.isEmpty)

        await controller.submitPin("4829")
        XCTAssertEqual(transport.submittedPins, ["4829"])
        guard case .streaming(let session) = controller.state else {
            return XCTFail("Expected streaming after PIN submit, got \(controller.state)")
        }
        XCTAssertEqual(session.sessionID, "sess-pin")
        XCTAssertEqual(capture.startedDisplays.count, 1)
    }

    func testHotSwitchBetweenExtendAndMirrorAndAudioToggle() async throws {
        let (controller, vdisplay, capture, audio, transport) = makeController()
        controller.selectedMode = .extend
        controller.selectedPreset = .hd1080p60
        controller.audioToTVEnabled = true
        controller.dualAudioEnabled = false

        await controller.connect(to: sampleTV)
        XCTAssertNotNil(vdisplay.activeDisplay)

        // Hot-switch to Mirror mode on second monitor
        controller.selectedMirrorDisplayID = 200
        await controller.switchMode(to: .mirror)

        XCTAssertNil(vdisplay.activeDisplay)
        XCTAssertEqual(vdisplay.destroyCount, 1)
        XCTAssertEqual(transport.switchModeCalls.last?.mode, .mirror)
        XCTAssertEqual(capture.startedDisplays.last?.displayID, 200)

        // Enable dual audio while streaming -> updates mute to false
        await controller.setDualAudio(true)
        XCTAssertEqual(audio.updatedMuteStates, [false])

        // Turn off audio forwarding -> stops audio tap & notifies TV
        await controller.setAudioToTV(false)
        XCTAssertEqual(transport.setAudioCalls.last, false)
        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(audio.stopCount, 2)
    }

    func testTransientWifiDropKeepsVirtualDisplayAliveAndResumesWithin15Seconds() async throws {
        let transport = FakeCastTransport()
        transport.succeedResumeOnAttempt = 2
        let (controller, vdisplay, capture, _, _) = makeController(
            transport: transport,
            tickInterval: .milliseconds(15)
        )
        controller.selectedMode = .extend
        controller.selectedPreset = .uhd4KHiDPI

        await controller.connect(to: sampleTV)
        XCTAssertNotNil(vdisplay.activeDisplay)

        // Simulate Wi-Fi drop
        transport.emit(.connectionDropped)
        try await Task.sleep(for: .milliseconds(5))

        // Virtual display MUST remain alive during grace window!
        XCTAssertEqual(vdisplay.destroyCount, 0)
        XCTAssertNotNil(vdisplay.activeDisplay)

        // Wait for reconnect to succeed on attempt 2
        try await Task.sleep(for: .milliseconds(120))

        guard case .streaming = controller.state else {
            return XCTFail("Expected resumed streaming state, got \(controller.state)")
        }
        XCTAssertEqual(vdisplay.destroyCount, 0)
        XCTAssertNotNil(vdisplay.activeDisplay)
        XCTAssertGreaterThanOrEqual(transport.resumeAttempts, 2)
        XCTAssertGreaterThanOrEqual(capture.startedDisplays.count, 2)
    }

    func testWifiDropGraceExpiryAfter15SecondsTearsDownVirtualDisplay() async throws {
        let transport = FakeCastTransport()
        transport.succeedResumeOnAttempt = nil // never recovers
        let (controller, vdisplay, _, audio, _) = makeController(
            transport: transport,
            tickInterval: .milliseconds(5)
        )
        controller.selectedMode = .extend
        controller.selectedPreset = .hd1080p60
        controller.audioToTVEnabled = true

        await controller.connect(to: sampleTV)
        XCTAssertNotNil(vdisplay.activeDisplay)

        transport.emit(.connectionDropped)

        // The timer runs on the main actor, which may be busy during the display tests.
        let deadline = ContinuousClock.now + .seconds(2)
        while controller.state != .idle && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(vdisplay.destroyCount, 1)
        XCTAssertNil(vdisplay.activeDisplay)
        XCTAssertEqual(audio.stopCount, 1)
    }

    func testImmediateTeardownOnExplicitDisconnectSleepAndPreemption() async throws {
        // 1. Explicit disconnect
        do {
            let (controller, vdisplay, _, audio, transport) = makeController()
            controller.selectedMode = .extend
            controller.audioToTVEnabled = true
            await controller.connect(to: sampleTV)
            await controller.disconnect()
            XCTAssertEqual(controller.state, .idle)
            XCTAssertEqual(vdisplay.destroyCount, 1)
            XCTAssertEqual(audio.stopCount, 1)
            XCTAssertEqual(transport.disconnectReasons, [.userDisconnect])
        }

        // 2. Host sleep / screen lock
        do {
            let (controller, vdisplay, _, audio, transport) = makeController()
            controller.selectedMode = .extend
            controller.audioToTVEnabled = true
            await controller.connect(to: sampleTV)
            await controller.handleSystemSleepOrScreenLock()
            XCTAssertEqual(controller.state, .idle)
            XCTAssertEqual(vdisplay.destroyCount, 1)
            XCTAssertEqual(audio.stopCount, 1)
            XCTAssertEqual(transport.disconnectReasons, [.hostSleep])
        }

        // 3. Preempted by another client
        do {
            let (controller, vdisplay, _, audio, transport) = makeController()
            controller.selectedMode = .extend
            controller.audioToTVEnabled = true
            await controller.connect(to: sampleTV)
            transport.emit(.preempted(byClientName: "Alice's MacBook Air"))
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(controller.state, .preempted(by: "Alice's MacBook Air"))
            XCTAssertEqual(vdisplay.destroyCount, 1)
            XCTAssertEqual(audio.stopCount, 1)
        }
    }

    func testForceIdrEventTriggersKeyFrameRequest() async throws {
        let (controller, _, capture, _, transport) = makeController()
        controller.selectedMode = .mirror
        await controller.connect(to: sampleTV)

        transport.emit(.forceKeyFrameRequested)
        try await Task.sleep(for: .milliseconds(20))

        XCTAssertEqual(capture.keyFrameRequestCount, 1)
    }

    func testAppWindowConnectUsesEvenFittedResolutionWindowTargetAndPerAppAudioScope() async throws {
        let (controller, vdisplay, capture, audio, transport) = makeController()
        controller.selectedMode = .appWindow
        controller.audioToTVEnabled = true
        controller.dualAudioEnabled = false

        await controller.refreshShareableWindows()
        XCTAssertEqual(controller.shareableWindows.count, 3)

        // Select Keynote (2880x1800 -> fits 1920x1080 as 1728x1080, even)
        await controller.selectShareableWindow(sampleWindows[0])
        XCTAssertEqual(controller.selectedWindowID, 501)
        XCTAssertEqual(controller.selectedWindow?.appName, "Keynote")

        await controller.connect(to: sampleTV)

        guard case .streaming(let session) = controller.state else {
            return XCTFail("Expected streaming state, got \(controller.state)")
        }
        XCTAssertEqual(session.mode, .appWindow)
        XCTAssertEqual(session.width, 1728)
        XCTAssertEqual(session.height, 1080)
        XCTAssertEqual(session.width % 2, 0)
        XCTAssertEqual(session.height % 2, 0)
        XCTAssertEqual(transport.lastConnectRequest?.desiredMode, .appWindow)
        XCTAssertEqual(vdisplay.createdCalls.count, 0)
        XCTAssertNil(vdisplay.activeDisplay)

        // Video target is window 501; audio scope MUST be .application(pid: 4201), NEVER .systemGlobal!
        XCTAssertEqual(capture.startedTargets.last?.target, .window(501))
        XCTAssertEqual(capture.startedTargets.last?.width, 1728)
        XCTAssertEqual(capture.startedTargets.last?.height, 1080)
        XCTAssertEqual(audio.startScopes, [.application(pid: 4201)])
        XCTAssertEqual(audio.startMuteStates, [true])
        XCTAssertFalse(audio.startScopes.contains(.systemGlobal))
    }

    func testAppWindowResolutionNormalizationClampsMinAndEnforcesEvenDimensions() {
        let big = CastController.normalizedWindowResolution(sourceWidth: 2880, sourceHeight: 1800)
        XCTAssertEqual(big.width, 1728)
        XCTAssertEqual(big.height, 1080)

        let odd = CastController.normalizedWindowResolution(sourceWidth: 1201, sourceHeight: 801)
        XCTAssertEqual(odd.width, 1200)
        XCTAssertEqual(odd.height, 800)
        XCTAssertEqual(odd.width % 2, 0)
        XCTAssertEqual(odd.height % 2, 0)

        let tiny = CastController.normalizedWindowResolution(sourceWidth: 220, sourceHeight: 180)
        XCTAssertEqual(tiny.width, 320)
        XCTAssertEqual(tiny.height, 240)
    }

    func testHotSwitchWindowAToWindowBUpdatesVideoTargetResolutionAndAudioPID() async throws {
        let (controller, _, capture, audio, transport) = makeController()
        controller.selectedMode = .appWindow
        controller.audioToTVEnabled = true

        await controller.refreshShareableWindows()
        await controller.selectShareableWindow(sampleWindows[0])
        await controller.connect(to: sampleTV)

        XCTAssertEqual(capture.startedTargets.last?.target, .window(501))
        XCTAssertEqual(audio.startScopes.last, .application(pid: 4201))

        // Hot-switch mid-stream to Safari window 502 (1201x801 -> 1200x800, PID 4202)
        await controller.selectShareableWindow(sampleWindows[1])

        XCTAssertEqual(capture.startedTargets.last?.target, .window(502))
        XCTAssertEqual(capture.startedTargets.last?.width, 1200)
        XCTAssertEqual(capture.startedTargets.last?.height, 800)
        XCTAssertEqual(transport.switchModeCalls.last?.mode, .appWindow)
        XCTAssertEqual(transport.switchModeCalls.last?.width, 1200)
        XCTAssertEqual(transport.switchModeCalls.last?.height, 800)
        XCTAssertEqual(audio.startScopes, [.application(pid: 4201), .application(pid: 4202)])

        // Stale onClosed callback from Window A (501) MUST NOT terminate active Window B (502) stream
        capture.windowClosedHandlers[501]?()
        try await Task.sleep(for: .milliseconds(25))
        guard case .streaming(let session) = controller.state else {
            return XCTFail("Stale closure from old window must not stop current stream")
        }
        XCTAssertEqual(session.windowID, 502)
    }


    func testReviewSwitchThenAudio() async throws {
        let (controller, _, capture, audio, transport) = makeController()
        controller.selectedMode = .mirror
        controller.selectedPreset = .hd1080p60
        controller.audioToTVEnabled = false
        await controller.refreshShareableWindows()
        await controller.connect(to: sampleTV)
        await controller.selectShareableWindow(sampleWindows[0])
        capture.pauseStart = true
        let task = Task { @MainActor in await controller.switchMode(to: .appWindow) }
        var it = capture.startGate.stream.makeAsyncIterator()
        let paused = await it.next()
        await controller.setAudioToTV(true)
        if audio.startScopes.last == .systemGlobal {
            audio.emitPacket?(EncodedAudioPacket(ptsMs: 10, sampleRate: 48_000, channels: 2, payload: Data([1, 2, 3, 4])))
        }
        try? await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(audio.startScopes.contains(.systemGlobal), "system audio capture started while switching to window")
        XCTAssertEqual(transport.sentAudioPackets.count, 0, "desktop audio sent to transport")
        paused?.resume()
        await task.value
        await controller.disconnect()
    }

    func testHotSwitchFromExtendToAppWindowDestroysVirtualDisplayAndScopesAudioToPID() async throws {
        let (controller, vdisplay, capture, audio, transport) = makeController()
        controller.selectedMode = .extend
        controller.selectedPreset = .hd1080p60
        controller.audioToTVEnabled = true

        await controller.refreshShareableWindows()
        await controller.connect(to: sampleTV)
        XCTAssertNotNil(vdisplay.activeDisplay)
        XCTAssertEqual(audio.startScopes, [.systemGlobal])

        // Select Keynote window and hot-switch to .appWindow
        await controller.selectShareableWindow(sampleWindows[0])
        await controller.switchMode(to: .appWindow)

        XCTAssertNil(vdisplay.activeDisplay)
        XCTAssertEqual(vdisplay.destroyCount, 1)
        XCTAssertEqual(capture.startedTargets.last?.target, .window(501))
        XCTAssertEqual(transport.switchModeCalls.last?.mode, .appWindow)
        XCTAssertEqual(audio.startScopes, [.systemGlobal, .application(pid: 4201)])

        // Hot-switch from .appWindow to .mirror restores .systemGlobal audio scope
        await controller.switchMode(to: .mirror)
        XCTAssertEqual(audio.startScopes.last, .systemGlobal)
        XCTAssertEqual(transport.switchModeCalls.last?.mode, .mirror)
    }

    func testAppWindowPreservesSelectedWindowIDAcross15sGraceReconnect() async throws {
        let transport = FakeCastTransport()
        transport.succeedResumeOnAttempt = 2
        let (controller, _, capture, audio, _) = makeController(
            transport: transport,
            tickInterval: .milliseconds(15)
        )
        controller.selectedMode = .appWindow
        controller.audioToTVEnabled = true

        await controller.refreshShareableWindows()
        await controller.selectShareableWindow(sampleWindows[1])
        await controller.connect(to: sampleTV)
        XCTAssertEqual(capture.startedTargets.last?.target, .window(502))

        // Simulate transient Wi-Fi drop
        transport.emit(.connectionDropped)
        try await Task.sleep(for: .milliseconds(120))

        guard case .streaming(let resumedSession) = controller.state else {
            return XCTFail("Expected resumed streaming state, got \(controller.state)")
        }
        XCTAssertEqual(controller.selectedWindowID, 502)
        XCTAssertEqual(resumedSession.mode, .appWindow)
        XCTAssertEqual(resumedSession.windowID, 502)
        XCTAssertEqual(capture.startedTargets.count, 2)
        XCTAssertEqual(capture.startedTargets.last?.target, .window(502))
        XCTAssertFalse(audio.startScopes.contains(.systemGlobal))
    }

    func testMidStreamWindowClosureStopsSessionRestoresAudioAndReportsError() async throws {
        let (controller, _, capture, audio, transport) = makeController()
        controller.selectedMode = .appWindow
        controller.audioToTVEnabled = true

        await controller.refreshShareableWindows()
        await controller.selectShareableWindow(sampleWindows[0])
        await controller.connect(to: sampleTV)

        guard let onClosed = capture.windowClosedHandlers[501] else {
            return XCTFail("Expected onClosed callback registered for window 501")
        }

        // Simulate user closing the shared app window mid-stream
        onClosed()
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(controller.lastError, "所共享的应用窗口已关闭，投屏已自动结束")
        XCTAssertEqual(audio.stopCount, 1)
        XCTAssertFalse(transport.disconnectReasons.isEmpty)
    }

    func testAppWindowFallbackAudioGatingPreventsDuplicatePacketsWhenCoreAudioActive() async throws {
        let (controller, _, capture, audio, transport) = makeController()
        controller.selectedMode = .appWindow
        controller.audioToTVEnabled = true
        audio.primaryTapActive = true

        await controller.refreshShareableWindows()
        await controller.selectShareableWindow(sampleWindows[0])
        await controller.connect(to: sampleTV)
        XCTAssertEqual(controller.audioShareStatus, .appAudioActive(appName: "Keynote", localMuted: true))

        let fallback = try XCTUnwrap(capture.fallbackAudioHandlers.last ?? nil)
        let pkt = EncodedAudioPacket(ptsMs: 10, sampleRate: 48_000, channels: 2, payload: Data([1, 2, 3, 4]))

        // When primary CoreAudio tap is active, SCStream fallback packet MUST be suppressed
        fallback(pkt)
        try await Task.sleep(for: .milliseconds(15))
        XCTAssertEqual(transport.sentAudioPackets.count, 0)

        // R3: Even when primary CoreAudio tap is not yet active, desktop-wide SCStream fallback MUST NOT leak!
        audio.primaryTapActive = false
        fallback(pkt)
        try await Task.sleep(for: .milliseconds(15))
        XCTAssertEqual(transport.sentAudioPackets.count, 0)

        // When audioToTV is turned off, fallback remains suppressed and status becomes .off
        await controller.setAudioToTV(false)
        XCTAssertEqual(controller.audioShareStatus, .off)
        fallback(pkt)
        try await Task.sleep(for: .milliseconds(15))
        XCTAssertEqual(transport.sentAudioPackets.count, 0)
    }

    func testDefaultPresetIs1080p60PerPRD() {
        let (controller, _, _, _, _) = makeController()
        XCTAssertEqual(controller.selectedPreset, .hd1080p60)
    }

    func testDirectVideoProfileFollowsEncoderHintAndResumeWithoutBlockingMedia() async throws {
        let (controller, _, capture, _, transport) = makeController()
        let block = MediaSendProbe(blocking: 1), video = MediaSendProbe()
        transport.blockProfile = block
        transport.videoProbe = video
        transport.succeedResumeOnAttempt = 1
        await controller.connect(to: sampleTV)
        try await block.expect([], held: true)
        let initial = try XCTUnwrap(transport.videoProfiles.first)
        XCTAssertEqual(initial.quality, "hd")
        XCTAssertEqual(initial.bitrateMode, "abr")
        XCTAssertEqual(initial.targetKbps, UInt32(controller.telemetry.bitrateKbps))
        XCTAssertEqual(initial.fps, 60)
        var frame = EncodedVideoFrame(frameID: 9, ptsMs: 0, isKeyFrame: true,
            encoder: .software, codec: .h264, annexBData: Data([1]))
        frame.timing.fps = 24
        frame.timing.targetKbps = 4_567
        let send = try XCTUnwrap(capture.videoFrameHandlers.last)
        send(frame)
        try await video.expect([9])
        await block.release()
        try await block.expect([1, 2])
        XCTAssertEqual(transport.videoProfiles.last?.targetKbps, 4567)
        XCTAssertEqual(transport.videoProfiles.last?.fps, 24)
        send(frame)
        try await video.expect([9, 9])
        controller.updateQualityTier(to: .ultra)
        try await block.expect([1, 2, 3])
        XCTAssertEqual(transport.videoProfiles.last?.quality, "original")
        transport.emit(.bitrateHint(targetKbps: 8765))
        try await block.expect([1, 2, 3, 4])
        XCTAssertEqual(transport.videoProfiles.last?.targetKbps, 8765)
        controller.updateQualityTier(to: .smooth)
        try await block.expect([1, 2, 3, 4, 5])
        let beforeResume = try XCTUnwrap(transport.videoProfiles.last)
        XCTAssertEqual(beforeResume.quality, "smooth")
        transport.emit(.connectionDropped)
        try await block.expect([1, 2, 3, 4, 5, 6])
        XCTAssertEqual(transport.videoProfiles.last?.quality, "smooth")
        XCTAssertEqual(transport.videoProfiles.last?.fps, initial.fps)
        XCTAssertEqual(transport.videoProfiles.last?.targetKbps, beforeResume.targetKbps)
        await controller.disconnect()
    }

    func testAudioQualityIsAppliedOnConnectLiveChangeModeSwitchAndResume() async throws {
        let (controller, _, _, audio, transport) = makeController()
        transport.succeedResumeOnAttempt = 1
        XCTAssertEqual(controller.audioQuality, .khz24)
        await controller.updateAudioQuality(to: .khz16)
        XCTAssertTrue(transport.qualityCalls.isEmpty)
        controller.audioToTVEnabled = true
        await controller.connect(to: sampleTV)
        XCTAssertEqual(transport.qualityCalls, [.khz16])
        await controller.updateAudioQuality(to: .khz32)
        XCTAssertEqual(transport.qualityCalls, [.khz16, .khz32])
        XCTAssertEqual(audio.startCalls.count, 1)
        XCTAssertTrue(transport.setAudioCalls.isEmpty)
        await controller.switchMode(to: .mirror)
        XCTAssertEqual(transport.qualityCalls, [.khz16, .khz32, .khz32])
        await controller.updateAudioQuality(to: .khz48)
        transport.emit(.connectionDropped)
        for _ in 0..<120 {
            if transport.qualityCalls.count == 5, case .streaming = controller.state { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(transport.qualityCalls, [.khz16, .khz32, .khz32, .khz48, .khz48])
        XCTAssertTrue(audio.isRunning)
        await controller.disconnect()
    }

    func testAudioChoiceChangedDuringHandshakeReachesReceiverBeforeFirstPacket() async throws {
        for enabled in [true, false] {
            let (controller, _, _, audio, transport) = makeController()
            controller.audioToTVEnabled = !enabled
            transport.holdHandshake = true
            let connecting = Task { await controller.connect(to: sampleTV) }
            var iterator = transport.pending.stream.makeAsyncIterator()
            let pending = await iterator.next()
            let resume = try XCTUnwrap(pending)
            XCTAssertEqual(transport.lastConnectRequest?.audioEnabled, !enabled)
            await controller.setAudioToTV(enabled)
            XCTAssertFalse(audio.isRunning)
            resume.resume()
            await connecting.value
            XCTAssertEqual(transport.setAudioCalls, [enabled])
            XCTAssertEqual(audio.isRunning, enabled)
            XCTAssertEqual(audio.startCalls.count, enabled ? 1 : 0)
            await controller.disconnect()
        }
    }

    func testAudioToTVDefaultsToDisabledOnFreshControllerAndConnect() async throws {
        let (controller, _, _, audio, transport) = makeController()
        XCTAssertFalse(controller.audioToTVEnabled)
        XCTAssertEqual(controller.audioShareStatus, .off)

        await controller.connect(to: sampleTV)

        guard case .streaming = controller.state else {
            return XCTFail("Expected streaming state, got \(controller.state)")
        }
        XCTAssertEqual(transport.lastConnectRequest?.audioEnabled, false)
        XCTAssertTrue(audio.startCalls.isEmpty)
        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(controller.audioShareStatus, .off)

        await controller.disconnect()
    }

    func testOldAudioCallbacksStayMutedAfterNewTapStartsOnSameVideo() async throws {
        let (controller, _, _, audio, transport) = makeController()
        let probe = MediaSendProbe()
        transport.audioProbe = probe
        controller.audioToTVEnabled = true
        await controller.connect(to: sampleTV)
        let old = try XCTUnwrap(audio.emitPacket)
        await controller.setAudioToTV(false)
        await controller.setAudioToTV(true)
        old(EncodedAudioPacket(ptsMs: 1, payload: Data([0])))
        audio.emitPacket?(EncodedAudioPacket(ptsMs: 2, payload: Data([0])))
        try await probe.expect([2])
        await controller.disconnect()
    }

    func testOldAudioStartupFailureCannotSilenceReplacementTap() async throws {
        let (controller, _, _, audio, transport) = makeController()
        let probe = MediaSendProbe()
        transport.audioProbe = probe
        await controller.connect(to: sampleTV)
        audio.pauseThenFail = true
        let first = Task { await controller.setAudioToTV(true) }
        var iterator = audio.startGate.stream.makeAsyncIterator()
        let pending = await iterator.next()
        await controller.setAudioToTV(false)
        await controller.setAudioToTV(true)
        pending?.resume()
        await first.value
        XCTAssertEqual(controller.audioShareStatus, .systemAudioActive(localMuted: true))
        audio.emitPacket?(EncodedAudioPacket(ptsMs: 2, payload: Data([0])))
        try await probe.expect([2])
        await controller.disconnect()
    }

    func testSwitchAndReconnectPreserveSessionClockAndRestoreAudioBeforePackets() async throws {
        let (controller, _, capture, audio, transport) = makeController()
        controller.audioToTVEnabled = true
        await controller.connect(to: sampleTV)
        let origin = controller.sessionClock.currentOriginNanoseconds
        await controller.switchMode(to: .mirror)
        XCTAssertEqual(controller.sessionClock.currentOriginNanoseconds, origin)
        transport.succeedResumeOnAttempt = 1
        capture.pauseStart = true
        transport.emit(.connectionDropped)
        var iterator = capture.startGate.stream.makeAsyncIterator()
        let paused = await iterator.next()
        XCTAssertFalse(audio.isRunning, "Restore local sound while no receiver can play it")
        await controller.setAudioToTV(false)
        await controller.setAudioToTV(true)
        XCTAssertFalse(audio.isRunning)
        paused?.resume()
        for _ in 0..<100 {
            if case .streaming = controller.state { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(controller.sessionClock.currentOriginNanoseconds, origin)
        XCTAssertTrue(audio.isRunning)
        XCTAssertEqual(transport.setAudioCalls, [true])
        await controller.disconnect()
    }

    func testExtendReconnectNeverFallsBackToMirrorDisplayWhenVirtualDisplayGone() async throws {
        let transport = FakeCastTransport()
        transport.succeedResumeOnAttempt = 1
        let (controller, vdisplay, capture, audio, _) = makeController(
            transport: transport,
            tickInterval: .milliseconds(15)
        )
        controller.selectedMode = .extend
        await controller.connect(to: sampleTV)
        XCTAssertEqual(capture.startedDisplays.map(\.displayID), [9001])

        // Simulate virtual display vanishing before reconnect completes
        vdisplay.activeDisplay = nil
        transport.emit(.connectionDropped)
        try await Task.sleep(for: .milliseconds(120))

        // Must NEVER fall back to physical mirror display (100 or 200); must tear down to idle
        XCTAssertEqual(capture.startedDisplays.map(\.displayID), [9001])
        XCTAssertEqual(controller.state, .idle)
        XCTAssertFalse(audio.isRunning)
        XCTAssertNotNil(controller.lastError)
    }

    func testReconnectGraceEnforcesMonotonicDeadlineEvenWhenAttemptsAreSlow() async throws {
        let transport = FakeCastTransport()
        transport.succeedResumeOnAttempt = nil
        // Each attempt hangs 80ms; with 15 ticks of 15ms = 225ms total monotonic deadline,
        // old sleep-counting would take 15*(80+15)=1425ms, whereas monotonic deadline expires ~225ms!
        transport.resumeDelay = .milliseconds(80)
        let (controller, vdisplay, _, audio, _) = makeController(
            transport: transport,
            tickInterval: .milliseconds(15)
        )
        controller.selectedMode = .extend
        await controller.connect(to: sampleTV)

        let clock = ContinuousClock()
        let start = clock.now
        transport.emit(.connectionDropped)

        // Wait up to 450ms for monotonic deadline (~225ms) to expire
        for _ in 0..<45 {
            if controller.state == .idle { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let elapsed = start.duration(to: clock.now)

        XCTAssertEqual(controller.state, .idle, "Monotonic deadline must expire even when resume attempts are slow")
        XCTAssertLessThan(elapsed, .milliseconds(450))
        XCTAssertNil(vdisplay.activeDisplay)
        XCTAssertFalse(audio.isRunning)
    }

    func testBoundedSendQueueDropsExcessFramesAndRequestsForceIDR() async throws {
        let transport = FakeCastTransport()
        transport.videoSendDelay = .milliseconds(15)
        let (controller, _, capture, _, _) = makeController(transport: transport)
        controller.selectedMode = .mirror
        await controller.connect(to: sampleTV)

        let onFrame = try XCTUnwrap(capture.videoFrameHandlers.last)
        // Flood 20 frames while each send takes 15ms (queue cap = 8)
        for idx: UInt32 in 0..<20 {
            onFrame(EncodedVideoFrame(
                frameID: idx,
                ptsMs: idx * 16,
                isKeyFrame: idx == 0,
                isCodecConfig: false,
                codec: .h265,
                annexBData: Data([0x00, 0x00, 0x00, 0x01, UInt8(idx)])
            ))
        }

        try await Task.sleep(for: .milliseconds(220))

        XCTAssertGreaterThan(capture.keyFrameRequestCount, 0, "Overflow drops must trigger FORCE_IDR")
        XCTAssertLessThan(transport.sentVideoFrames.count, 20, "Bounded queue must drop excess frames under backpressure")
        // Delivered frame IDs must remain strictly ascending (ordered)
        let deliveredIDs = transport.sentVideoFrames.map(\.frameID)
        XCTAssertEqual(deliveredIDs, deliveredIDs.sorted())
    }

    func testOverflowSuppressesDependentFramesUntilFreshKeyFrame() async throws {
        let transport = FakeCastTransport()
        transport.videoSendDelay = .milliseconds(25)
        let queue = MediaSendQueue(transport: transport, maxVideoFrames: 3)
        func send(_ id: UInt32, config: Bool = false, key: Bool = false) {
            queue.enqueueVideo(EncodedVideoFrame(frameID: id, ptsMs: id * 16, isKeyFrame: key,
                isCodecConfig: config, codec: .h264, annexBData: Data([1])))
        }
        send(0, key: true)
        try await Task.sleep(for: .milliseconds(4))
        send(1, config: true)
        send(2, key: true)
        for id: UInt32 in 3...8 { send(id) }
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertFalse(transport.sentVideoFrames.contains { $0.frameID >= 3 })
        send(9, config: true)
        send(10, key: true)
        send(11)
        let deadline = ContinuousClock.now + .seconds(2)
        while transport.sentVideoFrames.last?.frameID != 11 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(transport.sentVideoFrames.contains { (3...8).contains($0.frameID) })
        XCTAssertEqual(transport.sentVideoFrames.suffix(3).map(\.frameID), [9,10,11])
        queue.close()
    }

    func testPreemptedTearsDownImmediatelyAndNeverAutoReconnects() async throws {
        let transport = FakeCastTransport()
        transport.succeedResumeOnAttempt = 1
        let (controller, vdisplay, _, audio, _) = makeController(
            transport: transport,
            tickInterval: .milliseconds(10)
        )
        controller.selectedMode = .extend
        await controller.connect(to: sampleTV)
        XCTAssertNotNil(vdisplay.activeDisplay)

        // Preempted followed immediately by socket drop must NEVER start reconnect grace!
        transport.emit(.preempted(byClientName: "Bob's Mac"))
        transport.emit(.connectionDropped)
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertEqual(controller.state, .preempted(by: "Bob's Mac"))
        XCTAssertNil(vdisplay.activeDisplay)
        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(transport.resumeAttempts, 0)
    }
}

extension CastControllerTests {
    func testReviewFailureOnInitialCapture() async {
        let (controller, display, capture, _, transport) = makeController()
        capture.failNextStart = true
        await controller.connect(to: sampleTV)
        XCTAssertNil(display.activeDisplay)
        XCTAssertEqual(transport.disconnectReasons.count, 1)
    }

    func testReviewFailureOnSwitchCapture() async {
        let (controller, _, capture, audio, transport) = makeController()
        controller.selectedMode = .mirror
        await controller.connect(to: sampleTV)
        await controller.selectShareableWindow(sampleWindows[0])
        capture.failNextStart = true
        await controller.switchMode(to: .appWindow)
        XCTAssertFalse(controller.isCasting)
        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(transport.disconnectReasons.count, 1)
    }

    func testRecheckMissingMirrorDoesNotStartMainDisplay() async {
        let (controller, _, capture, _, _) = makeController()
        controller.selectedMode = .mirror
        controller.selectedMirrorDisplayID = 999 // previously chosen display is absent
        await controller.connect(to: sampleTV)
        XCTAssertNil(capture.startedDisplays.first?.displayID)
        await controller.disconnect()
    }

    func testRecheckCancelPendingConnectRejectsLateWelcome() async throws {
        let (controller, _, capture, _, transport) = makeController()
        transport.holdHandshake = true
        let task = Task { await controller.connect(to: sampleTV) }
        var iterator = transport.pending.stream.makeAsyncIterator()
        let next = await iterator.next()
        let continuation = try XCTUnwrap(next)
        await controller.disconnect()
        continuation.resume()
        await task.value
        XCTAssertEqual(capture.startedTargets.count, 0)
        await controller.disconnect()
    }

    func testRecheckAudioOffWorksWhenSignalFails() async throws {
        let (controller, _, _, audio, transport) = makeController()
        controller.audioToTVEnabled = true
        await controller.connect(to: sampleTV)
        let emit = try XCTUnwrap(audio.emitPacket)
        transport.failAudioCommand = true
        await controller.setAudioToTV(false)
        if audio.isRunning {
            emit(EncodedAudioPacket(ptsMs: 10, sampleRate: 48_000, channels: 2, payload: Data([1,2,3,4])))
        }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(transport.sentAudioPackets.count, 0)
        await controller.disconnect()
    }

    func testRecheckSilentWindowAfterTapFailure() async throws {
        let (controller, _, capture, audio, transport) = makeController()
        controller.selectedMode = .appWindow
        controller.audioToTVEnabled = true
        audio.primaryTapActive = false
        audio.failAudioStart = true
        await controller.refreshShareableWindows()
        await controller.selectShareableWindow(sampleWindows[0])
        await controller.connect(to: sampleTV)
        if controller.lastError?.contains("音频捕获未启用") == true {
            let fallback = try XCTUnwrap(capture.fallbackAudioHandlers.last ?? nil)
            fallback(EncodedAudioPacket(ptsMs: 10, sampleRate: 48_000, channels: 2, payload: Data([1,2,3,4])))
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertEqual(transport.sentAudioPackets.count, 0)
        }
        await controller.disconnect()
    }

    func testMissingMirrorDuringHandshakeAndBeforeResumeNeverFallsBackToMainDisplay() async throws {
        // 1. Display unplugged DURING handshake
        final class LockedDisplaysBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: [PhysicalDisplayInfo]
            init(_ initial: [PhysicalDisplayInfo]) { self.value = initial }
            func get() -> [PhysicalDisplayInfo] { lock.withLock { value } }
            func set(_ new: [PhysicalDisplayInfo]) { lock.withLock { value = new } }
        }
        let displaysBox = LockedDisplaysBox([
            PhysicalDisplayInfo(id: 100, name: "Built-in Retina", width: 3024, height: 1964, isMain: true),
            PhysicalDisplayInfo(id: 200, name: "Studio Display", width: 5120, height: 2880, isMain: false)
        ])
        let transport = FakeCastTransport()
        transport.holdHandshake = true
        let capture = SpyScreenCapturer()
        let audio = SpyAudioCapturer()
        let controller = CastController(
            virtualDisplay: SpyVirtualDisplayManager(),
            screenCapturer: capture,
            audioCapturer: audio,
            transport: transport,
            physicalDisplaysProvider: { displaysBox.get() },
            shareableWindowsProvider: { [] },
            graceTickInterval: .milliseconds(10)
        )
        controller.selectedMode = .mirror
        controller.selectedMirrorDisplayID = 200

        let connectTask = Task { await controller.connect(to: sampleTV) }
        var iterator = transport.pending.stream.makeAsyncIterator()
        let nextCont = await iterator.next()
        let continuation = try XCTUnwrap(nextCont)

        // Unplug Studio Display (200) while handshake is still in flight
        displaysBox.set([
            PhysicalDisplayInfo(id: 100, name: "Built-in Retina", width: 3024, height: 1964, isMain: true)
        ])
        continuation.resume()
        await connectTask.value

        XCTAssertEqual(controller.state, .idle)
        XCTAssertTrue(controller.lastError?.contains("原显示器已断开，请重新选择") == true)
        XCTAssertTrue(capture.startedDisplays.isEmpty)
        XCTAssertFalse(audio.isRunning)
    }

    func testSleepCancelsPendingConnectAndNewConnectIsNotOverwrittenByStaleWelcome() async throws {
        // 1. Sleep during pending connect cancels handshake and starts 0 captures
        do {
            let (controller, vdisplay, capture, audio, transport) = makeController()
            transport.holdHandshake = true
            let connectTask = Task { await controller.connect(to: sampleTV) }
            var iterator = transport.pending.stream.makeAsyncIterator()
            let nextCont = await iterator.next()
            let continuation = try XCTUnwrap(nextCont)

            await controller.handleSystemSleepOrScreenLock()
            continuation.resume()
            await connectTask.value

            XCTAssertEqual(controller.state, .idle)
            XCTAssertTrue(capture.startedTargets.isEmpty)
            XCTAssertFalse(audio.isRunning)
            XCTAssertNil(vdisplay.activeDisplay)
            XCTAssertTrue(transport.disconnectReasons.contains(.hostSleep))
        }

        // 2. Starting a second connect invalidates the first pending connect
        do {
            let (controller, _, capture, _, transport) = makeController()
            let tvB = DiscoveredDevice(id: "qs-tv-b", roomName: "Boardroom B", host: "192.168.1.99", port: 9870)
            transport.holdHandshake = true
            let taskA = Task { await controller.connect(to: sampleTV) }
            var iterator = transport.pending.stream.makeAsyncIterator()
            let nextContA = await iterator.next()
            let contA = try XCTUnwrap(nextContA)

            // Now user switches to connect to tvB (without holding)
            transport.holdHandshake = false
            await controller.connect(to: tvB)
            guard case .streaming(let activeB) = controller.state else {
                return XCTFail("Expected tvB streaming, got \(controller.state)")
            }
            XCTAssertEqual(activeB.device.id, "qs-tv-b")
            let countBeforeLateA = capture.startedTargets.count

            // Late welcome from tvA arrives -> must be ignored without disturbing tvB!
            contA.resume()
            await taskA.value

            guard case .streaming(let stillB) = controller.state else {
                return XCTFail("Late tvA welcome must not overwrite active tvB session")
            }
            XCTAssertEqual(stillB.device.id, "qs-tv-b")
            XCTAssertEqual(capture.startedTargets.count, countBeforeLateA)
            await controller.disconnect()
        }
    }

    func testTerminatedByHostReleasesResourcesImmediatelyWithZeroReconnects() async throws {
        let transport = FakeCastTransport()
        transport.succeedResumeOnAttempt = 1
        let (controller, vdisplay, capture, audio, _) = makeController(
            transport: transport,
            tickInterval: .milliseconds(10)
        )
        controller.selectedMode = .extend
        controller.audioToTVEnabled = true
        await controller.connect(to: sampleTV)
        XCTAssertNotNil(vdisplay.activeDisplay)
        XCTAssertTrue(audio.isRunning)
        XCTAssertEqual(controller.audioShareStatus, .systemAudioActive(localMuted: true))

        // TV host force-disconnects, immediately followed by socket EOF (.connectionDropped)
        transport.emit(.terminatedByHost(reason: "force_disconnect"))
        transport.emit(.connectionDropped)
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(controller.lastError, CastController.hostTerminatedErrorMessage)
        XCTAssertNil(vdisplay.activeDisplay)
        XCTAssertEqual(vdisplay.destroyCount, 1)
        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(audio.stopCount, 1)
        XCTAssertEqual(controller.audioShareStatus, .off)
        XCTAssertGreaterThanOrEqual(capture.stopCount, 1)
        XCTAssertEqual(transport.resumeAttempts, 0)
    }

    func testWindowAudioStatusDistinguishesWaitingForAppAudioAndSilentFailure() async throws {
        let (controller, _, _, audio, _) = makeController()
        controller.selectedMode = .appWindow
        controller.audioToTVEnabled = true
        audio.primaryTapActive = false
        audio.failAudioStart = false

        await controller.refreshShareableWindows()
        await controller.selectShareableWindow(sampleWindows[0])
        await controller.connect(to: sampleTV)

        XCTAssertEqual(controller.audioShareStatus, .waitingForAppAudio(appName: "Keynote"))
        await controller.disconnect()
        XCTAssertEqual(controller.audioShareStatus, .off)
    }

    func testMediaSendQueueAudioKeepsSendingInOrderWhileVideoIsBlocked() async throws {
        let transport = FakeCastTransport()
        let video = MediaSendProbe(blocking: 1), audio = MediaSendProbe()
        transport.videoProbe = video
        transport.audioProbe = audio
        let queue = MediaSendQueue(transport: transport)
        defer { queue.close() }
        queue.enqueueVideo(EncodedVideoFrame(frameID: 1, ptsMs: 10, isKeyFrame: true, codec: .h265, annexBData: Data([1])))
        try await video.expect([], held: true)
        queue.enqueueVideo(EncodedVideoFrame(frameID: 2, ptsMs: 20, isKeyFrame: false, codec: .h265, annexBData: Data([2])))
        for pts: UInt32 in 1...12 {
            queue.enqueueAudio(EncodedAudioPacket(ptsMs: pts, payload: Data([3])))
        }
        try await audio.expect(Array(1...12))
        try await video.expect([], held: true)
        await video.release()
        try await video.expect([1, 2])
        XCTAssertEqual(queue.stats.droppedAudioPackets, 0)
    }

    func testMediaSendQueueClearPendingAudioPreservesQueuedVideoFrames() async throws {
        let transport = FakeCastTransport()
        let video = MediaSendProbe(blocking: 1), audio = MediaSendProbe(blocking: 11)
        transport.videoProbe = video
        transport.audioProbe = audio
        let queue = MediaSendQueue(transport: transport)
        defer { queue.close() }
        queue.enqueueVideo(EncodedVideoFrame(frameID: 1, ptsMs: 10, isKeyFrame: true, codec: .h265, annexBData: Data([1, 2])))
        queue.enqueueVideo(EncodedVideoFrame(frameID: 2, ptsMs: 20, isKeyFrame: false, codec: .h265, annexBData: Data([3, 4])))
        queue.enqueueAudio(EncodedAudioPacket(ptsMs: 11, payload: Data([9, 9])))
        try await video.expect([], held: true)
        try await audio.expect([], held: true)
        queue.enqueueAudio(EncodedAudioPacket(ptsMs: 12, payload: Data([8, 8])))
        queue.clearPendingAudio()
        // A fresh audio capture must work even before the cancelled send returns.
        queue.enqueueAudio(EncodedAudioPacket(ptsMs: 13, payload: Data([7])))
        try await audio.expect([13], held: true)
        await audio.release()
        await video.release()
        try await audio.expect([13], cancelled: [11])
        try await video.expect([1, 2])
    }

    func testMediaSendQueueResetAndCloseInvalidateBothStreams() async throws {
        for closeFirst in [false, true] {
            let transport = FakeCastTransport()
            let video = MediaSendProbe(blocking: 1), audio = MediaSendProbe(blocking: 1)
            transport.videoProbe = video
            transport.audioProbe = audio
            let old = ActiveCaptureToken(opID: 1, generation: 1)
            let new = ActiveCaptureToken(opID: 2, generation: 2)
            let active = ActiveCaptureTokenBox(old)
            let queue = MediaSendQueue(transport: transport, activeTokenBox: active)
            defer { queue.close() }
            func send(_ id: UInt32, _ token: ActiveCaptureToken?) {
                queue.enqueueVideo(EncodedVideoFrame(frameID: id, ptsMs: id, isKeyFrame: true,
                                                    codec: .h264, annexBData: Data([1])), token: token)
                queue.enqueueAudio(EncodedAudioPacket(ptsMs: id, payload: Data([2])), token: token)
            }
            send(1, old)
            try await video.expect([], held: true)
            try await audio.expect([], held: true)
            send(2, old)
            if closeFirst {
                queue.close()
                send(3, old)
                await video.release()
                await audio.release()
                try await video.expect([], cancelled: [1])
                try await audio.expect([], cancelled: [1])
            }
            active.set(new)
            queue.reset()
            send(0, nil)
            send(4, old)
            send(5, new)
            if !closeFirst {
                try await video.expect([5], held: true)
                try await audio.expect([5], held: true)
                await video.release()
                await audio.release()
            }
            send(6, new)
            try await video.expect([5, 6], cancelled: [1])
            try await audio.expect([5, 6], cancelled: [1])
        }
    }

    func testMediaSendQueueAudioOverflowKeepsNewestPacketsInOrderWithoutBlockingVideo() async throws {
        let transport = FakeCastTransport()
        let video = MediaSendProbe(), audio = MediaSendProbe(blocking: 1)
        transport.videoProbe = video
        transport.audioProbe = audio
        let queue = MediaSendQueue(transport: transport, maxAudioPackets: 3)
        defer { queue.close() }
        queue.enqueueAudio(EncodedAudioPacket(ptsMs: 1, payload: Data([1])))
        try await audio.expect([], held: true)
        for pts: UInt32 in 2...8 {
            queue.enqueueAudio(EncodedAudioPacket(ptsMs: pts, payload: Data([2])))
        }
        queue.enqueueVideo(EncodedVideoFrame(frameID: 1, ptsMs: 10, isKeyFrame: true, codec: .h265, annexBData: Data([1])))
        try await video.expect([1])
        await audio.release()
        try await audio.expect([1, 6, 7, 8])
        XCTAssertEqual(queue.stats.droppedAudioPackets, 4)
        queue.reset(resetStats: true)
        XCTAssertEqual(queue.stats.droppedAudioPackets, 0)
    }

    func testCertMismatchSetsPendingVerificationAndConfirmRetrustUpdatesStoreAndReconnects() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-retrust-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let certStore = TrustedDeviceCertStore(storageURL: tempDir.appendingPathComponent("certs.json"))
        certStore.trust(fingerprint: "aaaa1111bbbb2222", forDeviceID: sampleTV.id, host: sampleTV.host)

        final class CertCheckingTransport: CastTransporting, @unchecked Sendable {
            let store: TrustedDeviceCertStore
            let serverFP = "cccc3333dddd4444"
            var connectCount = 0
            init(store: TrustedDeviceCertStore) { self.store = store }
            func connect(device: DiscoveredDevice, request: CastHandshakeRequest, eventHandler: @escaping @Sendable (TransportEvent) -> Void) async throws -> HandshakeOutcome {
                connectCount += 1
                if case .mismatch(let expected, let actual) = store.verifyOrTrust(device: device, fingerprint: serverFP) {
                    throw TransportError.untrustedDeviceIdentity(deviceID: device.id, expectedFingerprint: expected, actualFingerprint: actual)
                }
                return .welcome(SessionWelcome(sessionID: "s-retrust", sessionToken: "t", selectedCodec: .h265, udpMediaPort: 9871, initialBitrateKbps: 16000))
            }
            func submitPin(_ pin: String) async throws -> SessionWelcome { throw TransportError.invalidPin }
            func resumeSession(device: DiscoveredDevice, sessionID: String, sessionToken: String) async throws -> SessionResumeOK { throw TransportError.connectionLost }
            func sendSwitchMode(mode: CastMode, width: Int, height: Int, fps: Int) async throws {}
            func sendSetAudio(enabled: Bool) async throws {}
            func sendVideoFrame(_ frame: EncodedVideoFrame) async {}
            func sendAudioPacket(_ packet: EncodedAudioPacket) async {}
            func disconnect(reason: DisconnectReason) async {}
        }

        let transport = CertCheckingTransport(store: certStore)
        let controller = CastController(
            virtualDisplay: SpyVirtualDisplayManager(),
            screenCapturer: SpyScreenCapturer(),
            audioCapturer: SpyAudioCapturer(),
            transport: transport,
            certStore: certStore,
            physicalDisplaysProvider: {
                [PhysicalDisplayInfo(id: 100, name: "Built-in Retina", width: 3024, height: 1964, isMain: true)]
            }
        )

        await controller.connect(to: sampleTV)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(controller.pendingCertVerification?.device.id, sampleTV.id)
        XCTAssertEqual(controller.pendingCertVerification?.expectedFingerprint, "aaaa1111bbbb2222")
        XCTAssertEqual(controller.pendingCertVerification?.actualFingerprint, "cccc3333dddd4444")

        await controller.confirmRetrustAndReconnect()
        XCTAssertNil(controller.pendingCertVerification)
        XCTAssertEqual(certStore.expectedFingerprint(for: sampleTV), "cccc3333dddd4444")
        guard case .streaming = controller.state else {
            return XCTFail("Expected streaming after confirmRetrustAndReconnect, got \(controller.state)")
        }
        await controller.disconnect()
    }

    func testMirrorModeNormalizesOddMacBookProDisplayToEven1670x1080() async throws {
        let capture = SpyScreenCapturer()
        let transport = FakeCastTransport()
        let controller = CastController(
            virtualDisplay: SpyVirtualDisplayManager(),
            screenCapturer: capture,
            audioCapturer: SpyAudioCapturer(),
            transport: transport,
            physicalDisplaysProvider: {
                [
                    PhysicalDisplayInfo(id: 1, name: "Built-in Liquid Retina XDR", width: 1728, height: 1117, isMain: true)
                ]
            },
            shareableWindowsProvider: { [] },
            graceTickInterval: .milliseconds(10)
        )
        controller.selectedMode = .mirror
        controller.mirrorAspectMode = .keepNative

        await controller.connect(to: sampleTV)

        guard case .streaming(let session) = controller.state else {
            return XCTFail("Expected streaming state, got \(controller.state)")
        }
        XCTAssertEqual(transport.lastConnectRequest?.width, 1670)
        XCTAssertEqual(transport.lastConnectRequest?.height, 1080)
        XCTAssertEqual(capture.startedDisplays.last?.width, 1670)
        XCTAssertEqual(capture.startedDisplays.last?.height, 1080)
        XCTAssertEqual(session.width, 1670)
        XCTAssertEqual(session.height, 1080)
        XCTAssertEqual(session.width % 2, 0)
        XCTAssertEqual(session.height % 2, 0)
        await controller.disconnect()
    }

    func testMissingNativeHEVCEncoderUsesAdvertisedAVCLimit() async throws {
        let (controller, _, capture, _, wire) = makeController()
        var device = sampleTV
        device.displayPixels = "5120x2880@60"
        device.maxResolution = "5120x2880@60"
        device.codecCapabilities = "h265:8192x4320@60,h264:3840x2160@60"
        capture.hardwareHEVC = false
        wire.nextOutcome = .welcome(SessionWelcome(sessionID:"old",sessionToken:"id",selectedCodec:.h264,
                                                   udpMediaPort:9871,initialBitrateKbps:16000))
        await controller.connect(to: device)
        XCTAssertEqual(wire.lastConnectRequest?.supportedCodecs.first, .h264)
        XCTAssertEqual(wire.lastConnectRequest?.width, 3840)
        XCTAssertEqual(capture.startedDisplays.last?.width, 3840)
        await controller.disconnect()
    }

    func testNativeMirrorPreservesSourceAndFollowsAuthenticatedTarget() async throws {
        let (controller, _, capture, _, wire) = makeController()
        var device = sampleTV
        device.displayPixels = "5120x2880@60"
        device.maxResolution = "5120x2880@60"
        device.codecCapabilities = "h265:8192x4320@60,h264:3840x2160@60"
        wire.output = DisplayState(current: DisplayTarget(id:"wide",width:5120,height:2880,logicalWidth:2560,logicalHeight:1440,hz:60))
        controller.selectedMode = .mirror
        controller.selectedMirrorDisplayID = 200
        controller.mirrorResolutionPreset = .native
        await controller.connect(to: device)
        XCTAssertEqual(wire.lastConnectRequest?.width, 5120)
        XCTAssertEqual(capture.startedDisplays.last?.width, 5120)
        XCTAssertEqual(capture.startedDisplays.last?.height, 2880)
        wire.output = DisplayState(current: DisplayTarget(id:"small",width:2560,height:1440,logicalWidth:2560,logicalHeight:1440,hz:60))
        await controller.refreshRemoteDisplay()
        XCTAssertEqual(capture.startedDisplays.last?.width, 2560)
        XCTAssertEqual(capture.startedDisplays.last?.height, 1440)
        await controller.disconnect()
    }

    func testMirrorModeNormalizesOversizedStudioDisplayTo1920x1080() async throws {
        let (controller, _, capture, _, transport) = makeController()
        controller.selectedMode = .mirror
        controller.mirrorAspectMode = .keepNative
        controller.selectedMirrorDisplayID = 200 // 5120 x 2880 Studio Display

        await controller.connect(to: sampleTV)

        guard case .streaming(let session) = controller.state else {
            return XCTFail("Expected streaming state, got \(controller.state)")
        }
        XCTAssertEqual(transport.lastConnectRequest?.width, 1920)
        XCTAssertEqual(transport.lastConnectRequest?.height, 1080)
        XCTAssertEqual(capture.startedDisplays.last?.displayID, 200)
        XCTAssertEqual(capture.startedDisplays.last?.width, 1920)
        XCTAssertEqual(capture.startedDisplays.last?.height, 1080)
        XCTAssertEqual(session.width, 1920)
        XCTAssertEqual(session.height, 1080)
        await controller.disconnect()
    }

    func testLiveMirrorAspectModeToggleSwitchesBetweenKeepNative1670AndFit16x9Full1920() async throws {
        let vdisplay = SpyVirtualDisplayManager()
        let capture = SpyScreenCapturer()
        let transport = FakeCastTransport()
        let controller = CastController(
            virtualDisplay: vdisplay,
            screenCapturer: capture,
            audioCapturer: SpyAudioCapturer(),
            transport: transport,
            physicalDisplaysProvider: {
                // Simulate macOS reporting 1920x1080 bounds while hardware-mirroring the 16:9 master,
                // and restoring native 1728x1117 once unmirrored!
                if vdisplay.isHardwareMirrorActive {
                    return [
                        PhysicalDisplayInfo(id: 1, name: "Built-in Liquid Retina XDR", width: 1920, height: 1080, isMain: true)
                    ]
                }
                return [
                    PhysicalDisplayInfo(id: 1, name: "Built-in Liquid Retina XDR", width: 1728, height: 1117, isMain: true)
                ]
            },
            shareableWindowsProvider: { [] },
            graceTickInterval: .milliseconds(10)
        )
        controller.selectedMode = .mirror
        controller.mirrorAspectMode = .keepNative

        await controller.connect(to: sampleTV)

        guard case .streaming(let initialSession) = controller.state else {
            return XCTFail("Expected streaming state, got \(controller.state)")
        }
        XCTAssertEqual(initialSession.width, 1670)
        XCTAssertEqual(initialSession.height, 1080)
        XCTAssertEqual(capture.startedDisplays.last?.displayID, 1)
        XCTAssertEqual(capture.startedDisplays.last?.preservesAspectRatio, true)
        XCTAssertNil(vdisplay.activeDisplay)
        XCTAssertFalse(vdisplay.isHardwareMirrorActive)

        // Toggle live to fit 16:9 while streaming -> starts hardware mirror 16:9 with preservesAspectRatio == true
        await controller.updateMirrorAspectMode(to: .fit16x9)

        XCTAssertEqual(vdisplay.hardwareMirrorsStarted.count, 1)
        XCTAssertEqual(vdisplay.hardwareMirrorsStarted[0].physicalDisplayID, 1)
        XCTAssertTrue(vdisplay.isHardwareMirrorActive)
        XCTAssertEqual(vdisplay.mirroredPhysicalDisplayID, 1)
        XCTAssertEqual(vdisplay.activeDisplay?.displayID, 9002)
        XCTAssertEqual(transport.switchModeCalls.last?.mode, .mirror)
        XCTAssertEqual(transport.switchModeCalls.last?.width, 1920)
        XCTAssertEqual(transport.switchModeCalls.last?.height, 1080)
        XCTAssertEqual(transport.switchModeCalls.last?.fps, 60)

        guard case .streaming(let fitSession) = controller.state else {
            return XCTFail("Expected streaming state after switching to fit16x9, got \(controller.state)")
        }
        XCTAssertEqual(fitSession.width, 1920)
        XCTAssertEqual(fitSession.height, 1080)
        XCTAssertEqual(fitSession.displayID, 9002)
        XCTAssertEqual(capture.startedDisplays.last?.displayID, 9002)
        XCTAssertEqual(capture.startedDisplays.last?.width, 1920)
        XCTAssertEqual(capture.startedDisplays.last?.height, 1080)
        XCTAssertEqual(capture.startedDisplays.last?.preservesAspectRatio, true)

        // Toggle live back to keepNative -> stops/unmirrors virtual display FIRST, reads restored 1728x1117 -> 1670x1080
        await controller.updateMirrorAspectMode(to: .keepNative)

        XCTAssertFalse(vdisplay.isHardwareMirrorActive)
        XCTAssertNil(vdisplay.activeDisplay)
        XCTAssertGreaterThanOrEqual(vdisplay.asyncDestroyCount, 1)
        XCTAssertEqual(transport.switchModeCalls.last?.mode, .mirror)
        XCTAssertEqual(transport.switchModeCalls.last?.width, 1670)
        XCTAssertEqual(transport.switchModeCalls.last?.height, 1080)
        XCTAssertEqual(transport.switchModeCalls.last?.fps, 60)

        guard case .streaming(let nativeSession) = controller.state else {
            return XCTFail("Expected streaming state after switching back to keepNative, got \(controller.state)")
        }
        XCTAssertEqual(nativeSession.width, 1670)
        XCTAssertEqual(nativeSession.height, 1080)
        XCTAssertEqual(nativeSession.displayID, 1)
        XCTAssertEqual(capture.startedDisplays.last?.displayID, 1)
        XCTAssertEqual(capture.startedDisplays.last?.width, 1670)
        XCTAssertEqual(capture.startedDisplays.last?.height, 1080)
        XCTAssertEqual(capture.startedDisplays.last?.preservesAspectRatio, true)

        await controller.disconnect()
    }

    func testSwitchingFromMirrorFit16x9ToExtendReplacesMirroredVirtualDisplayWithExtendedDisplay() async throws {
        let vdisplay = SpyVirtualDisplayManager()
        let capture = SpyScreenCapturer()
        let transport = FakeCastTransport()
        let controller = CastController(
            virtualDisplay: vdisplay,
            screenCapturer: capture,
            audioCapturer: SpyAudioCapturer(),
            transport: transport,
            physicalDisplaysProvider: {
                [PhysicalDisplayInfo(id: 1, name: "Built-in Liquid Retina XDR", width: 1728, height: 1117, isMain: true)]
            },
            shareableWindowsProvider: { [] },
            graceTickInterval: .milliseconds(10)
        )
        controller.selectedMode = .mirror
        controller.mirrorAspectMode = .fit16x9
        controller.selectedPreset = .uhd4KHiDPI

        await controller.connect(to: sampleTV)
        XCTAssertTrue(vdisplay.isHardwareMirrorActive)
        XCTAssertEqual(vdisplay.activeDisplay?.displayID, 9002)
        XCTAssertEqual(capture.startedDisplays.last?.displayID, 9002)
        XCTAssertEqual(capture.startedDisplays.last?.preservesAspectRatio, true)

        // Hot-switch from mirrored 16:9 to Extend display -> MUST tear down mirrored virtual display first,
        // then create a fresh non-mirrored extended virtual display!
        await controller.switchMode(to: .extend)

        XCTAssertGreaterThanOrEqual(vdisplay.asyncDestroyCount, 1)
        XCTAssertFalse(vdisplay.isHardwareMirrorActive)
        XCTAssertNil(vdisplay.mirroredPhysicalDisplayID)
        XCTAssertEqual(vdisplay.createdCalls.count, 1)
        XCTAssertEqual(vdisplay.createdCalls[0].preset, .uhd4KHiDPI)
        XCTAssertEqual(vdisplay.activeDisplay?.displayID, 9001)
        XCTAssertEqual(capture.startedDisplays.last?.displayID, 9001)
        XCTAssertEqual(capture.startedDisplays.last?.width, 3840)
        XCTAssertEqual(capture.startedDisplays.last?.height, 2160)
        XCTAssertEqual(transport.switchModeCalls.last?.mode, .extend)

        await controller.disconnect()
    }

    func testReconnectGraceDuringMirrorFit16x9KeepsHardwareMirrorTargetAvailable() async throws {
        let transport = FakeCastTransport()
        transport.succeedResumeOnAttempt = 2
        let vdisplay = SpyVirtualDisplayManager()
        let capture = SpyScreenCapturer()
        let controller = CastController(
            virtualDisplay: vdisplay,
            screenCapturer: capture,
            audioCapturer: SpyAudioCapturer(),
            transport: transport,
            physicalDisplaysProvider: {
                [PhysicalDisplayInfo(id: 1, name: "Built-in Liquid Retina XDR", width: 1728, height: 1117, isMain: true)]
            },
            shareableWindowsProvider: { [] },
            graceTickInterval: .milliseconds(15)
        )
        controller.selectedMode = .mirror
        controller.mirrorAspectMode = .fit16x9

        await controller.connect(to: sampleTV)
        XCTAssertTrue(vdisplay.isHardwareMirrorActive)
        XCTAssertEqual(vdisplay.activeDisplay?.displayID, 9002)
        XCTAssertEqual(capture.startedDisplays.last?.displayID, 9002)

        // Simulate transient Wi-Fi drop while hardware mirror 16:9 is active
        transport.emit(.connectionDropped)
        try await Task.sleep(for: .milliseconds(5))

        // Hardware mirror virtual display MUST remain alive during grace window
        XCTAssertTrue(vdisplay.isHardwareMirrorActive)
        XCTAssertEqual(vdisplay.destroyCount, 0)
        XCTAssertEqual(vdisplay.asyncDestroyCount, 0)

        // Wait for reconnect to succeed on attempt 2
        try await Task.sleep(for: .milliseconds(120))

        guard case .streaming(let resumedSession) = controller.state else {
            return XCTFail("Expected resumed streaming state during mirror fit16x9, got \(controller.state)")
        }
        XCTAssertEqual(resumedSession.mode, .mirror)
        XCTAssertEqual(resumedSession.displayID, 9002)
        XCTAssertTrue(vdisplay.isHardwareMirrorActive)
        XCTAssertEqual(vdisplay.destroyCount, 0)
        XCTAssertGreaterThanOrEqual(capture.startedDisplays.count, 2)
        XCTAssertEqual(capture.startedDisplays.last?.displayID, 9002)
        XCTAssertEqual(capture.startedDisplays.last?.preservesAspectRatio, true)

        await controller.disconnect()
    }

    func testUpdateMirrorResolutionPresetTo4KUsesRetinaBackingInKeepNativeAnd3840x2160InFit16x9() async throws {
        let vdisplay = SpyVirtualDisplayManager()
        let capture = SpyScreenCapturer()
        let transport = FakeCastTransport()
        let controller = CastController(
            virtualDisplay: vdisplay,
            screenCapturer: capture,
            audioCapturer: SpyAudioCapturer(),
            transport: transport,
            physicalDisplaysProvider: {
                [
                    PhysicalDisplayInfo(
                        id: 1,
                        name: "Built-in Liquid Retina XDR",
                        width: 1728,
                        height: 1117,
                        pixelWidth: 3456,
                        pixelHeight: 2234,
                        isMain: true
                    )
                ]
            },
            shareableWindowsProvider: { [] },
            graceTickInterval: .milliseconds(10)
        )
        controller.selectedMode = .mirror
        controller.mirrorAspectMode = .keepNative
        XCTAssertEqual(controller.mirrorResolutionPreset, .hd1080p)

        await controller.connect(to: sampleTV)
        XCTAssertEqual(capture.startedDisplays.last?.width, 1670)
        XCTAssertEqual(capture.startedDisplays.last?.height, 1080)

        // Upgrade Mirror to 4K in keepNative -> uses Retina backing 3456x2234 fitted inside 3840x2160 => 3342x2160
        await controller.updateMirrorResolutionPreset(to: .uhd4K)
        XCTAssertEqual(controller.mirrorResolutionPreset, .uhd4K)
        XCTAssertEqual(transport.switchModeCalls.last?.mode, .mirror)
        XCTAssertEqual(transport.switchModeCalls.last?.width, 3342)
        XCTAssertEqual(transport.switchModeCalls.last?.height, 2160)
        XCTAssertEqual(capture.startedDisplays.last?.width, 3342)
        XCTAssertEqual(capture.startedDisplays.last?.height, 2160)

        // Switch to fit16x9 while on 4K preset -> outputs full 3840x2160
        await controller.updateMirrorAspectMode(to: .fit16x9)
        XCTAssertEqual(transport.switchModeCalls.last?.mode, .mirror)
        XCTAssertEqual(transport.switchModeCalls.last?.width, 3840)
        XCTAssertEqual(transport.switchModeCalls.last?.height, 2160)
        XCTAssertEqual(capture.startedDisplays.last?.displayID, 9002)
        XCTAssertEqual(capture.startedDisplays.last?.width, 3840)
        XCTAssertEqual(capture.startedDisplays.last?.height, 2160)

        // Downgrade Mirror back to 1080p while in fit16x9 -> outputs 1920x1080
        await controller.updateMirrorResolutionPreset(to: .hd1080p)
        XCTAssertEqual(transport.switchModeCalls.last?.width, 1920)
        XCTAssertEqual(transport.switchModeCalls.last?.height, 1080)
        XCTAssertEqual(capture.startedDisplays.last?.width, 1920)
        XCTAssertEqual(capture.startedDisplays.last?.height, 1080)

        await controller.disconnect()
    }

    func testLiveUpdateQualityTierHotSwitchesBitrateAndRequestsKeyFrameWithoutTeardown() async throws {
        let (controller, vdisplay, capture, _, transport) = makeController()
        controller.selectedMode = .extend
        controller.selectedPreset = .uhd4KHiDPI
        XCTAssertEqual(controller.qualityTier, .high)

        await controller.connect(to: sampleTV)
        XCTAssertEqual(capture.startedQualityTiers, [.high])
        XCTAssertEqual(controller.telemetry.bitrateKbps, 36_000)

        let stopCountBefore = capture.stopCount
        let startCountBefore = capture.startedTargets.count
        let switchCallsBefore = transport.switchModeCalls.count
        let vdisplayCreatesBefore = vdisplay.createdCalls.count

        // Live switch to Ultra mid-stream: zero-flicker updateEncodingQuality + requestKeyFrame, no teardown!
        controller.updateQualityTier(to: .ultra)

        XCTAssertEqual(controller.qualityTier, .ultra)
        XCTAssertEqual(capture.qualityUpdates.count, 1)
        XCTAssertEqual(capture.qualityUpdates.last?.bitrateKbps, 52_200)
        XCTAssertEqual(capture.qualityUpdates.last?.quality ?? 0, 0.92, accuracy: 0.0001)
        XCTAssertEqual(capture.keyFrameRequestCount, 1)
        XCTAssertEqual(controller.telemetry.bitrateKbps, 52_200)

        // Live switch to Smooth mid-stream
        controller.updateQualityTier(to: .smooth)
        XCTAssertEqual(capture.qualityUpdates.count, 2)
        XCTAssertEqual(capture.qualityUpdates.last?.bitrateKbps, 21_600)
        XCTAssertEqual(capture.qualityUpdates.last?.quality ?? 0, 0.68, accuracy: 0.0001)
        XCTAssertEqual(capture.keyFrameRequestCount, 2)
        XCTAssertEqual(controller.telemetry.bitrateKbps, 21_600)

        // Session, capture pipeline, virtual display, and mode signaling must NOT have been torn down or recreated
        guard case .streaming = controller.state else {
            return XCTFail("Expected active streaming session after live quality tier hot-switch")
        }
        XCTAssertEqual(capture.stopCount, stopCountBefore)
        XCTAssertEqual(capture.startedTargets.count, startCountBefore)
        XCTAssertEqual(transport.switchModeCalls.count, switchCallsBefore)
        XCTAssertEqual(vdisplay.createdCalls.count, vdisplayCreatesBefore)
        XCTAssertEqual(vdisplay.destroyCount, 0)

        await controller.disconnect()
    }

    func testUpdateWindowResolutionPresetTo4KCaptures2xRetinaPixelsUpTo3840x2160() async throws {
        let (controller, _, capture, _, transport) = makeController()
        controller.selectedMode = .appWindow
        XCTAssertEqual(controller.windowResolutionPreset, .hd1080p)

        await controller.refreshShareableWindows()
        // Select Safari window (1201x801 points) -> 1080p preset gives 1200x800
        await controller.selectShareableWindow(sampleWindows[1])
        await controller.connect(to: sampleTV)

        XCTAssertEqual(capture.startedTargets.last?.target, .window(502))
        XCTAssertEqual(capture.startedTargets.last?.width, 1200)
        XCTAssertEqual(capture.startedTargets.last?.height, 800)

        // Upgrade to 4K Retina preset -> 2x pixels (2402x1602, fits within 3840x2160)
        await controller.updateWindowResolutionPreset(to: .uhd4K)
        XCTAssertEqual(controller.windowResolutionPreset, .uhd4K)
        XCTAssertEqual(transport.switchModeCalls.last?.mode, .appWindow)
        XCTAssertEqual(transport.switchModeCalls.last?.width, 2402)
        XCTAssertEqual(transport.switchModeCalls.last?.height, 1602)
        XCTAssertEqual(capture.startedTargets.last?.width, 2402)
        XCTAssertEqual(capture.startedTargets.last?.height, 1602)

        // Switch to larger Keynote window (2880x1800 points -> 2x = 5760x3600 -> clamped to 3456x2160 within 3840x2160)
        await controller.selectShareableWindow(sampleWindows[0])
        XCTAssertEqual(transport.switchModeCalls.last?.width, 3456)
        XCTAssertEqual(transport.switchModeCalls.last?.height, 2160)
        XCTAssertEqual(capture.startedTargets.last?.width, 3456)
        XCTAssertEqual(capture.startedTargets.last?.height, 2160)

        // Downgrade back to 1080p -> Keynote normalizes back to 1728x1080
        await controller.updateWindowResolutionPreset(to: .hd1080p)
        XCTAssertEqual(transport.switchModeCalls.last?.width, 1728)
        XCTAssertEqual(transport.switchModeCalls.last?.height, 1080)
        XCTAssertEqual(capture.startedTargets.last?.width, 1728)
        XCTAssertEqual(capture.startedTargets.last?.height, 1080)

        await controller.disconnect()
    }

    func testResolutionCappingAgainst1080pTVClampsPreselected4KAndRejectsMidStreamUpgrade() async throws {
        let tv1080 = DiscoveredDevice(
            id: "qs-1080p-tv",
            roomName: "1080p 会议室电视",
            host: "192.168.1.108",
            port: 9870,
            maxResolution: "1920x1080@60"
        )

        // 1. Extend mode: pre-selected 4K HiDPI clamps to 1080p on connect and rejects upgrade while streaming
        do {
            let (controller, vdisplay, capture, _, transport) = makeController()
            controller.selectedMode = .extend
            controller.selectedPreset = .uhd4KHiDPI

            await controller.connect(to: tv1080)

            XCTAssertEqual(controller.selectedPreset, .hd1080p60)
            XCTAssertEqual(transport.lastConnectRequest?.width, 1920)
            XCTAssertEqual(transport.lastConnectRequest?.height, 1080)
            XCTAssertEqual(vdisplay.createdCalls.last?.preset, .hd1080p60)
            XCTAssertEqual(capture.startedDisplays.last?.width, 1920)
            XCTAssertEqual(capture.startedDisplays.last?.height, 1080)

            // Attempt to upgrade to 4K while streaming to 1080p TV -> clamped & ignored (no switchMode)
            let switchCountBefore = transport.switchModeCalls.count
            await controller.updateExtendPreset(to: .uhd4K60)
            XCTAssertEqual(controller.selectedPreset, .hd1080p60)
            XCTAssertEqual(transport.switchModeCalls.count, switchCountBefore)

            await controller.disconnect()
        }

        // 2. Mirror mode (.keepNative and .fit16x9): pre-selected 4K clamps to 1080p
        do {
            let (controller, _, capture, _, transport) = makeController()
            controller.selectedMode = .mirror
            controller.mirrorAspectMode = .keepNative
            controller.mirrorResolutionPreset = .uhd4K

            await controller.connect(to: tv1080)

            XCTAssertEqual(controller.mirrorResolutionPreset, .hd1080p)
            XCTAssertLessThanOrEqual(transport.lastConnectRequest?.width ?? 9999, 1920)
            XCTAssertLessThanOrEqual(transport.lastConnectRequest?.height ?? 9999, 1080)
            XCTAssertEqual(capture.startedDisplays.last?.width, 1662)
            XCTAssertEqual(capture.startedDisplays.last?.height, 1080)

            // Reject mid-stream upgrade to 4K
            let switchCountBefore = transport.switchModeCalls.count
            await controller.updateMirrorResolutionPreset(to: .uhd4K)
            XCTAssertEqual(controller.mirrorResolutionPreset, .hd1080p)
            XCTAssertEqual(transport.switchModeCalls.count, switchCountBefore)

            // Switch to fit16x9 on 1080p TV -> exact 1920x1080
            await controller.updateMirrorAspectMode(to: .fit16x9)
            XCTAssertEqual(transport.switchModeCalls.last?.width, 1920)
            XCTAssertEqual(transport.switchModeCalls.last?.height, 1080)
            XCTAssertEqual(capture.startedDisplays.last?.width, 1920)
            XCTAssertEqual(capture.startedDisplays.last?.height, 1080)

            await controller.disconnect()
        }

        // 3. AppWindow mode: pre-selected 4K clamps to 1080p and rejects mid-stream 4K upgrade
        do {
            let (controller, _, capture, _, transport) = makeController()
            controller.selectedMode = .appWindow
            controller.windowResolutionPreset = .uhd4K

            await controller.refreshShareableWindows()
            await controller.selectShareableWindow(sampleWindows[0]) // Keynote 2880x1800
            await controller.connect(to: tv1080)

            XCTAssertEqual(controller.windowResolutionPreset, .hd1080p)
            XCTAssertEqual(transport.lastConnectRequest?.width, 1728)
            XCTAssertEqual(transport.lastConnectRequest?.height, 1080)
            XCTAssertEqual(capture.startedTargets.last?.width, 1728)
            XCTAssertEqual(capture.startedTargets.last?.height, 1080)

            let switchCountBefore = transport.switchModeCalls.count
            await controller.updateWindowResolutionPreset(to: .uhd4K)
            XCTAssertEqual(controller.windowResolutionPreset, .hd1080p)
            XCTAssertEqual(transport.switchModeCalls.count, switchCountBefore)

            await controller.disconnect()
        }
    }

    func testResolutionCappingAgainst720pTVEnforcesBoundsAcrossAllThreeModes() async throws {
        let tv720 = DiscoveredDevice(
            id: "qs-720p-tv",
            roomName: "720p 便携投影",
            host: "192.168.1.72",
            port: 9870,
            maxResolution: "1280x720@30"
        )

        let (controller, _, capture, _, transport) = makeController()
        controller.selectedMode = .extend
        controller.selectedPreset = .uhd4KHiDPI

        // 1. Extend on 720p@30 TV -> clamped to 1280x720@30
        await controller.connect(to: tv720)
        XCTAssertEqual(controller.selectedPreset, .hd1080p60)
        XCTAssertEqual(transport.lastConnectRequest?.width, 1280)
        XCTAssertEqual(transport.lastConnectRequest?.height, 720)
        XCTAssertEqual(transport.lastConnectRequest?.fps, 30)
        XCTAssertEqual(capture.startedDisplays.last?.width, 1280)
        XCTAssertEqual(capture.startedDisplays.last?.height, 720)
        XCTAssertEqual(capture.startedDisplays.last?.fps, 30)

        // 2. Switch to Mirror (.keepNative) on 720p@30 TV -> aspect-preserved <= 1280x720, even pixels
        controller.mirrorAspectMode = .keepNative
        controller.mirrorResolutionPreset = .uhd4K
        await controller.switchMode(to: .mirror)
        XCTAssertEqual(controller.mirrorResolutionPreset, .hd1080p)
        XCTAssertEqual(transport.switchModeCalls.last?.width, 1108)
        XCTAssertEqual(transport.switchModeCalls.last?.height, 720)
        XCTAssertEqual(transport.switchModeCalls.last?.fps, 30)
        XCTAssertEqual(capture.startedDisplays.last?.width, 1108)
        XCTAssertEqual(capture.startedDisplays.last?.height, 720)

        // 3. Switch Mirror to .fit16x9 on 720p@30 TV -> exact 1280x720@30
        await controller.updateMirrorAspectMode(to: .fit16x9)
        XCTAssertEqual(transport.switchModeCalls.last?.width, 1280)
        XCTAssertEqual(transport.switchModeCalls.last?.height, 720)
        XCTAssertEqual(transport.switchModeCalls.last?.fps, 30)
        XCTAssertEqual(capture.startedDisplays.last?.width, 1280)
        XCTAssertEqual(capture.startedDisplays.last?.height, 720)

        // 4. Switch to AppWindow (Keynote 2880x1800) on 720p@30 TV -> 1152x720@30
        await controller.refreshShareableWindows()
        await controller.selectShareableWindow(sampleWindows[0])
        controller.windowResolutionPreset = .uhd4K
        await controller.switchMode(to: .appWindow)
        XCTAssertEqual(controller.windowResolutionPreset, .hd1080p)
        XCTAssertEqual(transport.switchModeCalls.last?.width, 1152)
        XCTAssertEqual(transport.switchModeCalls.last?.height, 720)
        XCTAssertEqual(transport.switchModeCalls.last?.fps, 30)
        XCTAssertEqual(capture.startedTargets.last?.width, 1152)
        XCTAssertEqual(capture.startedTargets.last?.height, 720)

        await controller.disconnect()
    }

    func testDelayedQuickConnectProbeForTVAAfterTVBConnectsDoesNotOverrideSelectionOrDisconnectTVB() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-spec3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let favorites = FavoritesStore(storageURL: tempDir.appendingPathComponent("fav.json"))
        let discovery = DeviceDiscoveryRegistry(favorites: favorites)
        let (controller, _, _, _, transport) = makeController()
        controller.selectedMode = .extend
        controller.selectedPreset = .uhd4KHiDPI

        let tvB = DiscoveredDevice(
            id: "tv-b",
            roomName: "海棠厅 B",
            host: "192.168.1.20",
            port: 9870,
            maxResolution: "3840x2160@60"
        )
        discovery.upsert(tvB)

        let probeGate = AsyncStream<CheckedContinuation<BootstrapProbeMetadata?, Never>>.makeStream()
        let coordinator = ConnectIntentCoordinator(
            discovery: discovery,
            castController: controller,
            probeBootstrap: { _ in
                await withCheckedContinuation { continuation in
                    probeGate.continuation.yield(continuation)
                }
            }
        )

        // Start Quick-Connect for TV A (will suspend in 0.7s bootstrap probe)
        let tvATask = Task {
            try await coordinator.connectUsingQuickCodeOrAddress("192.168.1.10:9870")
        }

        // Wait until TV A's bootstrap probe has entered suspension
        var probeIterator = probeGate.stream.makeAsyncIterator()
        let nextCont = await probeIterator.next()
        let tvAContinuation = try XCTUnwrap(nextCont)

        // User explicitly selects and connects to TV B while TV A probe is still in-flight
        await coordinator.connect(to: tvB)
        XCTAssertEqual(coordinator.selectedDeviceID, "tv-b")
        guard case .streaming(let activeSession) = controller.state else {
            return XCTFail("Expected streaming to TV B, got \(controller.state)")
        }
        XCTAssertEqual(activeSession.device.id, "tv-b")
        XCTAssertEqual(controller.selectedPreset, .uhd4KHiDPI)

        // Now TV A's delayed bootstrap response finally arrives (1080p box with 4K wallpaper)
        tvAContinuation.resume(returning: BootstrapProbeMetadata(
            device_id: "tv-a",
            room_name: "迟到电视 A",
            max_res: "1920x1080@60",
            max_wallpaper_width: 3840,
            max_wallpaper_height: 2160
        ))

        let outcome = try await tvATask.value
        XCTAssertEqual(outcome, .cancelledByNewerIntent)

        // TV B MUST stay selected and streaming without being disconnected or clamped by TV A!
        XCTAssertEqual(coordinator.selectedDeviceID, "tv-b")
        XCTAssertEqual(controller.activeTargetDevice?.id, "tv-b")
        XCTAssertEqual(controller.selectedPreset, .uhd4KHiDPI)
        guard case .streaming(let stillStreaming) = controller.state else {
            return XCTFail("Expected TV B to remain streaming, got \(controller.state)")
        }
        XCTAssertEqual(stillStreaming.device.id, "tv-b")
        XCTAssertTrue(transport.disconnectReasons.isEmpty)

        // Cancelled late probe for TV A must NOT pollute manual discovery history
        XCTAssertNil(discovery.resolveLockedDevice(id: "tv-a"))

        await coordinator.disconnect()
    }

    func testDisconnectDuringDelayedQuickConnectProbeCancelsPendingAutoConnect() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-spec3-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let discovery = DeviceDiscoveryRegistry(
            favorites: FavoritesStore(storageURL: tempDir.appendingPathComponent("fav.json"))
        )
        let (controller, _, _, _, _) = makeController()
        let probeGate = AsyncStream<CheckedContinuation<BootstrapProbeMetadata?, Never>>.makeStream()
        let coordinator = ConnectIntentCoordinator(
            discovery: discovery,
            castController: controller,
            probeBootstrap: { _ in
                await withCheckedContinuation { continuation in
                    probeGate.continuation.yield(continuation)
                }
            }
        )

        let task = Task {
            try await coordinator.connectUsingQuickCodeOrAddress("192.168.1.15:9870")
        }

        var probeIterator = probeGate.stream.makeAsyncIterator()
        let nextCont = await probeIterator.next()
        let continuation = try XCTUnwrap(nextCont)

        // User cancels / disconnects before probe completes
        await coordinator.disconnect()

        continuation.resume(returning: BootstrapProbeMetadata(
            device_id: "tv-cancelled",
            room_name: "取消目标",
            max_res: "1920x1080@60"
        ))

        let outcome = try await task.value
        XCTAssertEqual(outcome, .cancelledByNewerIntent)
        XCTAssertEqual(controller.state, .idle)
        XCTAssertNil(coordinator.selectedDeviceID)
    }

    func testQuickConnectProbeUsesMaxResToClampPresetsAndIgnoresWallpaperSize() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-s5-connect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let discovery = DeviceDiscoveryRegistry(
            favorites: FavoritesStore(storageURL: tempDir.appendingPathComponent("fav.json"))
        )
        let (controller, _, _, _, transport) = makeController()
        controller.selectedMode = .extend
        controller.selectedPreset = .uhd4KHiDPI

        let coordinator = ConnectIntentCoordinator(
            discovery: discovery,
            castController: controller,
            probeBootstrap: { _ in
                BootstrapProbeMetadata(
                    device_id: "tv-1080-decode",
                    room_name: "4K输出1080p解码盒",
                    max_res: "1920x1080@60",
                    max_wallpaper_width: 3840,
                    max_wallpaper_height: 2160
                )
            }
        )

        let outcome = try await coordinator.connectUsingQuickCodeOrAddress("192.168.1.33:9870")
        guard case .connected(let device) = outcome else {
            return XCTFail("Expected .connected outcome, got \(outcome)")
        }
        XCTAssertEqual(device.maxResolution, "1920x1080@60")
        XCTAssertEqual(controller.selectedPreset, .hd1080p60)
        XCTAssertEqual(transport.lastConnectRequest?.width, 1920)
        XCTAssertEqual(transport.lastConnectRequest?.height, 1080)

        await coordinator.disconnect()
    }

    // MARK: - M1 Regression: Concurrent Disconnect/Reconnect Transport Ownership

    func testM1StaleDisconnectTeardownDoesNotDisconnectNewTVOrClearTelemetryOrDropFrames() async throws {
        let vdisplay = SpyVirtualDisplayManager()
        let capture = SpyScreenCapturer()
        let transport = FakeCastTransport()
        let (controller, _, _, _, _) = makeController(
            vdisplay: vdisplay,
            capture: capture,
            transport: transport
        )

        let tvA = DiscoveredDevice(id: "A", roomName: "客厅电视 A", host: "192.168.1.10", port: 9870)
        let tvB = DiscoveredDevice(id: "B", roomName: "会议室电视 B", host: "192.168.1.20", port: 9870)

        // 1. Connect TV A in .mirror + .fit16x9
        controller.selectedMode = .mirror
        controller.mirrorAspectMode = .fit16x9
        await controller.connect(to: tvA)
        XCTAssertEqual(controller.activeTargetDevice?.id, "A")
        XCTAssertEqual(transport.connectedDeviceID, "A")

        // 2. Start disconnecting A, pausing inside virtualDisplay.stopAndDestroyDisplayAsync()
        vdisplay.pauseAsyncDestroy = true
        let disconnectATask = Task {
            await controller.disconnect()
        }
        var destroyIter = vdisplay.pendingAsyncDestroy.stream.makeAsyncIterator()
        let nextDestroy = await destroyIter.next()
        let destroyContinuation = try XCTUnwrap(nextDestroy)

        // Transport A was disconnected BEFORE waiting for display teardown
        XCTAssertNil(transport.connectedDeviceID)
        XCTAssertEqual(transport.disconnectReasons, [.userDisconnect])

        // 3. While A's virtualDisplay teardown is still paused, switch to .keepNative and connect TV B
        vdisplay.pauseAsyncDestroy = false
        controller.mirrorAspectMode = .keepNative
        await controller.connect(to: tvB)
        XCTAssertEqual(controller.activeTargetDevice?.id, "B")
        XCTAssertEqual(transport.connectedDeviceID, "B")
        let bitrateBeforeResume = controller.telemetry.bitrateKbps
        XCTAssertGreaterThan(bitrateBeforeResume, 0)

        // 4. Resume A's paused stopAndDestroyDisplayAsync() -> MUST NOT disconnect B or wipe state/telemetry!
        destroyContinuation.resume()
        await disconnectATask.value

        XCTAssertEqual(controller.activeTargetDevice?.id, "B")
        XCTAssertEqual(transport.connectedDeviceID, "B")
        XCTAssertEqual(transport.disconnectReasons, [.userDisconnect], "Stale teardown from A must not disconnect B")
        XCTAssertEqual(controller.telemetry.bitrateKbps, bitrateBeforeResume)
        guard case .streaming(let sessionB) = controller.state else {
            return XCTFail("Expected B to remain streaming, got \(controller.state)")
        }
        XCTAssertEqual(sessionB.device.id, "B")

        // 5. Stale transport event from A's handler MUST be ignored and not disrupt B
        let staleHandlerA = try XCTUnwrap(transport.allEventHandlers.first)
        staleHandlerA(.terminatedByHost(reason: "stale_a"))
        staleHandlerA(.connectionDropped)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(controller.activeTargetDevice?.id, "B")
        XCTAssertEqual(transport.connectedDeviceID, "B")

        // 6. Simulated video frames continue arriving on B's transport
        let onFrameB = try XCTUnwrap(capture.videoFrameHandlers.last)
        let frame = EncodedVideoFrame(
            frameID: 1,
            ptsMs: 16,
            isKeyFrame: true,
            isCodecConfig: false,
            codec: .h265,
            annexBData: Data([0x00, 0x00, 0x00, 0x01, 0x26])
        )
        onFrameB(frame)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(transport.sentVideoFrames.map(\.frameID), [1])
        XCTAssertEqual(transport.connectedDeviceID, "B")

        await controller.disconnect()
    }

    // MARK: - M3 Regression: Screen Lock / Sleep Cancels Pending Probe Even When Idle

    func testM3SleepOrScreenLockWhileIdleCancelsInFlightQuickConnectProbe() async throws {
        // Case 1: castController.handleSystemSleepOrScreenLock() called directly while idle
        do {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("quickscreen-m3-ctrl-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let discovery = DeviceDiscoveryRegistry(
                favorites: FavoritesStore(storageURL: tempDir.appendingPathComponent("fav.json"))
            )
            let (controller, _, _, _, transport) = makeController()
            XCTAssertEqual(controller.state, .idle)

            let probeGate = AsyncStream<CheckedContinuation<BootstrapProbeMetadata?, Never>>.makeStream()
            let coordinator = ConnectIntentCoordinator(
                discovery: discovery,
                castController: controller,
                probeBootstrap: { _ in
                    await withCheckedContinuation { continuation in
                        probeGate.continuation.yield(continuation)
                    }
                }
            )

            let probeTask = Task {
                try await coordinator.connectUsingQuickCodeOrAddress("192.168.1.55:9870")
            }

            var probeIter = probeGate.stream.makeAsyncIterator()
            let nextCont = await probeIter.next()
            let continuation = try XCTUnwrap(nextCont)

            // Screen lock fires on CastController while it is still .idle
            await controller.handleSystemSleepOrScreenLock()

            continuation.resume(returning: BootstrapProbeMetadata(
                device_id: "tv-b-lock",
                room_name: "锁屏期间电视 B",
                max_res: "1920x1080@60"
            ))

            let outcome = try await probeTask.value
            XCTAssertEqual(outcome, .cancelledByNewerIntent)
            XCTAssertNil(controller.activeTargetDevice)
            XCTAssertNil(transport.connectedDeviceID)
            XCTAssertEqual(controller.state, .idle)
        }

        // Case 2: intentCoordinator.handleSystemSleepOrScreenLock() called while idle
        do {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("quickscreen-m3-coord-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let discovery = DeviceDiscoveryRegistry(
                favorites: FavoritesStore(storageURL: tempDir.appendingPathComponent("fav.json"))
            )
            let (controller, _, _, _, transport) = makeController()
            XCTAssertEqual(controller.state, .idle)

            let probeGate = AsyncStream<CheckedContinuation<BootstrapProbeMetadata?, Never>>.makeStream()
            let coordinator = ConnectIntentCoordinator(
                discovery: discovery,
                castController: controller,
                probeBootstrap: { _ in
                    await withCheckedContinuation { continuation in
                        probeGate.continuation.yield(continuation)
                    }
                }
            )

            let probeTask = Task {
                try await coordinator.connectUsingQuickCodeOrAddress("192.168.1.56:9870")
            }

            var probeIter = probeGate.stream.makeAsyncIterator()
            let nextCont = await probeIter.next()
            let continuation = try XCTUnwrap(nextCont)

            await coordinator.handleSystemSleepOrScreenLock()

            continuation.resume(returning: BootstrapProbeMetadata(
                device_id: "tv-b-lock-2",
                room_name: "锁屏期间电视 B2",
                max_res: "1920x1080@60"
            ))

            let outcome = try await probeTask.value
            XCTAssertEqual(outcome, .cancelledByNewerIntent)
            XCTAssertNil(controller.activeTargetDevice)
            XCTAssertNil(transport.connectedDeviceID)
            XCTAssertEqual(controller.state, .idle)
        }
    }

    // MARK: - M4 Regression: Persist Manual History Even When Matching Existing Bonjour Device

    func testM4QuickConnectMatchingExistingBonjourDevicePersistsHistoryAcrossRestartRemovalAndUnstar() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-m4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let favURL = tempDir.appendingPathComponent("favorites.json")
        let discovery = DeviceDiscoveryRegistry(favorites: FavoritesStore(storageURL: favURL))
        let (controller, _, _, _, _) = makeController()
        let coordinator = ConnectIntentCoordinator(
            discovery: discovery,
            castController: controller,
            probeBootstrap: { _ in nil }
        )

        let tvA = DiscoveredDevice(
            id: "qs-bonjour-a",
            roomName: "兰亭会议室 A",
            organizationName: "HQ",
            host: "192.168.1.77",
            port: 9870,
            maxResolution: "3840x2160@60"
        )
        discovery.upsertBonjourDevice(tvA, serviceKey: "svc-a._quickscreen._tcp.local.@en0")
        XCTAssertFalse(discovery.isFavorite(tvA.id))

        // Connect by IP matching existing Bonjour device
        let outcome = try await coordinator.connectUsingQuickCodeOrAddress(tvA.host)
        guard case .connected(let connectedDevice) = outcome else {
            return XCTFail("Expected .connected, got \(outcome)")
        }
        XCTAssertEqual(connectedDevice.id, tvA.id)

        // 1. Survives app restart (fresh FavoritesStore & DeviceDiscoveryRegistry without mDNS)
        let restarted = DeviceDiscoveryRegistry(favorites: FavoritesStore(storageURL: favURL))
        XCTAssertEqual(restarted.devices.count, 1)
        XCTAssertEqual(restarted.devices.first?.id, tvA.id)
        XCTAssertEqual(restarted.devices.first?.host, tvA.host)

        // 2. Survives Bonjour service removal
        discovery.removeBonjourService(serviceKey: "svc-a._quickscreen._tcp.local.@en0")
        XCTAssertEqual(discovery.devices.count, 1)
        XCTAssertEqual(discovery.devices.first?.id, tvA.id)

        // 3. Survives star + unstar
        discovery.toggleFavorite(deviceID: tvA.id)
        XCTAssertTrue(discovery.isFavorite(tvA.id))
        discovery.toggleFavorite(deviceID: tvA.id)
        XCTAssertFalse(discovery.isFavorite(tvA.id))
        XCTAssertEqual(discovery.devices.count, 1)
        XCTAssertEqual(discovery.devices.first?.id, tvA.id)

        let restartedAfterUnstar = DeviceDiscoveryRegistry(favorites: FavoritesStore(storageURL: favURL))
        XCTAssertEqual(restartedAfterUnstar.devices.count, 1)
        XCTAssertEqual(restartedAfterUnstar.devices.first?.id, tvA.id)

        await coordinator.disconnect()
    }

    // MARK: - A4 Regression (macOS): Per-Codec Capability Ordering & Codec-Aware Clamping

    func testA4AsymmetricCodecCapabilitiesOrderCodecsFor4KAndClampCaptureToNegotiatedCodec() async throws {
        let asymmetricTV = DiscoveredDevice(
            id: "qs-asym-tv",
            roomName: "AVC4K-HEVC1080 电视",
            host: "192.168.1.88",
            port: 9870,
            supportedCodecs: [.h265, .h264],
            maxResolution: "3840x2160@60",
            codecCapabilities: "h265:1920x1080@60,h264:3840x2160@60"
        )

        // Codec preference ordering
        XCTAssertEqual(asymmetricTV.preferredCodecs(forWidth: 3840, height: 2160), [.h264, .h265])
        XCTAssertEqual(asymmetricTV.preferredCodecs(forWidth: 1920, height: 1080), [.h265, .h264])
        XCTAssertEqual(asymmetricTV.resolutionSpec, DeviceResolutionSpec(width: 3840, height: 2160, refreshRateHz: 60))
        XCTAssertEqual(asymmetricTV.resolutionSpec(for: .h265), DeviceResolutionSpec(width: 1920, height: 1080, refreshRateHz: 60))
        XCTAssertEqual(asymmetricTV.resolutionSpec(for: .h264), DeviceResolutionSpec(width: 3840, height: 2160, refreshRateHz: 60))

        // Connect requesting 4K extend: handshake MUST prefer [.h264, .h265],
        // AND if server still selects .h265, capture resolution MUST clamp to 1920x1080@60!
        let transport = FakeCastTransport()
        transport.nextOutcome = .welcome(SessionWelcome(
            sessionID: "sess-a4",
            sessionToken: "tok-a4",
            selectedCodec: .h265,
            udpMediaPort: 9871,
            initialBitrateKbps: 16000,
            gracePeriodSeconds: 15
        ))
        let (controller, _, capture, _, _) = makeController(transport: transport)
        controller.selectedMode = .extend
        controller.selectedPreset = .uhd4KHiDPI

        await controller.connect(to: asymmetricTV)

        XCTAssertEqual(transport.lastConnectRequest?.supportedCodecs, [.h264, .h265])
        XCTAssertEqual(transport.lastConnectRequest?.width, 3840)
        XCTAssertEqual(transport.lastConnectRequest?.height, 2160)

        guard case .streaming(let session) = controller.state else {
            return XCTFail("Expected streaming state, got \(controller.state)")
        }
        XCTAssertEqual(session.codec, .h265)
        XCTAssertEqual(session.width, 1920)
        XCTAssertEqual(session.height, 1080)
        XCTAssertEqual(session.fps, 60)
        XCTAssertEqual(capture.startedDisplays.last?.width, 1920)
        XCTAssertEqual(capture.startedDisplays.last?.height, 1080)
        XCTAssertEqual(capture.startedDisplays.last?.fps, 60)

        // Switching to 4K mirror fit16x9 while negotiated codec is .h265 MUST also clamp to 1920x1080@60!
        controller.mirrorAspectMode = .fit16x9
        controller.mirrorResolutionPreset = .uhd4K
        await controller.switchMode(to: .mirror)
        XCTAssertEqual(transport.switchModeCalls.last?.width, 1920)
        XCTAssertEqual(transport.switchModeCalls.last?.height, 1080)
        XCTAssertEqual(capture.startedDisplays.last?.width, 1920)
        XCTAssertEqual(capture.startedDisplays.last?.height, 1080)

        await controller.disconnect()
    }

    // MARK: - R1 [P0] Regression: Immutable CaptureTargetPlan & In-Flight Target Mutation

    func testR1InFlightSwitchToAppWindowDuringPausedMirror16x9NeverCapturesDesktopOrSystemAudio() async throws {
        let vdisplay = SpyVirtualDisplayManager()
        let capture = SpyScreenCapturer()
        let audio = SpyAudioCapturer()
        let transport = FakeCastTransport()
        let (controller, _, _, _, _) = makeController(
            vdisplay: vdisplay,
            capture: capture,
            audio: audio,
            transport: transport
        )
        let tvA = DiscoveredDevice(id: "A", roomName: "A", host: "192.168.1.88", port: 9870)

        await controller.refreshShareableWindows()
        controller.selectedMode = .mirror
        controller.mirrorAspectMode = .fit16x9
        controller.audioToTVEnabled = true
        vdisplay.pauseMirror = true

        let mirrorConnectTask = Task {
            await controller.connect(to: tvA)
        }
        var mirrorIter = vdisplay.pendingMirror.stream.makeAsyncIterator()
        let nextMirror = await mirrorIter.next()
        let proceedMirror = try XCTUnwrap(nextMirror)

        XCTAssertFalse(controller.isCasting)
        XCTAssertEqual(controller.state, .connecting(device: tvA))

        // User switches to appWindow while mirror 16:9 setup is still in flight, then picks window 501
        await controller.switchMode(to: .appWindow)
        await controller.selectShareableWindow(sampleWindows[0])

        // Stale mirror 16:9 returns late
        proceedMirror.resume()
        await mirrorConnectTask.value

        guard case .streaming(let session) = controller.state else {
            return XCTFail("Expected streaming state in appWindow, got \(controller.state)")
        }
        XCTAssertEqual(session.mode, .appWindow)
        XCTAssertEqual(controller.selectedWindowID, 501)
        XCTAssertEqual(session.windowID, 501)
        XCTAssertNil(session.displayID)
        XCTAssertTrue(capture.startedDisplays.isEmpty, "Desktop display(9002) MUST NEVER be captured after switching to appWindow")
        XCTAssertEqual(capture.startedTargets.map(\.target), [.window(501)])
        XCTAssertEqual(audio.startScopes, [.application(pid: 4201)], "System global audio MUST NEVER be captured under appWindow")
        XCTAssertEqual(controller.audioShareStatus, .appAudioActive(appName: "Keynote", localMuted: true))
        XCTAssertNil(vdisplay.activeDisplay, "Orphaned hardware mirror virtual display must be cleaned up")

        await controller.disconnect()
    }

    func testR1DirectModeMutationDuringHandshakeAndPinPlanPreservation() async throws {
        // 1. Direct property mutation of selectedMode while awaiting handshake must block stale capture
        do {
            let vdisplay = SpyVirtualDisplayManager()
            let capture = SpyScreenCapturer()
            let audio = SpyAudioCapturer()
            let transport = FakeCastTransport()
            transport.holdHandshake = true
            let (controller, _, _, _, _) = makeController(
                vdisplay: vdisplay,
                capture: capture,
                audio: audio,
                transport: transport
            )

            controller.selectedMode = .mirror
            controller.mirrorAspectMode = .fit16x9
            controller.audioToTVEnabled = true

            let connectTask = Task {
                await controller.connect(to: sampleTV)
            }
            var iter = transport.pending.stream.makeAsyncIterator()
            let nextCont = await iter.next()
            let cont = try XCTUnwrap(nextCont)

            // Mutate selectedMode directly without calling switchMode
            controller.selectedMode = .appWindow
            cont.resume()
            await connectTask.value

            XCTAssertEqual(controller.state, .idle)
            XCTAssertTrue(capture.startedTargets.isEmpty)
            XCTAssertTrue(audio.startScopes.isEmpty)
            XCTAssertNil(vdisplay.activeDisplay)
        }

        // 2. PIN flow preserves pendingPinPlan, and mutating mode while .pinRequired invalidates stale PIN attempt
        do {
            let transport = FakeCastTransport()
            transport.nextOutcome = .pinChallenge(nonce: "nonce-r1")
            let (controller, vdisplay, capture, _, _) = makeController(transport: transport)
            controller.selectedMode = .mirror
            controller.mirrorAspectMode = .keepNative

            await controller.connect(to: sampleTV)
            XCTAssertEqual(controller.state, .pinRequired(device: sampleTV, nonce: "nonce-r1"))

            // Switch mode to .extend while waiting for PIN -> reconnects with .extend plan
            transport.nextOutcome = .pinChallenge(nonce: "nonce-r1-extend")
            await controller.switchMode(to: .extend)
            XCTAssertEqual(controller.state, .pinRequired(device: sampleTV, nonce: "nonce-r1-extend"))
            XCTAssertEqual(transport.lastConnectRequest?.desiredMode, .extend)

            await controller.submitPin("1234")
            guard case .streaming(let session) = controller.state else {
                return XCTFail("Expected streaming in extend mode after PIN submit, got \(controller.state)")
            }
            XCTAssertEqual(session.mode, .extend)
            XCTAssertEqual(vdisplay.activeDisplay?.displayID, 9001)
            XCTAssertEqual(capture.startedDisplays.last?.displayID, 9001)

            await controller.disconnect()
        }
    }

    // MARK: - R2 [P1] Regression: Virtual Display Ownership Across Concurrent Disconnect & Connect

    func testR2StaleDisconnectPausedInStopCaptureDoesNotDestroyNewTVExtendVirtualDisplay() async throws {
        let tvA = DiscoveredDevice(id: "A", roomName: "A", host: "192.168.1.88", port: 9870)
        let tvB = DiscoveredDevice(id: "B", roomName: "B", host: "192.168.1.89", port: 9870)
        let vdisplay = SpyVirtualDisplayManager()
        let capture = SpyScreenCapturer()
        let transport = FakeCastTransport()
        let (controller, _, _, _, _) = makeController(
            vdisplay: vdisplay,
            capture: capture,
            transport: transport
        )

        controller.selectedMode = .extend
        await controller.connect(to: tvA)
        XCTAssertEqual(vdisplay.activeDisplay?.deviceID, "A")
        XCTAssertEqual(transport.connectedDeviceID, "A")

        // Pause TV A's disconnect inside screenCapturer.stopCapture()
        capture.pauseStop = true
        let stopATask = Task {
            await controller.disconnect()
        }
        var stopIter = capture.stopGate.stream.makeAsyncIterator()
        let nextStop = await stopIter.next()
        let finishStopA = try XCTUnwrap(nextStop)

        // Connect TV B in .extend mode while A is paused in stopCapture()
        await controller.connect(to: tvB)
        XCTAssertEqual(controller.activeTargetDevice?.id, "B")
        XCTAssertEqual(transport.connectedDeviceID, "B")
        XCTAssertEqual(vdisplay.activeDisplay?.deviceID, "B")

        // Resume TV A's delayed teardown -> MUST NOT destroy B's virtual display or disconnect B!
        finishStopA.resume()
        await stopATask.value

        XCTAssertEqual(controller.activeTargetDevice?.id, "B")
        XCTAssertEqual(transport.connectedDeviceID, "B")
        XCTAssertEqual(vdisplay.activeDisplay?.deviceID, "B", "Stale disconnect from A must NOT destroy B's virtual display")
        guard case .streaming(let sessionB) = controller.state else {
            return XCTFail("Expected B to remain streaming, got \(controller.state)")
        }
        XCTAssertEqual(sessionB.device.id, "B")

        // Subsequent frames from B's capture continue transmitting cleanly
        let onFrameB = try XCTUnwrap(capture.videoFrameHandlers.last)
        onFrameB(EncodedVideoFrame(
            frameID: 77,
            ptsMs: 33,
            isKeyFrame: true,
            codec: .h265,
            annexBData: Data([0x00, 0x00, 0x00, 0x01, 0x26])
        ))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(transport.sentVideoFrames.map(\.frameID), [77])

        await controller.disconnect()
    }

    // MARK: - R3 [P1] Regression: Stale Capture Generation & ActiveCaptureToken Guards

    func testR3RapidWindowSwitchOutOfOrderCompletionDropsStaleFramesAndQueuedPackets() async throws {
        let capture = SpyScreenCapturer()
        let audio = SpyAudioCapturer()
        let transport = FakeCastTransport()
        let (controller, _, _, _, _) = makeController(
            capture: capture,
            audio: audio,
            transport: transport
        )

        await controller.refreshShareableWindows()
        controller.selectedMode = .appWindow
        controller.audioToTVEnabled = true
        await controller.selectShareableWindow(sampleWindows[0]) // 501
        await controller.connect(to: sampleTV)
        XCTAssertEqual(capture.startedTargets.last?.target, .window(501))

        // Pause window 502 startCapture so window 503 overtakes it
        capture.pauseStart = true
        let slow502 = Task {
            await controller.selectShareableWindow(sampleWindows[1]) // 502
        }
        var startIter = capture.startGate.stream.makeAsyncIterator()
        let nextStart = await startIter.next()
        let resume502 = try XCTUnwrap(nextStart)

        // Rapidly switch to window 503 -> completes immediately
        await controller.selectShareableWindow(sampleWindows[2]) // 503
        XCTAssertEqual(capture.startedTargets.last?.target, .window(503))
        let onFrame503 = try XCTUnwrap(capture.videoFrameHandlers.last)

        // Now window 502 finishes late
        resume502.resume()
        await slow502.value
        let onFrame502 = try XCTUnwrap(capture.videoFrameHandlers.last)

        // Inject a stale frame from 502's callback and a live frame from 503's callback
        onFrame502(EncodedVideoFrame(
            frameID: 502,
            ptsMs: 10,
            isKeyFrame: true,
            codec: .h265,
            annexBData: Data([0x01, 0x02])
        ))
        onFrame503(EncodedVideoFrame(
            frameID: 503,
            ptsMs: 20,
            isKeyFrame: true,
            codec: .h265,
            annexBData: Data([0x03, 0x04])
        ))
        try await Task.sleep(for: .milliseconds(80))

        guard case .streaming(let session) = controller.state else {
            return XCTFail("Expected streaming on window 503, got \(controller.state)")
        }
        XCTAssertEqual(session.windowID, 503)
        XCTAssertEqual(transport.sentVideoFrames.map(\.frameID), [503], "Stale window 502 frame MUST be dropped")

        // Also verify MediaSendQueue drops in-flight queued frames/audio whose token was invalidated
        let queueTransport = FakeCastTransport()
        let video = MediaSendProbe(blocking: 1), audioProbe = MediaSendProbe(blocking: 1)
        queueTransport.videoProbe = video
        queueTransport.audioProbe = audioProbe
        let tokenBox = ActiveCaptureTokenBox(ActiveCaptureToken(opID: 1, generation: 1))
        let queue = MediaSendQueue(transport: queueTransport, activeTokenBox: tokenBox)
        let oldToken = ActiveCaptureToken(opID: 1, generation: 1)
        let newToken = ActiveCaptureToken(opID: 1, generation: 2)

        queue.enqueueVideo(EncodedVideoFrame(frameID: 1, ptsMs: 1, isKeyFrame: true, codec: .h264, annexBData: Data([1])), token: oldToken)
        queue.enqueueAudio(EncodedAudioPacket(ptsMs: 1, payload: Data([1])), token: oldToken)
        try await video.expect([], held: true)
        try await audioProbe.expect([], held: true)
        queue.enqueueVideo(EncodedVideoFrame(frameID: 2, ptsMs: 2, isKeyFrame: false, codec: .h264, annexBData: Data([2])), token: oldToken)
        queue.enqueueAudio(EncodedAudioPacket(ptsMs: 2, payload: Data([9, 9])), token: oldToken)
        // Both streams are already sending 1. Neither may submit 2 after token rotation.
        tokenBox.set(newToken)
        queue.enqueueVideo(EncodedVideoFrame(frameID: 3, ptsMs: 3, isKeyFrame: true, codec: .h264, annexBData: Data([3])), token: newToken)
        queue.enqueueAudio(EncodedAudioPacket(ptsMs: 3, payload: Data([3])), token: newToken)
        await video.release()
        await audioProbe.release()
        try await video.expect([1, 3])
        try await audioProbe.expect([1, 3])
        queue.close()

        await controller.disconnect()
    }

    // MARK: - S1 / R4 [P1] Regression: AVC-Only TV Negotiates H.264 Only & Starts H.264 Capture

    func testS1R4AVCOnlyDeviceSendsH264OnlyInHelloAndStartsH264Capture() async throws {
        let avcOnlyTV = DiscoveredDevice(
            id: "AVC",
            roomName: "AVC Only TV",
            host: "192.168.1.10",
            port: 9870,
            supportedCodecs: [.h264],
            maxResolution: "3840x2160@60",
            codecCapabilities: "h264:3840x2160@60"
        )
        let transport = FakeCastTransport()
        transport.nextOutcome = .welcome(SessionWelcome(
            sessionID: "sess-avc",
            sessionToken: "tok-avc",
            selectedCodec: .h264,
            udpMediaPort: 9871,
            initialBitrateKbps: 20_000,
            gracePeriodSeconds: 15
        ))
        let (controller, _, capture, _, _) = makeController(transport: transport)
        controller.selectedMode = .extend
        controller.selectedPreset = .uhd4KHiDPI

        await controller.connect(to: avcOnlyTV)

        XCTAssertEqual(transport.lastConnectRequest?.supportedCodecs, [.h264])
        guard case .streaming(let session) = controller.state else {
            return XCTFail("Expected streaming state, got \(controller.state)")
        }
        XCTAssertEqual(session.codec, .h264)
        XCTAssertEqual(capture.startedDisplays.last?.codec, .h264)
        XCTAssertEqual(capture.startedDisplays.last?.width, 3840)
        XCTAssertEqual(capture.startedDisplays.last?.height, 2160)

        await controller.disconnect()
    }
}

extension CastControllerTests {
    func testDiagnosticsSelectionByCodeAndIPDoesNotConnectOrCapture() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let discovery = DeviceDiscoveryRegistry(favorites: FavoritesStore(storageURL: url))
        let (controller, _, capture, _, _) = makeController()
        let coordinator = ConnectIntentCoordinator(discovery: discovery, castController: controller) { _ in
            BootstrapProbeMetadata(device_id: "stable-id", room_name: "Test")
        }
        let quick = try QuickConnectResolver.encode(host: "192.168.8.56", port: 9870)
        for input in [quick, "192.168.8.56"] {
            let target = try await coordinator.selectUsingQuickCodeOrAddress(input)
            XCTAssertEqual(target?.id, "stable-id")
            XCTAssertEqual(coordinator.selectedDeviceID, "stable-id")
            XCTAssertEqual(controller.state, .idle)
            XCTAssertTrue(capture.startedDisplays.isEmpty)
            XCTAssertTrue(capture.startedTargets.isEmpty)
        }
    }
}

extension CastControllerTests {
    func testDiagnosticsOnlyBootstrapCannotPopulateQuickConnectListOrStartCapture() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let discovery = DeviceDiscoveryRegistry(favorites: FavoritesStore(storageURL: url))
        let (controller, _, capture, _, _) = makeController()
        let coordinator = ConnectIntentCoordinator(discovery: discovery, castController: controller) { _ in
            BootstrapProbeMetadata(diagnostics_only: true, device_id: "diagnostic-target")
        }
        coordinator.selectedDeviceID = "existing-target"
        var diagnostic: DiscoveredDevice?
        let target = try await coordinator.selectUsingQuickCodeOrAddress("192.168.8.56") { diagnostic = $0 }
        XCTAssertNil(target)
        XCTAssertEqual(diagnostic?.id, "diagnostic-target")
        XCTAssertEqual(coordinator.selectedDeviceID, "existing-target")
        XCTAssertTrue(discovery.devices.isEmpty)
        let result = try await coordinator.connectUsingQuickCodeOrAddress("192.168.8.56")
        XCTAssertEqual(result, .cancelledByNewerIntent)
        XCTAssertTrue(discovery.devices.isEmpty)
        discovery.upsertManualDevice(DiscoveredDevice(id: "old", roomName: "", host: "192.168.8.56"))
        let previous = try await coordinator.selectUsingQuickCodeOrAddress("192.168.8.56")
        XCTAssertNil(previous, "a persisted address cannot bypass diagnostics-only bootstrap")
        XCTAssertEqual(controller.state, .idle)
        XCTAssertTrue(capture.startedDisplays.isEmpty)
        XCTAssertTrue(capture.startedTargets.isEmpty)
    }
}
