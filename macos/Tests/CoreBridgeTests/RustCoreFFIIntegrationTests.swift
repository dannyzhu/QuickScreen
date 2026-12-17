import CoreVideo
import Foundation
import XCTest
@testable import CoreBridge
@testable import QuickScreenKit
@testable import QuickScreenSystem

final class RustCoreFFIIntegrationTests: XCTestCase {
    func testRustFfiQuickCodeAndTargetParserMatchSwift() throws {
        let rustCode = try QuickScreenCoreFFI.encodeQuickCode(host: "192.168.1.88", port: 9870)
        let swiftCode = try QuickConnectResolver.encode(host: "192.168.1.88", port: 9870)
        XCTAssertEqual(rustCode, "000-5CC")
        XCTAssertEqual(rustCode, swiftCode)

        let decoded = try QuickScreenCoreFFI.decodeQuickCode("000-5CC")
        XCTAssertEqual(decoded.host, "192.168.1.88")
        XCTAssertEqual(decoded.port, 9870)

        let parsed = try QuickScreenCoreFFI.parseConnectTarget("10.20.3.45:9875")
        XCTAssertEqual(parsed.host, "10.20.3.45")
        XCTAssertEqual(parsed.port, 9875)
    }

    func testRustFfiPinHmacMatchesSwiftPinAuth() throws {
        let rustMac = try QuickScreenCoreFFI.computePinHmac(nonce: "nonce-test-123", pin: "4829")
        let swiftMac = PinAuth.computeHmacHex(nonce: "nonce-test-123", pin: "4829")
        XCTAssertEqual(rustMac, swiftMac)
        XCTAssertTrue(QuickScreenCoreFFI.verifyPinHmac(nonce: "nonce-test-123", pin: "4829", providedHex: rustMac))
        XCTAssertFalse(QuickScreenCoreFFI.verifyPinHmac(nonce: "nonce-test-123", pin: "0000", providedHex: rustMac))
    }

    func testRustFfiEndToEndStreamingPingSwitchModeAndResume() async throws {
        let receiver = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: "4829", preemptionPolicy: .lastWins)
        defer { receiver.stop() }

        XCTAssertGreaterThan(receiver.tcpPort, 0)
        XCTAssertGreaterThan(receiver.udpPort, 0)

        let transport = RustCoreCastTransport()
        let device = DiscoveredDevice(
            id: "qs-rust-e2e",
            roomName: "Rust Loopback TV",
            host: "127.0.0.1",
            port: receiver.tcpPort
        )
        let req = CastHandshakeRequest(
            clientID: "mac-ffi-test",
            clientName: "Danny's MacBook Pro",
            desiredMode: .extend,
            width: 1920,
            height: 1080,
            fps: 60,
            audioEnabled: true
        )

        // When connecting to a PIN-protected Rust receiver, submitPin completes the connection
        let outcome = try await transport.connect(device: device, request: req) { _ in }
        let welcome: SessionWelcome
        switch outcome {
        case .pinChallenge:
            welcome = try await transport.submitPin("4829")
        case .welcome(let w):
            welcome = w
        case .rejected(let code, _):
            return XCTFail("Unexpected reject: \(code)")
        }

        // Send a multi-fragment video frame (> 1200B MTU) + audio packet through Rust FFI
        let videoPayload = Data((0..<2600).map { UInt8(($0 * 7) & 0xFF) })
        let videoFrame = EncodedVideoFrame(
            frameID: 42,
            ptsMs: 1000,
            isKeyFrame: true,
            isCodecConfig: true,
            codec: .h265,
            annexBData: videoPayload
        )
        await transport.sendVideoFrame(videoFrame)

        let audioPayload = Data((0..<480).map { UInt8($0 & 0xFF) })
        await transport.sendAudioPacket(EncodedAudioPacket(ptsMs: 1010, payload: audioPayload))

        let receivedVideo = try XCTUnwrap(receiver.pollVideoFrame(timeoutMs: 2000))
        XCTAssertEqual(receivedVideo.frameID, 42)
        XCTAssertEqual(receivedVideo.ptsMs, 1000)
        XCTAssertTrue(receivedVideo.isKeyFrame)
        XCTAssertEqual(receivedVideo.data, videoPayload)

        let receivedAudio = try XCTUnwrap(receiver.pollAudioFrame(timeoutMs: 2000))
        XCTAssertEqual(receivedAudio.ptsMs, 1010)
        XCTAssertEqual(receivedAudio.data, audioPayload)

