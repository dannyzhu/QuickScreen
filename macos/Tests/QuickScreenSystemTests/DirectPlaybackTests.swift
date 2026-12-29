import AVFoundation
import CoreVideo
import Foundation
import QuickScreenKit
@testable import QuickScreenSystem
import XCTest

@MainActor
final class DirectPlaybackTests: XCTestCase {
    private final class Encoded: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = [EncodedVideoFrame]()
        func add(_ frame: EncodedVideoFrame) { lock.withLock { stored.append(frame) } }
        var frames: [EncodedVideoFrame] { lock.withLock { stored } }
    }

    private func synthetic(_ codec: VideoCodec, width: Int = 320, height: Int = 240) throws -> [EncodedVideoFrame] {
        let output = Encoded()
        let encoder = try VideoToolboxEncoder(width: width, height: height, fps: 30, codec: codec) { output.add($0) }
        defer { encoder.invalidate() }
        var pixel: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &pixel), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(buffer, [])
        for i in 0...1 {
            memset(CVPixelBufferGetBaseAddressOfPlane(buffer, i)!, i == 0 ? 180 : 128,
                   CVPixelBufferGetBytesPerRowOfPlane(buffer, i) * CVPixelBufferGetHeightOfPlane(buffer, i))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        try encoder.encode(pixelBuffer: buffer, ptsMs: 100)
        encoder.flush()
        return output.frames
    }

    private func deliver(_ frames: [EncodedVideoFrame], to player: DirectPlayback) {
        for frame in frames {
            player.video(frame.annexBData, codec: frame.codec, key: frame.isKeyFrame,
                         config: frame.isCodecConfig, ptsMs: frame.ptsMs)
        }
    }

    func testSeparateAVCConfigAndKeyframeDecodeToOriginalPicture() async throws {
        let player = DirectPlayback()
        defer { player.stop() }
        var result: CVPixelBuffer?
        player.onFrame = { result = $0 }
        deliver(try synthetic(.h264), to: player)
        for _ in 0..<100 where result == nil { try await Task.sleep(for: .milliseconds(20)) }
        let pixel = try XCTUnwrap(result)
        XCTAssertEqual(CVPixelBufferGetWidth(pixel), 320)
        XCTAssertEqual(CVPixelBufferGetHeight(pixel), 240)
        CVPixelBufferLockBaseAddress(pixel, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixel, 0))
        XCTAssertEqual(Int(luma.load(as: UInt8.self)), 180, accuracy: 5)
    }

    func testInBandHEVCParametersAndDynamicResolution() async throws {
        let player = DirectPlayback()
        defer { player.stop() }
        var widths = [Int]()
        player.onFrame = { widths.append(CVPixelBufferGetWidth($0)) }
        for (i, width) in [640, 320].enumerated() {
            let frames = try synthetic(.h265, width: width)
            let accessUnit = frames.reduce(into: Data()) { $0.append($1.annexBData) }
            player.video(accessUnit, codec: .h265, key: true, config: false, ptsMs: UInt32(100 + 34 * i))
            for _ in 0..<100 where widths.count <= i { try await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertEqual(widths, [640, 320])
    }

    func testMirrorSpacesBurstAcrossTimestampWrapAndCancelsTailOnStop() async throws {
        let player = DirectPlayback()
        defer { player.stop() }
        let frame = try synthetic(.h264).reduce(into: Data()) { $0.append($1.annexBData) }
        var shown = [ContinuousClock.Instant]()
        player.onFrame = { _ in shown.append(.now) }
        func send(_ pts: UInt32) {
            player.mirrorVideo(frame, codec: .h264, key: true, ptsMs: pts)
        }
        send(UInt32.max - 20)
        for _ in 0..<100 where shown.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let first = try XCTUnwrap(shown.first)
        send(12)
        send(45)
        for _ in 0..<100 where shown.count < 3 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(shown.count, 3)
        XCTAssertGreaterThanOrEqual(first.duration(to: try XCTUnwrap(shown.last)), .milliseconds(45))
        send(78)
        try await Task.sleep(for: .milliseconds(4))
        player.stop()
        try await Task.sleep(for: .milliseconds(65))
        XCTAssertEqual(shown.count, 3)
    }

    func testMirrorDeliversSixFrameBurstWithoutStarvingNextUpdate() async throws {
        let player = DirectPlayback()
        defer { player.stop() }
        let frame = try synthetic(.h264).reduce(into: Data()) { $0.append($1.annexBData) }
        var shown = [ContinuousClock.Instant]()
        var drops = 0
        player.onFrame = { _ in shown.append(.now) }
        player.onDropped = { _ in drops += 1 }
        for i in 0..<6 {
            player.mirrorVideo(frame, codec: .h264, key: true, ptsMs: UInt32(i * 33))
        }
        try await Task.sleep(for: .milliseconds(210))
        XCTAssertEqual(shown.count, 6)
        XCTAssertEqual(drops, 0)
        for (a, b) in zip(shown, shown.dropFirst()) {
            XCTAssertGreaterThanOrEqual(a.duration(to: b), .milliseconds(10))
        }
        let last = ContinuousClock.now
        player.mirrorVideo(frame, codec: .h264, key: true, ptsMs: 1500)
        for _ in 0..<80 where shown.count < 7 { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(shown.count, 7)
        XCTAssertLessThan(last.duration(to: try XCTUnwrap(shown.last)), .milliseconds(50))
    }

    func testMissingConfigRequestsSingleRecoveryFrameAndResumes() async throws {
        let player = DirectPlayback()
        defer { player.stop() }
        let input = try synthetic(.h264)
        var requests = 0
        var decoded = 0
        player.onNeedsKeyFrame = { requests += 1 }
        player.onFrame = { _ in decoded += 1 }
        for _ in 0..<3 { deliver(input.filter { !$0.isCodecConfig }, to: player) }
        for _ in 0..<20 where requests == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(requests, 1)
        deliver(input, to: player)
        for _ in 0..<100 where decoded == 0 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(decoded, 1)
        XCTAssertEqual(requests, 1)
    }

    func testDecoderPressureRequestsRecoveryAndStopDiscardsStalePictures() async throws {
        let player = DirectPlayback()
        defer { player.stop() }
        var requests = 0
        var widths = [Int]()
        player.onNeedsKeyFrame = { requests += 1 }
        player.onFrame = { widths.append(CVPixelBufferGetWidth($0)) }
        let burst = try synthetic(.h264)
        for _ in 0..<50 { deliver(burst, to: player) }
        XCTAssertEqual(requests, 1)
        player.stop()
        deliver(try synthetic(.h264, width: 640), to: player)
        for _ in 0..<100 where widths.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(widths, [640])
    }

    private func offlineAudio() throws -> (AVAudioEngine, AVAudioPCMBuffer) {
        let engine = AVAudioEngine()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        return (engine, try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)))
    }

    func testDirectStereoPCMReachesOfflineOutputAndStops() throws {
        let (engine, output) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        // Signed LE 16-bit left=0.5, right=-0.25
        let stereo = Data(Array(repeating: [UInt8(0), 64, 0, 224], count: 1024).flatMap { $0 })
        player.audio(stereo, ptsMs: 80)
        XCTAssertTrue(engine.isRunning)
        XCTAssertEqual(try engine.renderOffline(1920, to: output), .success)
        let channels = try XCTUnwrap(output.floatChannelData)
        XCTAssertEqual(channels[0][400], 0, accuracy: 0.001)
        XCTAssertEqual(try engine.renderOffline(512, to: output), .success)
        XCTAssertEqual(channels[0][400], 0.5, accuracy: 0.001)
        XCTAssertEqual(channels[1][400], -0.25, accuracy: 0.001)
        player.stop()
        XCTAssertFalse(engine.isRunning)
    }

    func testPlaybackCountersDistinguishPrimingRealSamplesAndOneUnderrun() throws {
        let (engine, output) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        let packet = Data(repeating: 32, count: 1_920)
        XCTAssertEqual(player.playbackStats.state, "空闲")
        player.audio(packet, ptsMs: 90)
        XCTAssertEqual(player.playbackStats.bufferedMs, 50)
        XCTAssertEqual(player.playbackStats.state, "缓冲中")
        XCTAssertEqual(player.playbackStats.outputLatencyMs, 0)
        XCTAssertEqual(try engine.renderOffline(1_920, to: output), .success)
        XCTAssertEqual(player.playbackStats.bufferedMs, 10)
        XCTAssertEqual(player.playbackStats.renderedMs, 0)
        XCTAssertEqual(try engine.renderOffline(240, to: output), .success)
        XCTAssertEqual(player.playbackStats.state, "播放中")
        XCTAssertEqual(player.playbackStats.renderedMs, 5)
        for _ in 0..<3 { XCTAssertEqual(try engine.renderOffline(480, to: output), .success) }
        XCTAssertEqual(player.playbackStats.underruns, 1)
        XCTAssertEqual(player.playbackStats.renderedMs, 10)
        XCTAssertEqual(player.playbackStats.state, "欠载")
        player.audio(packet, ptsMs: 120)
        XCTAssertEqual(player.playbackStats.bufferedMs, 50)
        player.muted = true
        XCTAssertEqual(player.playbackStats.state, "静音")
        XCTAssertEqual(player.playbackStats.bufferedMs, 0)
        player.stop()
        XCTAssertEqual(player.playbackStats.renderedMs, 0)
    }

    func testRouteChangeRebuildsGraphWithoutMuteAndCannotReviveAnOldSession() throws {
        let (engine, output) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        let feed = player.directAudioSink()
        feed(Data(repeating: 8, count: 1_920), 0)
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        feed(Data(repeating: 32, count: 1_920), 10)
        XCTAssertEqual(player.playbackStats.restarts, 1)
        XCTAssertEqual(try engine.renderOffline(2_400, to: output), .success)
        XCTAssertEqual(try XCTUnwrap(output.floatChannelData)[0][2_000], 0.25098, accuracy: 0.001)
        engine.stop()
        feed(Data(repeating: 16, count: 1_920), 20)
        XCTAssertEqual(player.playbackStats.restarts, 2)
        XCTAssertTrue(engine.isRunning)
        player.stop()
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine)
        feed(Data(repeating: 24, count: 1_920), 30)
        XCTAssertFalse(engine.isRunning)
        XCTAssertEqual(player.playbackStats.state, "空闲")
    }

    private final class PacketClock: @unchecked Sendable {
        private let lock = NSLock()
        private var now: UInt64 = 0
        func advance(ms: UInt64) { lock.withLock { now += ms * 1_000_000 } }
        func read() -> UInt64 { lock.withLock { now } }
    }

    func testDelayedPacketsDoNotClickAcrossDeviceQuanta() throws {
        let (engine, output) = try offlineAudio()
        let clock = PacketClock()
        let player = DirectPlayback(audioEngine: engine, packetClock: { clock.read() })
        defer { player.stop() }
        let planes = try XCTUnwrap(output.floatChannelData)
        // Unlike a 600 Hz tone, neither channel crosses zero at packet boundaries.
        let tones: [[Int16]] = [177.0, 293.0].map { hz in
            let step = 2 * Double.pi * hz / 48_000
            return (0..<48_000).map { Int16(16_000 * sin(Double($0) * step)) }
        }
        var sent = 0
        var peak = [Float](repeating: 0, count: 2)
        var previous = peak
        var worst = [Int](repeating: 0, count: 2)
        for tick in 0..<320 {
            clock.advance(ms: 10)
            if !(37..<47).contains(tick) {
                while sent <= tick {
                    let start = (sent % 100) * 480
                    let wave = (start..<(start + 480)).flatMap { [tones[0][$0], tones[1][$0]] }
                    player.audio(wave.withUnsafeBytes { Data($0) }, ptsMs: UInt32(sent * 10))
                    sent += 1
                }
            }
            for frames: AVAudioFrameCount in [128, 128, 128, 96] {
                XCTAssertEqual(try engine.renderOffline(frames, to: output), .success)
                for ch in 0..<2 {
                    for i in 0..<Int(frames) {
                        let jump = abs(planes[ch][i] - previous[ch])
                        if jump > peak[ch] { peak[ch] = jump; worst[ch] = tick }
                        previous[ch] = planes[ch][i]
                    }
                }
            }
        }
        // The largest natural single-sample step is 0.019. Allow for fades.
        for ch in 0..<2 {
            XCTAssertLessThan(peak[ch], 0.035, "channel \(ch), tick \(worst[ch])")
        }
        XCTAssertGreaterThan(player.playbackStats.renderedMs, 2900)
        XCTAssertEqual(player.playbackStats.audioTrimmedMs, 0)
    }

    func testShortDeviceStarvationBridgesOnePacketWithoutNewPreroll() throws {
        let (engine, output) = try offlineAudio()
        let clock = PacketClock()
        let player = DirectPlayback(audioEngine: engine, packetClock: { clock.read() })
        defer { player.stop() }
        let tone = (0..<480).flatMap { i -> [Int16] in
            let value = Int16(14_000 * sin(Double(i) * 2 * .pi / 80))
            return [value, -value]
        }.withUnsafeBytes { Data($0) }
        let planes = try XCTUnwrap(output.floatChannelData)
        var sent = 0
        var minimumPeak: Float = 1
        for tick in 0..<80 {
            clock.advance(ms: 10)
            if !(30..<35).contains(tick) {
                while sent <= tick {
                    player.audio(tone, ptsMs: UInt32(sent * 10))
                    sent += 1
                }
            }
            for n: AVAudioFrameCount in [128, 128, 128, 96] {
                XCTAssertEqual(try engine.renderOffline(n, to: output), .success)
                if tick < 4 { continue }
                var peak: Float = 0
                for i in 0..<Int(n) { peak = max(peak, abs(planes[0][i])) }
                minimumPeak = min(peak, minimumPeak)
                XCTAssertEqual(planes[0][43], -planes[1][43], accuracy: 0.0001)
            }
        }
        XCTAssertGreaterThan(minimumPeak, 0.2)
        XCTAssertEqual(player.playbackStats.lastUnderrunMs, 10)
        XCTAssertEqual(player.playbackStats.discontinuityJoins, 0)
        XCTAssertEqual(player.playbackStats.underruns, 1)
        XCTAssertEqual(player.playbackStats.restarts, 0)
        XCTAssertEqual(player.playbackStats.audioTrimmedMs, 0)
        XCTAssertLessThanOrEqual(player.playbackStats.bufferedMs, 60)
    }

    func testTimestampGapInBufferedPCMDoesNotCreateAStepOrWaitForVideo() throws {
        let (engine, output) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        // One 10 ms source packet is absent, but the device still has plenty
        // of PCM. The phase jump occurs at a packet boundary, not a HAL pull.
        let left = try XCTUnwrap(output.floatChannelData)[0]
        var previous: Float = 0
        var peak: Float = 0
        for tick in 0..<18 {
            let packet = tick >= 8 ? tick + 1 : tick
            let start = packet * 480
            let wave = (start..<(start + 480)).flatMap { i -> [Int16] in
                let sample = Int16(16_000 * sin(Double(i) * 2 * .pi * 137 / 48_000))
                return [sample, -sample]
            }
            player.audio(wave.withUnsafeBytes { Data($0) }, ptsMs: UInt32(packet * 10))
            XCTAssertEqual(try engine.renderOffline(480, to: output), .success)
            for i in 0..<480 {
                peak = max(peak, abs(left[i] - previous))
                previous = left[i]
            }
        }
        XCTAssertLessThan(peak, 0.035)
        XCTAssertEqual(player.playbackStats.underruns, 0)
        XCTAssertEqual(player.playbackStats.renderedMs, 140)
        XCTAssertEqual(player.playbackStats.discontinuityJoins, 1)
        XCTAssertEqual(player.playbackStats.lastUnderrunMs, 0)
    }

    func testStarvationAfterSilenceDoesNotRepeatAnEarlierTransient() throws {
        let (engine, output) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        for tick in 0..<12 {
            // A short burst ends before the final silent samples. A pair of
            // matching silent windows is not a periodic waveform.
            var pcm = [Int16](repeating: 0, count: 960)
            if tick < 8 {
                if tick == 7 { for i in 120..<280 { pcm[i] = 12_000 } }
                player.audio(pcm.withUnsafeBytes { Data($0) }, ptsMs: UInt32(tick * 10))
            }
            XCTAssertEqual(try engine.renderOffline(480, to: output), .success)
        }
        XCTAssertEqual(try engine.renderOffline(480, to: output), .success)
        let samples = UnsafeBufferPointer(start: try XCTUnwrap(output.floatChannelData)[0], count: 480)
        XCTAssertEqual(samples.map(abs).max(), 0)
    }

    func testDelayedBurstRaisesJitterReserveAndCatchesUpAtOriginalPitch() throws {
        let (engine, output) = try offlineAudio()
        let clock = PacketClock()
        let player = DirectPlayback(audioEngine: engine, packetClock: { clock.read() })
        defer { player.stop() }
        let planes = try XCTUnwrap(output.floatChannelData)
        var sent = 0
        func send() {
            let start = sent * 480
            let wave = (start..<(start + 480)).flatMap { index -> [Int16] in
                let sample = Int16(16_000 * sin(Double(index) * 2 * .pi * 437 / 48_000))
                return [sample, -sample]
            }
            player.audio(wave.withUnsafeBytes { Data($0) }, ptsMs: (UInt32.max - 130) &+ UInt32(sent * 10))
            sent += 1
        }
        var spedUp = [Float]()
        var peakRate = 1.0
        for tick in 0..<350 {
            clock.advance(ms: 10)
            if tick < 10 || tick >= 32 {
                while sent <= tick { send() }
            }
            XCTAssertEqual(try engine.renderOffline(480, to: output), .success)
            let stats = player.playbackStats
            if tick == 9 { XCTAssertEqual(stats.targetBufferMs, 40) }
            if tick == 32 {
                XCTAssertGreaterThan(stats.jitterMs, 4)
                XCTAssertGreaterThan(stats.targetBufferMs, 40)
                XCTAssertLessThanOrEqual(stats.targetBufferMs, 90)
            }
            peakRate = max(peakRate, stats.catchupRate)
            if stats.catchupRate > 1 {
                spedUp.append(contentsOf: UnsafeBufferPointer(start: planes[0], count: 480))
                XCTAssertEqual(planes[0][250], -planes[1][250], accuracy: 0.0002)
            }
        }
        XCTAssertGreaterThan(peakRate, 1.05)
        XCTAssertLessThanOrEqual(peakRate, 1.2)
        XCTAssertGreaterThan(spedUp.count, 48_000)
        let cycles = zip(spedUp, spedUp.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        XCTAssertEqual(Double(cycles) * 48_000 / Double(max(1, spedUp.count)), 437, accuracy: 3)
        let final = player.playbackStats
        XCTAssertGreaterThan(final.catchupMs, 1_000)
        XCTAssertEqual(final.catchupRate, 1)
        XCTAssertEqual(final.audioTrimmedMs, 0)
        XCTAssertLessThan(final.jitterMs, 1)
        XCTAssertEqual(final.targetBufferMs, 40)
        XCTAssertLessThanOrEqual(final.bufferedMs, 65)
        XCTAssertEqual(final.underruns, 1)
        XCTAssertEqual(final.restarts, 0)
    }

    func testJustInTimePacketAtEmptyBoundaryDoesNotInsertNewSilence() throws {
        let (engine, output) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        let packet = Data(repeating: 22, count: 1_920)
        player.audio(packet, ptsMs: 1_000)
        XCTAssertEqual(try engine.renderOffline(2_400, to: output), .success)
        player.audio(packet, ptsMs: 1_010)
        XCTAssertEqual(try engine.renderOffline(64, to: output), .success)
        XCTAssertGreaterThan(try XCTUnwrap(output.floatChannelData)[0][2], 0.1)
        XCTAssertEqual(player.playbackStats.underruns, 0)
    }

    func testSlightlyFasterOutputDeviceRebuildsReserveWithoutSilenceOrRestart() throws {
        let (engine, output) = try offlineAudio()
        let clock = PacketClock()
        let player = DirectPlayback(audioEngine: engine, packetClock: { clock.read() })
        defer { player.stop() }
        let packet = Data(repeating: 16, count: 1_920)
        let left = try XCTUnwrap(output.floatChannelData)[0]
        var silence = 0
        for n in 0..<3_600 {
            clock.advance(ms: 10)
            player.audio(packet, ptsMs: UInt32(n * 10))
            // Simulate a small hardware quantum and a 0.21% faster device.
            for frames: AVAudioFrameCount in [128, 128, 128, 97] {
                XCTAssertEqual(try engine.renderOffline(frames, to: output), .success)
                if n >= 4 && left[Int(frames - 1)] < 0.01 { silence += 1 }
            }
        }
        let stats = player.playbackStats
        XCTAssertEqual(silence, 0)
        XCTAssertEqual(stats.restarts, 0)
        XCTAssertEqual(stats.underruns, 0)
        XCTAssertEqual(stats.audioTrimmedMs, 0)
        XCTAssertGreaterThanOrEqual(stats.bufferedMs, 15)
        XCTAssertLessThanOrEqual(stats.bufferedMs, 60)
    }

    func testRepeatedUnderrunsIncreaseReserveButSteadyPlaybackAndBacklogStayBounded() throws {
        let (engine, output) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        let packet = Data(repeating: 16, count: 1_920)
        for n in 0..<8 {
            player.audio(packet, ptsMs: UInt32(n * 90))
            let buffered = player.playbackStats.bufferedMs
            if n > 1 { XCTAssertGreaterThan(buffered, 50) }
            XCTAssertLessThanOrEqual(buffered, 80)
            XCTAssertEqual(try engine.renderOffline(4_096, to: output), .success)
        }
        for n in 0..<3_600 {
            player.audio(packet, ptsMs: UInt32(720 + n * 10))
            XCTAssertEqual(try engine.renderOffline(479, to: output), .success)
        }
        XCTAssertGreaterThan(player.playbackStats.catchupMs, 0)
        XCTAssertEqual(player.playbackStats.audioTrimmedMs, 0)
        XCTAssertLessThanOrEqual(player.playbackStats.bufferedMs, 120)
        XCTAssertEqual(player.playbackStats.underruns, 8)
        XCTAssertEqual(player.playbackStats.restarts, 0)
    }

    func testVideoTracksRenderedAudioWithoutGoingBackwardsOrStarvingAtQueueLimit() async throws {
        let (engine, _) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        let unit = try synthetic(.h264).reduce(into: Data()) { $0.append($1.annexBData) }
        var decoded = 0, presented = 0
        var dropped = [UInt32]()
        player.onDecoded = { _, _, _ in decoded += 1 }
        player.onFrame = { _ in presented += 1 }
        player.onDropped = { dropped.append($0) }
        player.audio(Data(count: 19_200), ptsMs: 1_000)
        for pts: UInt32 in [1_040, 1_055, 1_070, 1_045, 1_085, 1_100, 1_115, 1_130, 1_145] {
            let count = decoded + 1
            player.video(unit, codec: .h264, key: true, config: false, ptsMs: pts)
            for _ in 0..<50 where decoded < count { try await Task.sleep(for: .milliseconds(1)) }
        }
        XCTAssertLessThanOrEqual(player.playbackStats.waitingFrames, 6)
        XCTAssertTrue(dropped.contains(1_045))
        XCTAssertFalse(dropped.contains(1_040))
        for _ in 0..<100 where presented + dropped.count < 9 { try await Task.sleep(for: .milliseconds(4)) }
        XCTAssertEqual(presented + dropped.count, 9)
        XCTAssertFalse(dropped.contains(1_145))
        XCTAssertEqual(player.playbackStats.videoCatchupDrops, dropped.count)
        XCTAssertNotNil(player.playbackStats.avSkewMs)
        XCTAssertEqual(player.playbackStats.waitingFrames, 0)
        player.stop()
        XCTAssertNil(player.playbackStats.avSkewMs)
    }

    func testVideoSkewCannotDelayTheFirstAudioSample() async throws {
        let (engine, output) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        var visible = false
        player.onFrame = { _ in visible = true }
        deliver(try synthetic(.h264), to: player)
        for _ in 0..<100 where !visible { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(visible)
        player.audio(Data(repeating: 24, count: 1920), ptsMs: 240)
        XCTAssertEqual(try engine.renderOffline(2400, to: output), .success)
        let left = try XCTUnwrap(output.floatChannelData)[0]
        XCTAssertEqual(left[1919], 0, accuracy: 0.001)
        XCTAssertGreaterThan(left[1920], 0.01)
    }

    func testDedicatedAudioSinkSurvivesUIStallButIsInvalidatedOnStopAndDisable() throws {
        let (engine, output) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        let sink = player.directAudioSink()
        let submitted = DispatchSemaphore(value: 0)
        let data = Data(repeating: 24, count: 1920)
        DispatchQueue.global(qos: .userInitiated).async {
            sink(data, 0)
            submitted.signal()
        }
        // A native window transition may occupy MainActor for an entire buffer.
        XCTAssertEqual(submitted.wait(timeout: .now() + 1), .success)
        XCTAssertTrue(engine.isRunning)
        XCTAssertEqual(try engine.renderOffline(2400, to: output), .success)
        XCTAssertGreaterThan(try XCTUnwrap(output.floatChannelData)[0][2000], 0.01)
        player.muted = true
        sink(data, 10)
        XCTAssertFalse(engine.isRunning)
        player.muted = false
        sink(data, 20)
        XCTAssertTrue(engine.isRunning)
        player.disableDirectAudio()
        sink(data, 30)
        XCTAssertFalse(engine.isRunning)
        let resumed = player.directAudioSink()
        resumed(data, 40)
        XCTAssertTrue(engine.isRunning)
        player.stop()
        resumed(data, 50)
        XCTAssertFalse(engine.isRunning)
    }

    func testEarlyVideoFollowsAudioAcrossTimestampWrapAndPendingPictureCannotSurviveStop() async throws {
        let (engine, _) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        let unit = try synthetic(.h264).reduce(into: Data()) { $0.append($1.annexBData) }
        var frames = 0
        var decoded = 0
        player.onDecoded = { _, _, _ in decoded += 1 }
        player.onFrame = { _ in frames += 1 }
        let audioPTS = UInt32.max - 25
        let start = ContinuousClock.now
        player.audio(Data(count: 19_200), ptsMs: audioPTS)
        player.video(unit, codec: .h264, key: true, config: false, ptsMs: audioPTS &+ 70)
        for _ in 0..<100 where frames == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(frames, 1)
        XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(85))
        player.video(unit, codec: .h264, key: true, config: false, ptsMs: audioPTS &+ 240)
        for _ in 0..<50 where decoded < 2 { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(decoded, 2)
        player.stop()
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(frames, 1)
    }

    func testLateVideoBurstSkipsSupersededPicturesButShowsStaticTail() async throws {
        let (engine, _) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        let unit = try synthetic(.h264).reduce(into: Data()) { $0.append($1.annexBData) }
        var frames = 0, decoded = 0
        var drops = [UInt32]()
        player.onDecoded = { _, _, _ in decoded += 1 }
        player.onFrame = { _ in frames += 1 }
        player.onDropped = { drops.append($0) }
        player.audio(Data(count: 9600), ptsMs: 450)
        for pts: UInt32 in [100, 120, 140, 160] {
            player.video(unit, codec: .h264, key: true, config: false, ptsMs: pts)
        }
        for _ in 0..<100 where frames + drops.count < 4 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(decoded, 4)
        XCTAssertEqual(frames + drops.count, 4)
        XCTAssertGreaterThan(frames, 0)
        XCTAssertFalse(drops.isEmpty)
        XCTAssertFalse(drops.contains(160))
    }

    func testSlowDeviceStartDoesNotConsumeTheAudioPrerollOnTheVideoClock() async throws {
        let (engine, output) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        let unit = try synthetic(.h264).reduce(into: Data()) { $0.append($1.annexBData) }
        var displayed: ContinuousClock.Instant?
        player.onFrame = { _ in displayed = .now }
        player.audio(Data(count: 19_200), ptsMs: 1_000)
        // No output callback during graph startup, followed by just 5 ms
        // of the 40 ms reserve. The picture is still 85 ms ahead of audio.
        try await Task.sleep(for: .milliseconds(100))
        let start = ContinuousClock.now
        XCTAssertEqual(try engine.renderOffline(240, to: output), .success)
        player.video(unit, codec: .h264, key: true, config: false, ptsMs: 1_050)
        for _ in 0..<100 where displayed == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertGreaterThanOrEqual(start.duration(to: try XCTUnwrap(displayed)), .milliseconds(70))
    }

    func testRenderedSampleTimeOverridesPacketArrivalAndMuteReleasesHeldPictureOnce() async throws {
        let (engine, samples) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        let unit = try synthetic(.h264).reduce(into: Data()) { $0.append($1.annexBData) }
        var decoded = 0, shown = 0
        player.onDecoded = { _, _, _ in decoded += 1 }
        player.onFrame = { _ in shown += 1 }
        player.audio(Data(count: 19_200), ptsMs: 1_000)
        // Advance the offline device by >140ms without advancing wall time.
        for _ in 0..<2 { XCTAssertEqual(try engine.renderOffline(4096, to: samples), .success) }
        try await Task.sleep(for: .milliseconds(8))
        player.video(unit, codec: .h264, key: true, config: false, ptsMs: 1_090)
        for _ in 0..<80 where decoded == 0 { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(decoded, 1)
        XCTAssertEqual(shown, 1)
        player.video(unit, codec: .h264, key: true, config: false, ptsMs: 1_320)
        for _ in 0..<80 where decoded == 1 { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(decoded, 2)
        XCTAssertEqual(shown, 1)
        player.muted = true
        XCTAssertEqual(shown, 2)
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertEqual(shown, 2)
    }

    func testAirPlaySampleRateVolumeAndMutedPackets() throws {
        let (engine, output) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        let stereo = Data(Array(repeating: [UInt8(0), 64, 0, 64], count: 2048).flatMap { $0 })
        player.muted = true
        player.pcm(stereo, sampleRate: 44_100, channels: 2)
        XCTAssertFalse(engine.isRunning)
        player.muted = false
        player.volume = 0.5
        player.pcm(stereo, sampleRate: 44_100, channels: 2)
        XCTAssertEqual(try engine.renderOffline(1024, to: output), .success)
        let channels = try XCTUnwrap(output.floatChannelData)
        XCTAssertEqual(channels[0][850], 0.25, accuracy: 0.02)
        player.muted = true
        XCTAssertFalse(engine.isRunning)
        player.muted = false
        player.volume = 1
        player.audio(Data(count: 4096), ptsMs: 5)
        XCTAssertEqual(try engine.renderOffline(512, to: output), .success)
        XCTAssertEqual(channels[0][400], 0, accuracy: 0.001)
    }

    func testDirectToneStaysContinuousAcrossVideoSkewAndNetworkBursts() async throws {
        // A still desktop can go hundreds of ms without another video frame.
        // Also cover audio trailing the video and unrelated sender clocks.
        for start: UInt32 in [20, 100, 150, 5_000, UInt32.max - 25] {
            let (engine, output) = try offlineAudio()
            let player = DirectPlayback(audioEngine: engine)
            defer { player.stop() }
            var displayed = false
            player.onFrame = { _ in displayed = true }
            deliver(try synthetic(.h264), to: player)
            for _ in 0..<100 where !displayed { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(displayed)
            let wave = (0..<(480 * 60)).map { Int16(16000 * cos(Double($0) * 2 * .pi * 437 / 48000)) }
            var sent = 0
            var samples = [Float]()
            // 10 ms packets. Delay every third delivery by 20 ms, then catch up.
            for tick in 0..<68 {
                if tick % 3 == 0 {
                    while sent <= min(tick, 59) {
                        let i = 480 * sent
                        let pcm = wave[i..<(i+480)].flatMap { [$0, -$0] }.withUnsafeBytes { Data($0) }
                        player.audio(pcm, ptsMs: start &+ UInt32(10 * sent))
                        sent += 1
                    }
                }
                guard engine.isRunning else { XCTFail("Discarded audio at start = \(start)"); break }
                XCTAssertEqual(try engine.renderOffline(480, to: output), .success)
                let planes = try XCTUnwrap(output.floatChannelData)
                samples.append(contentsOf: UnsafeBufferPointer(start: planes[0], count: 480))
                XCTAssertEqual(planes[0][143], -planes[1][143], accuracy: 0.0001)
                await Task.yield()
            }
            if samples.isEmpty { continue }
            let onset = try XCTUnwrap(samples.firstIndex { abs($0) > 0.01 })
            XCTAssertLessThanOrEqual(onset, 480 * 7)
            let actual = samples.dropFirst(onset).prefix(wave.count)
            XCTAssertEqual(actual.count, wave.count)
            let errors = zip(actual, wave).filter { abs($0 - Float($1) / 32768) > 0.001 }
            XCTAssertEqual(errors.count, 0, "Audio discontinuity at start = \(start)")
        }
    }

    func testSpeakerBacklogCannotAccumulateSecondsOfOldAudio() throws {
        let (engine, output) = try offlineAudio()
        let player = DirectPlayback(audioEngine: engine)
        defer { player.stop() }
        // One second queued in a burst, then a final silent tail.
        for _ in 0..<100 { player.audio(Data(repeating: 48, count: 1920), ptsMs: 0) }
        for _ in 0..<5 { player.audio(Data(count: 1920), ptsMs: 0) }
        for _ in 0..<5 { XCTAssertEqual(try engine.renderOffline(4096, to: output), .success) }
        let samples = UnsafeBufferPointer(start: try XCTUnwrap(output.floatChannelData)[0], count: 4096)
        XCTAssertFalse(samples.contains { abs($0) > 0.01 })
    }
}
