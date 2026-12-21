import CoreAudio
import AVFAudio
import XCTest
@testable import QuickScreenSystem
@testable import QuickScreenKit

private final class FakeAudioTapBackend: AudioTapBackend, @unchecked Sendable {
    private let lock = NSLock()
    var createdCalls: [(scope: AudioCaptureScope, muteBehavior: CATapMuteBehavior)] = []
    var createdMuteBehaviors: [CATapMuteBehavior] { lock.withLock { createdCalls.map(\.muteBehavior) } }
    var createdScopes: [AudioCaptureScope] { lock.withLock { createdCalls.map(\.scope) } }
    var updatedMuteBehaviors: [CATapMuteBehavior] = []
    var stopCount = 0
    var failApplicationTapAttemptsRemaining = 0
    var beforeStart: (@Sendable () -> Void)?
    private var callback: (@Sendable (EncodedAudioPacket) -> Void)?

    func startTap(
        scope: AudioCaptureScope,
        muteBehavior: CATapMuteBehavior,
        onPacket: @escaping @Sendable (EncodedAudioPacket) -> Void
    ) throws {
        beforeStart?()
        try lock.withLock {
            if case .application(let pid) = scope, failApplicationTapAttemptsRemaining > 0 {
                failApplicationTapAttemptsRemaining -= 1
                throw SystemAudioTapError.applicationAudioObjectNotRegistered(pid)
            }
            createdCalls.append((scope, muteBehavior))
            callback = onPacket
        }
    }

    func updateMuteBehavior(_ muteBehavior: CATapMuteBehavior) throws {
        lock.withLock {
            updatedMuteBehaviors.append(muteBehavior)
        }
    }

    func stopTap() {
        lock.withLock {
            stopCount += 1
            callback = nil
        }
    }

    func emitSamplePacket() {
        let cb = lock.withLock { callback }
        cb?(EncodedAudioPacket(ptsMs: 10, sampleRate: 48_000, channels: 2, payload: Data([1, 2, 3, 4])))
    }
}

private final class PacketCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var packets: [EncodedAudioPacket] = []

    func append(_ p: EncodedAudioPacket) {
        lock.withLock { packets.append(p) }
    }

    var count: Int {
        lock.withLock { packets.count }
    }
}

