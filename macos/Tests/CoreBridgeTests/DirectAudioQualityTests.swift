import AVFoundation
import CoreBridge
@testable import QuickScreenSystem
import QuickScreenKit
import XCTest

@MainActor final class DirectAudioQualityTests: XCTestCase {
    private final class RenderClock: @unchecked Sendable {
        private let lock = NSLock()
        private var tick: UInt64 = 0
        func advance() { lock.withLock { tick += 10_000_000 } }
        func read() -> UInt64 { lock.withLock { tick } }
    }

    func testOpusLoopbackStartsWithoutMuteAndDrainsDelayedBurstAtOriginalPitch() async throws {
        let receiver = try RustCoreLoopbackReceiver()
        defer { receiver.stop() }
        let sender = RustCoreCastTransport()
        let device = DiscoveredDevice(id: "audio", roomName: "Lab", host: "127.0.0.1", port: receiver.tcpPort)
        let request = CastHandshakeRequest(clientID: "test", clientName: "test", supportedCodecs: [.h264],
            desiredMode: .extend, width: 1920, height: 1080, fps: 60, audioEnabled: true)
        guard case .welcome = try await sender.connect(device: device, request: request, eventHandler: { _ in })
        else { return XCTFail("Expected Direct") }
        let engine = AVAudioEngine()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 480)
        let out = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        let clock = RenderClock()
        let player = DirectPlayback(audioEngine: engine, packetClock: { clock.read() })
        defer { player.stop() }
        let tone = (0..<480).flatMap { i -> [Int16] in
            let sample = Int16(13_000 * sin(Double(i) * 2 * .pi / 80))
            return [sample, -sample]
        }.withUnsafeBytes { Data($0) }
        var firstSound: Int?
        var accelerated = [Float]()
        var previous: Float = 0
        var largestStep: Float = 0
        for tick in 0..<360 {
            clock.advance()
            await sender.sendAudioPacket(.init(ptsMs: UInt32(100 + 10 * tick), payload: tone))
            // Leave 22 complete packets in the native receiver, then present
            // them together. No physical speakers or screen capture involved.
            if !(30..<52).contains(tick) {
                for _ in 0..<(tick == 52 ? 23 : 1) {
                    let frame = try XCTUnwrap(receiver.pollAudioFrame(timeoutMs: 500))
                    player.audio(frame.data, ptsMs: frame.ptsMs)
                }
            }
            XCTAssertEqual(try engine.renderOffline(480, to: out), .success)
            let audio = UnsafeBufferPointer(start: try XCTUnwrap(out.floatChannelData)[0], count: 480)
            if firstSound == nil && audio.contains(where: { abs($0) > 0.02 }) { firstSound = tick }
            // Include both transitions into and out of the device underrun.
            for sample in audio {
                if tick >= 10 { largestStep = max(largestStep, abs(sample - previous)) }
                previous = sample
            }
            if player.playbackStats.catchupRate > 1 { accelerated.append(contentsOf: audio) }
        }
        let stats = try XCTUnwrap(receiver.linkStats())
        await sender.disconnect(reason: .userDisconnect)
        XCTAssertEqual(stats.audio_sample_rate, 24000)
        XCTAssertEqual(stats.audio_codec, "opus")
        XCTAssertEqual(stats.rx_audio_wire_frames, 360)
        XCTAssertEqual(stats.rx_audio_plc, 0)
        XCTAssertEqual(player.playbackStats.underruns, 1)
        XCTAssertEqual(player.playbackStats.lastUnderrunMs, 180)
        XCTAssertLessThan(largestStep, 0.06, "600 Hz tone must not click on starvation, resumption or catch-up")
        XCTAssertEqual(try XCTUnwrap(firstSound), 4)
        XCTAssertGreaterThan(accelerated.count, 48000)
        let cycles = zip(accelerated, accelerated.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        XCTAssertEqual(Double(cycles) * 48000 / Double(max(accelerated.count, 1)), 600, accuracy: 4)
        XCTAssertEqual(player.playbackStats.audioTrimmedMs, 0)
        XCTAssertEqual(player.playbackStats.catchupRate, 1)
        XCTAssertLessThanOrEqual(player.playbackStats.bufferedMs, 65)
    }

    func testLiveQualitySwitchesReachOpusAndKeep48kHzStereoOutput() async throws {
        let receiver = try RustCoreLoopbackReceiver()
        defer { receiver.stop() }
        let sender: any CastTransporting = RustCoreCastTransport()
        let device = DiscoveredDevice(id: "synthetic", roomName: "Test", host: "127.0.0.1", port: receiver.tcpPort)
        let request = CastHandshakeRequest(clientID: "test", clientName: "test", supportedCodecs: [.h264],
            desiredMode: .mirror, width: 1280, height: 720, fps: 30, audioEnabled: true)
        guard case .welcome = try await sender.connect(device: device, request: request, eventHandler: { _ in })
        else { return XCTFail("Expected Direct") }
        let samples = (0..<480).flatMap { i -> [Int16] in
            let amplitude = Int16(6000 * sin(Double(i) * 2 * .pi / 80))
            return [amplitude, -amplitude]
        }.withUnsafeBytes { Data($0) }
        var pts: UInt32 = 100
        for quality in DirectAudioQuality.allCases {
            try await sender.sendAudioQuality(quality)
            for _ in 0..<18 {
                await sender.sendAudioPacket(EncodedAudioPacket(ptsMs: pts, payload: samples))
                pts += 10
                try await Task.sleep(for: .milliseconds(10))
            }
            let stats = try XCTUnwrap(receiver.linkStats())
            XCTAssertEqual(stats.audio_codec, "opus")
            XCTAssertEqual(stats.audio_sample_rate, quality.rawValue)
            XCTAssertEqual(stats.audio_target_kbps, UInt32(quality.targetKbps))
            XCTAssertEqual(stats.audio_decode_errors, 0)
            let packet = try XCTUnwrap(receiver.pollAudioFrame(timeoutMs: 500))
            XCTAssertEqual(packet.data.count, 480 * 2 * MemoryLayout<Int16>.size)
            XCTAssertTrue(packet.data.contains { $0 != 0 })
            while receiver.pollAudioFrame(timeoutMs: 0) != nil {}
        }
        await sender.disconnect(reason: .userDisconnect)
    }
}