        // Test live control commands + RTT ping
        try await transport.sendSwitchMode(mode: .mirror, width: 1920, height: 1200, fps: 60)
        try await transport.sendSwitchMode(mode: .appWindow, width: 1440, height: 900, fps: 60)
        try await transport.sendSetAudio(enabled: false)
        let rttUs = try transport.pingRttMicroseconds()
        XCTAssertLessThan(rttUs, 1_000_000)

        // Simulate abrupt Wi-Fi drop and verify 15s RESUME_SESSION recovery
        transport.simulateAbruptDrop()
        let resumed = try await transport.resumeSession(
            device: device,
            sessionID: welcome.sessionID,
            sessionToken: welcome.sessionToken
        )
        XCTAssertGreaterThan(resumed.udpMediaPort, 0)

        // Stream another frame after resume!
        let postResumePayload = Data([0x00, 0x00, 0x00, 0x01, 0x65, 0xDE, 0xAD, 0xBE, 0xEF])
        await transport.sendVideoFrame(EncodedVideoFrame(
            frameID: 43,
            ptsMs: 2000,
            isKeyFrame: true,
            codec: .h265,
            annexBData: postResumePayload
        ))
        let receivedAfterResume = try XCTUnwrap(receiver.pollVideoFrame(timeoutMs: 2000))
        XCTAssertEqual(receivedAfterResume.frameID, 43)
        XCTAssertEqual(receivedAfterResume.data, postResumePayload)