final class SystemAudioTapEngineTests: XCTestCase {
    func testStopDuringSynchronousTapCreationCannotLeaveLocalAudioMuted() async throws {
        let backend = FakeAudioTapBackend()
        let engine = SystemAudioTapEngine(backend: backend)
        let entered = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        backend.beforeStart = {
            entered.continuation.yield()
            _ = release.wait(timeout: .now() + 2)
        }
        let start = Task.detached {
            try await engine.startCapture(scope: .systemGlobal, muteLocalOutput: true) { _ in }
        }
        var events = entered.stream.makeAsyncIterator()
        _ = await events.next()
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(40)) { release.signal() }
        engine.stopCapture()
        try await start.value
        XCTAssertFalse(engine.isPrimaryTapActive)
        XCTAssertEqual(backend.stopCount, 1)
    }

    func testPlanar44100BecomesInterleaved48000Stereo() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 441))
        buffer.frameLength = 441
        let samples = try XCTUnwrap(buffer.floatChannelData)
        for i in 0..<441 {
            samples[0][i] = 0.5
            samples[1][i] = -0.5
        }
        let converter = try XCTUnwrap(TapPCMConverter(format: format))
        var result = Data()
        for _ in 0..<10 { result.append(try XCTUnwrap(converter.convert(buffer.audioBufferList))) }
        XCTAssertEqual(Double(result.count / 4), 4800, accuracy: 64)
        result.withUnsafeBytes { raw in
            let pcm = raw.bindMemory(to: Int16.self)
            guard pcm.count > 201 else { return XCTFail("Empty audio") }
            XCTAssertGreaterThan(pcm[200], 15000)
            XCTAssertLessThan(pcm[201], -15000)
        }
    }

    func testTapDescriptionConfiguresMutedAndUnmutedBehaviors() throws {
        if #available(macOS 14.2, *) {
            let mutedDesc = SystemAudioTapEngine.makeTapDescription(excludingProcessObjects: [], muteLocalOutput: true)
            XCTAssertEqual(mutedDesc.muteBehavior, .muted)

            let unmutedDesc = SystemAudioTapEngine.makeTapDescription(excludingProcessObjects: [], muteLocalOutput: false)
            XCTAssertEqual(unmutedDesc.muteBehavior, .unmuted)
        } else {
            throw XCTSkip("Requires macOS 14.2+")
        }
    }

    func testLifecycleMutesUpdatesDualAudioAndGuaranteesTeardownOnStopAndDeinit() async throws {
        let backend = FakeAudioTapBackend()
        let collector = PacketCollector()

        do {
            let engine = SystemAudioTapEngine(backend: backend)
            try await engine.startCapture(scope: .systemGlobal, muteLocalOutput: true) { packet in
                collector.append(packet)
            }
            XCTAssertEqual(backend.createdScopes, [.systemGlobal])
            XCTAssertEqual(backend.createdMuteBehaviors, [.muted])

            backend.emitSamplePacket()
            XCTAssertEqual(collector.count, 1)

            try engine.updateMuteLocalOutput(false)
            XCTAssertEqual(backend.updatedMuteBehaviors, [.unmuted])

            // Let `engine` go out of scope without calling stopCapture() -> deinit must tear down!
        }

        XCTAssertEqual(backend.stopCount, 1, "deinit must guarantee tap teardown to unmute local speakers")
    }

    func testFloat32ToInt16PCMConversionClampsProperly() {
        let input: [Float] = [0.0, 0.5, -0.5, 1.0, -1.0, 1.5, -2.0]
        let pcmData = SystemAudioTapEngine.convertFloat32ToInt16PCM(samples: input)
        XCTAssertEqual(pcmData.count, input.count * 2)

        let samples: [Int16] = pcmData.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Int16.self))
        }
        XCTAssertEqual(samples[0], 0)
        XCTAssertEqual(samples[1], 16383)
        XCTAssertEqual(samples[2], -16383)
        XCTAssertEqual(samples[3], 32767)
        XCTAssertEqual(samples[4], -32767)
        XCTAssertEqual(samples[5], 32767)
        XCTAssertEqual(samples[6], -32767)
    }

    func testApplicationTapDescriptionConfiguresPrivateProcessMixdownAndMuteBehavior() throws {
        if #available(macOS 14.2, *) {
            let mutedDesc = SystemAudioTapEngine.makeApplicationTapDescription(
                processObjects: [AudioObjectID(42)],
                muteLocalOutput: true
            )
            XCTAssertTrue(mutedDesc.isPrivate)
            XCTAssertEqual(mutedDesc.muteBehavior, .muted)

            let unmutedDesc = SystemAudioTapEngine.makeApplicationTapDescription(
                processObjects: [AudioObjectID(42)],
                muteLocalOutput: false
            )
            XCTAssertTrue(unmutedDesc.isPrivate)
            XCTAssertEqual(unmutedDesc.muteBehavior, .unmuted)
        } else {
            throw XCTSkip("Requires macOS 14.2+")
        }
    }

    func testApplicationScopeRetriesUntilProcessRegistersAudioObjectAndPromotesAutomatically() async throws {
        let backend = FakeAudioTapBackend()
        backend.failApplicationTapAttemptsRemaining = 2
        let collector = PacketCollector()

        let engine = SystemAudioTapEngine(backend: backend, retryInterval: .milliseconds(20))
        try await engine.startCapture(scope: .application(pid: 7788), muteLocalOutput: true) { packet in
            collector.append(packet)
        }

        // Before the app registers a CoreAudio process object, primary tap is NOT active (allows SCStream app-scoped fallback)
        XCTAssertFalse(engine.isPrimaryTapActive)
        XCTAssertTrue(backend.createdScopes.isEmpty, "Must never fall back to .systemGlobal")

        // User toggles dual audio while retry watcher is waiting -> promoted tap must honor latest mute state
        try engine.updateMuteLocalOutput(false)

        // Wait for retry watcher to succeed on attempt 3
        try await Task.sleep(for: .milliseconds(120))

        XCTAssertTrue(engine.isPrimaryTapActive)
        XCTAssertEqual(backend.createdScopes, [.application(pid: 7788)])
        XCTAssertEqual(backend.createdMuteBehaviors, [.unmuted])

        backend.emitSamplePacket()
        XCTAssertEqual(collector.count, 1)

        engine.stopCapture()
        XCTAssertFalse(engine.isPrimaryTapActive)
        XCTAssertEqual(backend.stopCount, 1)
    }
}