        await transport.disconnect(reason: .userDisconnect)
    }

    func testPureSwiftTransportInteroperatesWithLiveRustReceiver() async throws {
        let rustReceiver = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
        defer { rustReceiver.stop() }

        let swiftTransport = SwiftCastTransport(forceTcpMediaFallback: true, useTLS: true)
        let device = DiscoveredDevice(
            id: "qs-interop",
            roomName: "Rust Interop TV",
            host: "127.0.0.1",
            port: rustReceiver.tcpPort
        )
        let req = CastHandshakeRequest(
            clientID: "mac-swift-wire",
            clientName: "Swift Wire Sender",
            desiredMode: .mirror,
            width: 1280,
            height: 720,
            fps: 60,
            audioEnabled: false
        )

        let outcome = try await swiftTransport.connect(device: device, request: req) { _ in }
        guard case .welcome = outcome else {
            return XCTFail("Expected WELCOME from live Rust ReceiverServer, got \(outcome)")
        }

        let payload = Data([0x00, 0x00, 0x00, 0x01, 0x65, 0x11, 0x22, 0x33, 0x44])
        await swiftTransport.sendVideoFrame(EncodedVideoFrame(
            frameID: 77,
            ptsMs: 333,
            isKeyFrame: true,
            codec: .h264,
            annexBData: payload
        ))

        let received = try XCTUnwrap(rustReceiver.pollVideoFrame(timeoutMs: 2000))
        XCTAssertEqual(received.frameID, 77)
        XCTAssertEqual(received.ptsMs, 333)
        XCTAssertEqual(received.data, payload)

        await swiftTransport.disconnect(reason: .userDisconnect)
    }

    func testVideoToolboxHardwareEncodedFrameStreamsThroughRustCoreEndToEnd() async throws {
        let rustReceiver = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
        defer { rustReceiver.stop() }

        let transport = RustCoreCastTransport()
        let device = DiscoveredDevice(
            id: "qs-vt-rust",
            roomName: "Hardware Encode TV",
            host: "127.0.0.1",
            port: rustReceiver.tcpPort
        )
        let req = CastHandshakeRequest(
            clientID: "mac-vt-e2e",
            clientName: "Mac VideoToolbox",
            desiredMode: .extend,
            width: 640,
            height: 360,
            fps: 60,
            audioEnabled: false
        )
        let outcome = try await transport.connect(device: device, request: req) { _ in }
        guard case .welcome = outcome else {
            return XCTFail("Expected welcome, got \(outcome)")
        }

        // Encode a real NV12 frame with VideoToolbox hardware H.264 encoder
        let encodedBox = LockedFrameBox()
        let encoder = try VideoToolboxEncoder(width: 640, height: 360, fps: 60, codec: .h264, bitrateKbps: 2000) { frame in
            encodedBox.set(frame)
        }

        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            640,
            360,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &pb
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(pb)

        try encoder.encode(pixelBuffer: pixelBuffer, ptsMs: 555)
        encoder.flush()
        encoder.invalidate()

        let hwFrame = try XCTUnwrap(encodedBox.frame)
        XCTAssertEqual(Array(hwFrame.annexBData.prefix(4)), [0x00, 0x00, 0x00, 0x01])

        // Stream hardware-encoded Annex-B frame through Rust quickscreen-core FFI!
        await transport.sendVideoFrame(hwFrame)

        let received = try XCTUnwrap(rustReceiver.pollVideoFrame(timeoutMs: 2000))
        XCTAssertEqual(received.ptsMs, 555)
        XCTAssertTrue(received.isKeyFrame)
        XCTAssertEqual(received.data, hwFrame.annexBData)

        await transport.disconnect(reason: .userDisconnect)
    }

    func testTofuCertFingerprintTrustAndMismatchRejection() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-tofu-ffi-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let certStore = TrustedDeviceCertStore(storageURL: tempDir.appendingPathComponent("trusted_certs.json"))

        let receiver1 = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
        defer { receiver1.stop() }
        let fp1 = try XCTUnwrap(receiver1.certSha256)
        XCTAssertEqual(fp1.count, 64)

        let transport1 = RustCoreCastTransport(certStore: certStore)
        let tv1 = DiscoveredDevice(id: "qs-tofu-room", roomName: "TOFU Room", host: "127.0.0.1", port: receiver1.tcpPort)
        let req = CastHandshakeRequest(
            clientID: "mac-tofu",
            clientName: "Mac TOFU",
            desiredMode: .mirror,
            width: 1920,
            height: 1080,
            fps: 60,
            audioEnabled: false
        )

        // First connection trusts and pins cert fingerprint in store
        let firstOutcome = try await transport1.connect(device: tv1, request: req) { _ in }
        guard case .welcome = firstOutcome else {
            return XCTFail("Expected welcome on TOFU first connection, got \(firstOutcome)")
        }
        XCTAssertEqual(certStore.expectedFingerprint(forDeviceID: "qs-tofu-room"), fp1.lowercased())
        await transport1.disconnect(reason: .userDisconnect)

        // Second receiver generates a DIFFERENT self-signed TLS cert -> same device ID MUST be rejected!
        let receiver2 = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
        defer { receiver2.stop() }
        let fp2 = try XCTUnwrap(receiver2.certSha256)
        XCTAssertNotEqual(fp1, fp2)

        let transport2 = RustCoreCastTransport(certStore: certStore)
        let tv2SameID = DiscoveredDevice(id: "qs-tofu-room", roomName: "TOFU Room", host: "127.0.0.1", port: receiver2.tcpPort)
        do {
            _ = try await transport2.connect(device: tv2SameID, request: req) { _ in }
            XCTFail("Expected TransportError.untrustedDeviceIdentity when server cert fingerprint changed")
        } catch let error as TransportError {
            guard case .untrustedDeviceIdentity(let deviceID, let expected, let actual) = error else {
                return XCTFail("Expected untrustedDeviceIdentity, got \(error)")
            }
            XCTAssertEqual(deviceID, "qs-tofu-room")
            XCTAssertEqual(expected, fp1.lowercased())
            XCTAssertEqual(actual, fp2.lowercased())
        }
    }

    func testNegotiatedCodecAndHandshakeParamsPropagateThroughConnectEx() async throws {
        let receiver = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
        defer { receiver.stop() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-neg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let transport = RustCoreCastTransport(certStore: TrustedDeviceCertStore(storageURL: tempDir.appendingPathComponent("certs.json")))
        let tv = DiscoveredDevice(id: "qs-h264-tv", roomName: "H264 TV", host: "127.0.0.1", port: receiver.tcpPort)
        let req = CastHandshakeRequest(
            clientID: "mac-h264",
            clientName: "Mac H264",
            supportedCodecs: [.h264],
            desiredMode: .mirror,
            width: 1280,
            height: 720,
            fps: 30,
            audioEnabled: false
        )

        let outcome = try await transport.connect(device: tv, request: req) { _ in }
        guard case .welcome(let welcome) = outcome else {
            return XCTFail("Expected welcome, got \(outcome)")
        }
        XCTAssertEqual(welcome.selectedCodec, .h264)

        let eventJSON = try XCTUnwrap(receiver.pollEventJSON(timeoutMs: 2000))
        XCTAssertTrue(eventJSON.contains("\"session_started\""))
        XCTAssertTrue(eventJSON.contains("\"h264\""))
        XCTAssertTrue(eventJSON.contains("\"mirror\""))
        XCTAssertTrue(eventJSON.contains("1280"))
        XCTAssertTrue(eventJSON.contains("720"))
        XCTAssertTrue(eventJSON.contains("\"audio_enabled\":false"))

        await transport.disconnect(reason: .userDisconnect)
    }

    func testReceiverForceDisconnectDeliversTerminatedByHostEventNotConnectionDropped() async throws {
        let receiver = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
        defer { receiver.stop() }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-term-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let terminated = expectation(description: "Sender receives terminatedByHost when TV force-disconnects")
        let dropFlag = LockedFlagBox()
        let transport = RustCoreCastTransport(certStore: TrustedDeviceCertStore(storageURL: tempDir.appendingPathComponent("certs.json")))
        let tv = DiscoveredDevice(id: "qs-term-tv", roomName: "Term TV", host: "127.0.0.1", port: receiver.tcpPort)
        let req = CastHandshakeRequest(
            clientID: "mac-term",
            clientName: "Mac Term",
            desiredMode: .mirror,
            width: 1920,
            height: 1080,
            fps: 60,
            audioEnabled: false
        )

        guard case .welcome = try await transport.connect(device: tv, request: req, eventHandler: { event in
            switch event {
            case .terminatedByHost:
                terminated.fulfill()
            case .connectionDropped:
                dropFlag.set(true)
            default:
                break
            }
        }) else {
            return XCTFail("Connect failed")
        }

        receiver.forceDisconnect()
        await fulfillment(of: [terminated], timeout: 2.0)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(dropFlag.get(), "Host forceDisconnect must NOT also emit connectionDropped")
        await transport.disconnect(reason: .userDisconnect)
    }

    func testReceiverPreemptActiveDeliversPreemptedEventWithClientName() async throws {
        let receiver = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
        defer { receiver.stop() }

        let preempted = expectation(description: "Sender receives preempted event with AirPlay client name")
        let preemptedBy = LockedStringBox()
        let transport = RustCoreCastTransport()
        let tv = DiscoveredDevice(id: "qs-preempt-tv", roomName: "Preempt TV", host: "127.0.0.1", port: receiver.tcpPort)
        let req = CastHandshakeRequest(
            clientID: "mac-preempt",
            clientName: "Mac Preempt",
            desiredMode: .mirror,
            width: 1920,
            height: 1080,
            fps: 60,
            audioEnabled: false
        )

        guard case .welcome = try await transport.connect(device: tv, request: req, eventHandler: { event in
            if case .preempted(let by) = event {
                preemptedBy.set(by)
                preempted.fulfill()
            }
        }) else {
            return XCTFail("Connect failed")
        }

        receiver.preemptActive(byClientName: "iPhone 16 Pro (AirPlay)")
        await fulfillment(of: [preempted], timeout: 2.0)
        XCTAssertEqual(preemptedBy.get(), "iPhone 16 Pro (AirPlay)")
        await transport.disconnect(reason: .userDisconnect)
    }

    func testAbruptReceiverStopDeliversConnectionDroppedEvent() async throws {
        let receiver = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)

        let dropped = expectation(description: "Sender receives connectionDropped when receiver stops abruptly")
        let transport = RustCoreCastTransport()
        let tv = DiscoveredDevice(id: "qs-abrupt-tv", roomName: "Abrupt TV", host: "127.0.0.1", port: receiver.tcpPort)
        let req = CastHandshakeRequest(
            clientID: "mac-abrupt",
            clientName: "Mac Abrupt",
            desiredMode: .mirror,
            width: 1920,
            height: 1080,
            fps: 60,
            audioEnabled: false
        )

        guard case .welcome = try await transport.connect(device: tv, request: req, eventHandler: { event in
            if case .connectionDropped = event {
                dropped.fulfill()
            }
        }) else {
            receiver.stop()
            return XCTFail("Connect failed")
        }

        receiver.stop()
        await fulfillment(of: [dropped], timeout: 2.0)
        await transport.disconnect(reason: .userDisconnect)
    }

    @MainActor
    func testEndToEndCastControllerForceDisconnectRestoresAudioAndDestroysVirtualDisplayWithZeroReconnects() async throws {
        final class E2EVirtualDisplaySpy: VirtualDisplayManaging, @unchecked Sendable {
            var activeDisplay: VirtualDisplayHandle?
            var destroyCount = 0
            func createDisplay(forDeviceID deviceID: String, name: String, preset: VirtualDisplayPreset) throws -> VirtualDisplayHandle {
                let h = VirtualDisplayHandle(displayID: 9100, serialNumber: 1, deviceID: deviceID, preset: preset)
                activeDisplay = h
                return h
            }
            func updatePreset(_ preset: VirtualDisplayPreset) throws {}
            func destroyDisplay() { destroyCount += 1; activeDisplay = nil }
        }
        final class E2EScreenCaptureSpy: ScreenCapturing, @unchecked Sendable {
            var stopCount = 0
            func startCapture(target: CaptureTarget, width: Int, height: Int, fps: Int, codec: VideoCodec, onFrame: @escaping @Sendable (EncodedVideoFrame) -> Void, onFallbackAudioPacket: (@Sendable (EncodedAudioPacket) -> Void)?) async throws {}
            func requestKeyFrame() {}
            func stopCapture() async { stopCount += 1 }
        }
        final class E2EAudioSpy: AudioCapturing, @unchecked Sendable {
            var isRunning = false
            var stopCount = 0
            func startCapture(scope: AudioCaptureScope, muteLocalOutput: Bool, onAudioPacket: @escaping @Sendable (EncodedAudioPacket) -> Void) async throws {
                isRunning = true
            }
            func updateMuteLocalOutput(_ muted: Bool) throws {}
            func stopCapture() {
                if isRunning { stopCount += 1; isRunning = false }
            }
        }

        let receiver = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
        defer { receiver.stop() }

        let vdisplay = E2EVirtualDisplaySpy()
        let capture = E2EScreenCaptureSpy()
        let audio = E2EAudioSpy()
        let transport = RustCoreCastTransport()
        let controller = CastController(
            virtualDisplay: vdisplay,
            screenCapturer: capture,
            audioCapturer: audio,
            transport: transport,
            physicalDisplaysProvider: {
                [PhysicalDisplayInfo(id: 100, name: "Built-in", width: 1920, height: 1080, isMain: true)]
            },
            graceTickInterval: .milliseconds(20)
        )
        controller.selectedMode = .extend
        controller.audioToTVEnabled = true

        let tv = DiscoveredDevice(id: "qs-e2e-force", roomName: "E2E Force TV", host: "127.0.0.1", port: receiver.tcpPort)
        await controller.connect(to: tv)
        guard case .streaming = controller.state else {
            return XCTFail("Expected streaming, got \(controller.state)")
        }
        XCTAssertNotNil(vdisplay.activeDisplay)
        XCTAssertTrue(audio.isRunning)

        // TV admin force-disconnects -> CastController MUST restore local audio & destroy virtual display with 0 reconnects!
        receiver.forceDisconnect()
        for _ in 0..<40 {
            if controller.state == .idle { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        // Wait extra window to prove no reconnect grace starts
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertEqual(controller.state, .idle)
        XCTAssertEqual(controller.lastError, CastController.hostTerminatedErrorMessage)
        XCTAssertNil(vdisplay.activeDisplay)
        XCTAssertEqual(vdisplay.destroyCount, 1)
        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(audio.stopCount, 1)
        XCTAssertEqual(controller.audioShareStatus, .off)
    }

    func testTofuUnifiedIdentityAcrossBonjourAndQuickConnectManualEntry() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-tofu-unified-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let certStore = TrustedDeviceCertStore(storageURL: tempDir.appendingPathComponent("trusted_certs.json"))
        let receiver1 = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
        defer { receiver1.stop() }
        let fp1 = try XCTUnwrap(receiver1.certSha256)

        let req = CastHandshakeRequest(
            clientID: "mac-unified",
            clientName: "Mac Unified",
            desiredMode: .mirror,
            width: 1920,
            height: 1080,
            fps: 60,
            audioEnabled: false
        )

        // 1. First connect via Bonjour ID
        let t1 = RustCoreCastTransport(certStore: certStore)
        let bonjourTV = DiscoveredDevice(id: "qs-bonjour-id", roomName: "Bonjour TV", host: "127.0.0.1", port: receiver1.tcpPort)
        guard case .welcome = try await t1.connect(device: bonjourTV, request: req, eventHandler: { _ in }) else {
            return XCTFail("Expected welcome via Bonjour")
        }
        await t1.disconnect(reason: .userDisconnect)

        // 2. Reconnect to same TV via Quick-Connect manual ID -> uses unified certStore record and succeeds
        let t2 = RustCoreCastTransport(certStore: certStore)
        let manualTV = DiscoveredDevice.manual(from: ResolvedEndpoint(host: "127.0.0.1", port: receiver1.tcpPort, source: .quickCode))
        guard case .welcome = try await t2.connect(device: manualTV, request: req, eventHandler: { _ in }) else {
            return XCTFail("Expected welcome via Quick-Connect manual entry")
        }
        await t2.disconnect(reason: .userDisconnect)

        // 3. Different receiver with new cert on same host via Quick-Connect manual ID -> rejected as mismatch!
        let receiver2 = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
        defer { receiver2.stop() }
        let fp2 = try XCTUnwrap(receiver2.certSha256)
        XCTAssertNotEqual(fp1, fp2)

        let t3 = RustCoreCastTransport(certStore: certStore)
        let manualTV2 = DiscoveredDevice.manual(from: ResolvedEndpoint(host: "127.0.0.1", port: receiver2.tcpPort, source: .quickCode))
        do {
            _ = try await t3.connect(device: manualTV2, request: req, eventHandler: { _ in })
            XCTFail("Expected TransportError.untrustedDeviceIdentity on cert change at same host")
        } catch let err as TransportError {
            guard case .untrustedDeviceIdentity(_, let expected, let actual) = err else {
                return XCTFail("Expected untrustedDeviceIdentity, got \(err)")
            }
            XCTAssertEqual(expected, fp1.lowercased())
            XCTAssertEqual(actual, fp2.lowercased())
        }
    }
}

private final class LockedFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set(_ value: Bool) { lock.withLock { flag = value } }
    func get() -> Bool { lock.withLock { flag } }
}

private final class LockedStringBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    func set(_ v: String) { lock.withLock { value = v } }
    func get() -> String? { lock.withLock { value } }
}

extension RustCoreFFIIntegrationTests {
    func testReviewLastWins() async throws {
        let receiver = try RustCoreLoopbackReceiver(
            bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
        defer { receiver.stop() }
        let a = RustCoreCastTransport()
        let b = RustCoreCastTransport()
        let tv = DiscoveredDevice(
            id: "test", roomName: "test", host: "127.0.0.1", port: receiver.tcpPort)
        let preempted = expectation(description: "First desktop notified that B took over")
        let req = CastHandshakeRequest(
            clientID: "first", clientName: "A", desiredMode: .mirror, width: 1920, height: 1080,
            fps: 60, audioEnabled: false)
        let req2 = CastHandshakeRequest(
            clientID: "second", clientName: "B", desiredMode: .mirror, width: 1920, height: 1080,
            fps: 60, audioEnabled: false)
        guard
            case .welcome = try await a.connect(
                device: tv, request: req,
                eventHandler: { event in
                    print("A event", event)
                    if case .preempted = event { preempted.fulfill() }
                })
        else { return XCTFail("A failed") }
        guard
            case .welcome = try await b.connect(
                device: tv, request: req2, eventHandler: { event in print("B event", event) })
        else { return XCTFail("B failed") }
        await fulfillment(of: [preempted], timeout: 2)
        await a.disconnect(reason: .userDisconnect)
        await b.disconnect(reason: .userDisconnect)
    }

    func testReviewFirstLocked() async throws {
        let receiver = try RustCoreLoopbackReceiver(
            bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .firstLocked)
        defer { receiver.stop() }
        let a = RustCoreCastTransport()
        let b = RustCoreCastTransport()
        let tv = DiscoveredDevice(
            id: "test", roomName: "test", host: "127.0.0.1", port: receiver.tcpPort)
        let req = CastHandshakeRequest(
            clientID: "first", clientName: "A", desiredMode: .mirror, width: 1920, height: 1080,
            fps: 60, audioEnabled: false)
        guard case .welcome = try await a.connect(device: tv, request: req, eventHandler: { _ in })
        else { return XCTFail("A failed") }
        let requestB = CastHandshakeRequest(
            clientID: "second", clientName: "B", desiredMode: .mirror, width: 1920, height: 1080,
            fps: 60, audioEnabled: false)
        let outcome = try await b.connect(device: tv, request: requestB, eventHandler: { _ in })
        print("LOCKED outcome", outcome)
        await a.disconnect(reason: .userDisconnect)
        guard case .rejected(let code, _) = outcome, code == "BUSY_LOCKED" else {
            return XCTFail("Expected busy")
        }
    }

    func testS1R4CodecNegotiationAllFourScenariosAndAVCOnlyFirstFrameLoopback() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("quickscreen-s1-r4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Scenario 1: AVC-only TV (Codec.swift exact scenario + receiver setSupportedCodecs([.h264]) + real first frame)
        do {
            let receiver = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
            defer { receiver.stop() }
            XCTAssertTrue(receiver.setSupportedCodecs([.h264]))

            let transport = RustCoreCastTransport(certStore: TrustedDeviceCertStore(storageURL: tempDir.appendingPathComponent("certs-avc.json")))
            let tv = DiscoveredDevice(
                id: "AVC",
                roomName: "AVC",
                host: "127.0.0.1",
                port: receiver.tcpPort,
                supportedCodecs: [.h264],
                maxResolution: "3840x2160@60",
                codecCapabilities: "h264:3840x2160@60"
            )
            let codecs = tv.preferredCodecs(forWidth: 3840, height: 2160)
            XCTAssertEqual(codecs, [.h264], "HELLO must only list [.h264] for AVC-only TV")

            let req = CastHandshakeRequest(
                clientID: "test-avc",
                clientName: "Mac",
                supportedCodecs: codecs,
                desiredMode: .extend,
                width: 3840,
                height: 2160,
                fps: 60,
                audioEnabled: false
            )
            let result = try await transport.connect(device: tv, request: req) { _ in }
            guard case .welcome(let welcome) = result else {
                return XCTFail("Expected welcome for AVC-only TV, got \(result)")
            }
            XCTAssertEqual(welcome.selectedCodec, .h264, "WELCOME must negotiate .h264")

            // Encode real first frame using negotiated codec and verify it is H.264 Annex-B delivered through Rust loopback
            let encodedBox = LockedFrameBox()
            let encoder = try VideoToolboxEncoder(
                width: 640,
                height: 360,
                fps: 60,
                codec: welcome.selectedCodec,
                bitrateKbps: 2000
            ) { frame in
                if !frame.isCodecConfig {
                    encodedBox.set(frame)
                }
            }
            var pb: CVPixelBuffer?
            XCTAssertEqual(
                CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb),
                kCVReturnSuccess
            )
            try encoder.encode(pixelBuffer: try XCTUnwrap(pb), ptsMs: 100)
            encoder.flush()
            encoder.invalidate()

            let firstFrame = try XCTUnwrap(encodedBox.frame)
            XCTAssertEqual(firstFrame.codec, .h264, "First encoded frame must use AVC (.h264)")
            XCTAssertTrue(firstFrame.isKeyFrame)
            await transport.sendVideoFrame(firstFrame)
            let received = try XCTUnwrap(receiver.pollVideoFrame(timeoutMs: 2000))
            XCTAssertEqual(received.data, firstFrame.annexBData)
            await transport.disconnect(reason: .userDisconnect)

            // Even if a legacy sender sends [.h265, .h264], AVC-only Rust receiver STILL selects .h264!
            let legacyTransport = RustCoreCastTransport()
            let legacyReq = CastHandshakeRequest(
                clientID: "test-legacy-sender",
                clientName: "Legacy Mac",
                supportedCodecs: [.h265, .h264],
                desiredMode: .extend,
                width: 1920,
                height: 1080,
                fps: 60,
                audioEnabled: false
            )
            let legacyResult = try await legacyTransport.connect(device: tv, request: legacyReq) { _ in }
            guard case .welcome(let legacyWelcome) = legacyResult else {
                return XCTFail("Expected welcome for legacy sender against AVC-only receiver")
            }
            XCTAssertEqual(legacyWelcome.selectedCodec, .h264)
            await legacyTransport.disconnect(reason: .userDisconnect)
        }

        // Scenario 2: HEVC-only TV
        do {
            let receiver = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
            defer { receiver.stop() }
            XCTAssertTrue(receiver.setSupportedCodecs([.h265]))

            let transport = RustCoreCastTransport()
            let tv = DiscoveredDevice(
                id: "HEVC",
                roomName: "HEVC",
                host: "127.0.0.1",
                port: receiver.tcpPort,
                supportedCodecs: [.h265],
                maxResolution: "3840x2160@60",
                codecCapabilities: "h265:3840x2160@60"
            )
            let codecs = tv.preferredCodecs(forWidth: 3840, height: 2160)
            XCTAssertEqual(codecs, [.h265])
            let req = CastHandshakeRequest(
                clientID: "test-hevc",
                clientName: "Mac",
                supportedCodecs: codecs,
                desiredMode: .extend,
                width: 3840,
                height: 2160,
                fps: 60,
                audioEnabled: false
            )
            let result = try await transport.connect(device: tv, request: req) { _ in }
            guard case .welcome(let welcome) = result else {
                return XCTFail("Expected welcome for HEVC-only TV")
            }
            XCTAssertEqual(welcome.selectedCodec, .h265)
            await transport.disconnect(reason: .userDisconnect)
        }

        // Scenario 3: Dual codec with asymmetric resolution caps (HEVC 1080p, AVC 4K)
        do {
            let receiver = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
            defer { receiver.stop() }
            XCTAssertTrue(receiver.setSupportedCodecs([.h265, .h264]))

            let tv = DiscoveredDevice(
                id: "DUAL",
                roomName: "Dual Asym",
                host: "127.0.0.1",
                port: receiver.tcpPort,
                supportedCodecs: [.h265, .h264],
                maxResolution: "3840x2160@60",
                codecCapabilities: "h265:1920x1080@60,h264:3840x2160@60"
            )

            // 4K -> prefers h264 first -> WELCOME selects h264
            let codecs4K = tv.preferredCodecs(forWidth: 3840, height: 2160)
            XCTAssertEqual(codecs4K, [.h264, .h265])
            let t4k = RustCoreCastTransport()
            let r4k = try await t4k.connect(
                device: tv,
                request: CastHandshakeRequest(clientID: "c-4k", clientName: "Mac", supportedCodecs: codecs4K, desiredMode: .extend, width: 3840, height: 2160, fps: 60, audioEnabled: false)
            ) { _ in }
            guard case .welcome(let w4k) = r4k else { return XCTFail("Expected 4K welcome") }
            XCTAssertEqual(w4k.selectedCodec, .h264)
            await t4k.disconnect(reason: .userDisconnect)

            // 1080p -> prefers h265 first -> WELCOME selects h265
            let codecs1080 = tv.preferredCodecs(forWidth: 1920, height: 1080)
            XCTAssertEqual(codecs1080, [.h265, .h264])
            let t1080 = RustCoreCastTransport()
            let r1080 = try await t1080.connect(
                device: tv,
                request: CastHandshakeRequest(clientID: "c-1080", clientName: "Mac", supportedCodecs: codecs1080, desiredMode: .extend, width: 1920, height: 1080, fps: 60, audioEnabled: false)
            ) { _ in }
            guard case .welcome(let w1080) = r1080 else { return XCTFail("Expected 1080p welcome") }
            XCTAssertEqual(w1080.selectedCodec, .h265)
            await t1080.disconnect(reason: .userDisconnect)
        }

        // Scenario 4: Legacy TV without codec_caps table
        do {
            let receiver = try RustCoreLoopbackReceiver(bindIP: "127.0.0.1", pin: nil, preemptionPolicy: .lastWins)
            defer { receiver.stop() }
            let tv = DiscoveredDevice(
                id: "LEGACY",
                roomName: "Legacy TV",
                host: "127.0.0.1",
                port: receiver.tcpPort,
                supportedCodecs: [.h265, .h264],
                maxResolution: "1920x1080@60",
                codecCapabilities: ""
            )
            let codecs = tv.preferredCodecs(forWidth: 1920, height: 1080)
            XCTAssertEqual(codecs, [.h265, .h264])
            let transport = RustCoreCastTransport()
            let result = try await transport.connect(
                device: tv,
                request: CastHandshakeRequest(clientID: "c-legacy", clientName: "Mac", supportedCodecs: codecs, desiredMode: .mirror, width: 1920, height: 1080, fps: 60, audioEnabled: false)
            ) { _ in }
            guard case .welcome(let welcome) = result else { return XCTFail("Expected legacy welcome") }
            XCTAssertEqual(welcome.selectedCodec, .h265)
            await transport.disconnect(reason: .userDisconnect)
        }
    }
}

private final class LockedFrameBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: EncodedVideoFrame?

    func set(_ frame: EncodedVideoFrame) {
        lock.withLock { stored = frame }
    }

    var frame: EncodedVideoFrame? {
        lock.withLock { stored }
    }
}
