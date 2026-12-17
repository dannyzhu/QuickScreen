import CoreMedia
import CoreVideo
import ScreenCaptureKit
import XCTest
@testable import QuickScreenSystem
@testable import QuickScreenKit

private final class FrameCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [EncodedVideoFrame] = []

    func append(_ frame: EncodedVideoFrame) {
        lock.withLock { frames.append(frame) }
    }

    var allFrames: [EncodedVideoFrame] {
        lock.withLock { frames }
    }
}

final class ScreenCaptureAndEncoderTests: XCTestCase {
    private func makeTestNV12PixelBuffer(width: Int, height: Int, lumaFill: UInt8) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            attrs as CFDictionary,
            &pixelBuffer
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixelBuffer)

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        if let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
            let yBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let yHeight = CVPixelBufferGetHeightOfPlane(buffer, 0)
            memset(yBase, Int32(lumaFill), yBytesPerRow * yHeight)
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) {
            let uvBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let uvHeight = CVPixelBufferGetHeightOfPlane(buffer, 1)
            memset(uvBase, 128, uvBytesPerRow * uvHeight)
        }
        return buffer
    }

    func testVideoToolboxEncoderH264ProducesAnnexBAndHonorsForceKeyFrame() throws {
        let collector = FrameCollector()

        let encoder = try VideoToolboxEncoder(
            width: 640,
            height: 360,
            fps: 60,
            codec: .h264,
            bitrateKbps: 2000
        ) { frame in
            collector.append(frame)
        }

        let pb1 = try makeTestNV12PixelBuffer(width: 640, height: 360, lumaFill: 60)
        let pb2 = try makeTestNV12PixelBuffer(width: 640, height: 360, lumaFill: 100)
        let pb3 = try makeTestNV12PixelBuffer(width: 640, height: 360, lumaFill: 180)

        try encoder.encode(pixelBuffer: pb1, ptsMs: 0)
        try encoder.encode(pixelBuffer: pb2, ptsMs: 16)
        encoder.requestKeyFrame()
        try encoder.encode(pixelBuffer: pb3, ptsMs: 33)
        encoder.flush()
        encoder.invalidate()

        let frames = collector.allFrames
        // Expect: [CSD0, IDR0, P1, CSD2, IDR2]
        XCTAssertEqual(frames.count, 5)
        XCTAssertTrue(frames[0].isCodecConfig, "CSD must precede first IDR")
        XCTAssertFalse(frames[0].isKeyFrame, "CSD must not set isKeyFrame")
        XCTAssertEqual(Array(frames[0].annexBData.prefix(4)), [0x00, 0x00, 0x00, 0x01])

        XCTAssertTrue(frames[1].isKeyFrame, "First media frame must be an IDR keyframe")
        XCTAssertFalse(frames[1].isCodecConfig, "IDR frame must not be tagged as CSD")
        XCTAssertEqual(frames[1].codec, .h264)
        XCTAssertEqual(Array(frames[1].annexBData.prefix(4)), [0x00, 0x00, 0x00, 0x01])

        XCTAssertFalse(frames[2].isCodecConfig)
        XCTAssertFalse(frames[2].isKeyFrame)

        XCTAssertTrue(frames[3].isCodecConfig, "CSD must precede forced IDR")
        XCTAssertFalse(frames[3].isKeyFrame)
        XCTAssertTrue(frames[4].isKeyFrame, "Frame after requestKeyFrame() must be forced IDR keyframe")
        XCTAssertFalse(frames[4].isCodecConfig)
        XCTAssertEqual(Array(frames[4].annexBData.prefix(4)), [0x00, 0x00, 0x00, 0x01])
        // All frame IDs must be strictly increasing
        XCTAssertEqual(frames.map(\.frameID), [0, 1, 2, 3, 4])
    }

    func testVideoToolboxEncoderHEVCProducesSeparateCSDBeforeIDR() throws {
        let collector = FrameCollector()

        let encoder = try VideoToolboxEncoder(
            width: 640,
            height: 360,
            fps: 60,
            codec: .h265,
            bitrateKbps: 2500
        ) { frame in
            collector.append(frame)
        }

        let pb = try makeTestNV12PixelBuffer(width: 640, height: 360, lumaFill: 120)
        try encoder.encode(pixelBuffer: pb, ptsMs: 0)
        encoder.flush()
        encoder.invalidate()

        let frames = collector.allFrames
        XCTAssertEqual(frames.count, 2, "HEVC keyframe must emit separate CSD (VPS/SPS/PPS) followed by IDR")
        XCTAssertEqual(frames[0].codec, .h265)
        XCTAssertTrue(frames[0].isCodecConfig)
        XCTAssertFalse(frames[0].isKeyFrame)
        XCTAssertEqual(Array(frames[0].annexBData.prefix(4)), [0x00, 0x00, 0x00, 0x01])

        XCTAssertEqual(frames[1].codec, .h265)
        XCTAssertTrue(frames[1].isKeyFrame)
        XCTAssertFalse(frames[1].isCodecConfig)
        XCTAssertEqual(Array(frames[1].annexBData.prefix(4)), [0x00, 0x00, 0x00, 0x01])
        XCTAssertNotEqual(frames[0].frameID, frames[1].frameID)
    }

    func testTargetDisplayResolutionNeverFallsBackToAnotherDisplay() async throws {
        do {
            _ = try await ScreenCaptureEngine.resolveTargetDisplay(
                displayID: 9999,
                pollInterval: .milliseconds(10),
                timeout: .milliseconds(60),
                fetchDisplayIDs: { [100, 200] },
                extractID: { $0 }
            )
            XCTFail("Must throw ScreenCaptureError.displayNotFound(9999) instead of falling back to display 100")
        } catch let error as ScreenCaptureError {
            if case .displayNotFound(let id) = error {
                XCTAssertEqual(id, 9999)
            } else {
                XCTFail("Unexpected ScreenCaptureError: \(error)")
            }
        }
    }

    func testTargetDisplayResolutionPollsUntilVirtualDisplayAppears() async throws {
        let counter = PollAttemptCounter()
        let resolved = try await ScreenCaptureEngine.resolveTargetDisplay(
            displayID: 9001,
            pollInterval: .milliseconds(10),
            timeout: .milliseconds(200),
            fetchDisplayIDs: {
                let attempt = counter.next()
                return attempt >= 3 ? [100, 9001] : [100]
            },
            extractID: { $0 }
        )
        XCTAssertEqual(resolved, 9001)
    }

    func testSharedSessionClockAlignsDelayedAudioPTSWithVideo() {
        let fakeNow = FakeMonotonicClock(initialNanoseconds: 1_000_000_000)
        let sharedClock = SessionMediaClock(nowProvider: { fakeNow.now })
        let videoEngine = ScreenCaptureEngine(sessionClock: sharedClock)
        let audioBackend = CoreAudioProcessTapBackend(sessionClock: sharedClock)

        // Session starts at t = 1s
        sharedClock.reset()
        XCTAssertEqual(videoEngine.currentPTSMilliseconds(), 0)

        // Video plays for 10 seconds before user enables audio
        fakeNow.advance(milliseconds: 10_000)
        let videoPts = videoEngine.currentPTSMilliseconds()
        let audioPts = audioBackend.currentPTSMilliseconds()

        XCTAssertEqual(videoPts, 10_000)
        XCTAssertEqual(audioPts, 10_000, "Delayed audio must share video session clock origin so PTS delta is 0ms")
    }

    func testStreamConfigurationMatchesLowLatencyNV12Spec() {
        let cfg = ScreenCaptureEngine.makeStreamConfiguration(width: 1920, height: 1080, fps: 60)
        XCTAssertEqual(cfg.width, 1920)
        XCTAssertEqual(cfg.height, 1080)
        XCTAssertEqual(cfg.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertTrue(cfg.showsCursor)
        XCTAssertEqual(cfg.queueDepth, 3)
        XCTAssertEqual(cfg.minimumFrameInterval, CMTime(value: 1, timescale: 60))
        XCTAssertEqual(cfg.captureResolution, .best)
    }

    func testVideoToolboxRecommendedBitrateTiersFor4K2KAnd1080p() {
        XCTAssertEqual(VideoToolboxEncoder.recommendedBitrateKbps(width: 3840, height: 2160, fps: 60, codec: .h265), 36_000)
        XCTAssertEqual(VideoToolboxEncoder.recommendedBitrateKbps(width: 3840, height: 2160, fps: 60, codec: .h264), 42_000)

        XCTAssertEqual(VideoToolboxEncoder.recommendedBitrateKbps(width: 2560, height: 1440, fps: 60, codec: .h265), 24_000)
        XCTAssertEqual(VideoToolboxEncoder.recommendedBitrateKbps(width: 2560, height: 1440, fps: 60, codec: .h264), 28_000)

        XCTAssertEqual(VideoToolboxEncoder.recommendedBitrateKbps(width: 1920, height: 1080, fps: 60, codec: .h265), 16_000)
        XCTAssertEqual(VideoToolboxEncoder.recommendedBitrateKbps(width: 1920, height: 1080, fps: 60, codec: .h264), 20_000)
    }

    func testStreamQualityTierBitrateAndEncoderQualityScaling() throws {
        // Encoder quality levels
        XCTAssertEqual(StreamQualityTier.smooth.encoderQuality, 0.68, accuracy: 0.0001)
        XCTAssertEqual(StreamQualityTier.high.encoderQuality, 0.82, accuracy: 0.0001)
        XCTAssertEqual(StreamQualityTier.ultra.encoderQuality, 0.92, accuracy: 0.0001)

        // 4K H.265 scaling: smooth (0.60x = 21600), high (1.00x = 36000), ultra (1.45x = 52200)
        XCTAssertEqual(StreamQualityTier.recommendedBitrateKbps(width: 3840, height: 2160, codec: .h265, qualityTier: .smooth), 21_600)
        XCTAssertEqual(StreamQualityTier.recommendedBitrateKbps(width: 3840, height: 2160, codec: .h265, qualityTier: .high), 36_000)
        XCTAssertEqual(StreamQualityTier.recommendedBitrateKbps(width: 3840, height: 2160, codec: .h265, qualityTier: .ultra), 52_200)

        // 4K H.264 scaling via VideoToolboxEncoder delegation
        XCTAssertEqual(VideoToolboxEncoder.recommendedBitrateKbps(width: 3840, height: 2160, fps: 60, codec: .h264, qualityTier: .smooth), 25_200)
        XCTAssertEqual(VideoToolboxEncoder.recommendedBitrateKbps(width: 3840, height: 2160, fps: 60, codec: .h264, qualityTier: .high), 42_000)
        XCTAssertEqual(VideoToolboxEncoder.recommendedBitrateKbps(width: 3840, height: 2160, fps: 60, codec: .h264, qualityTier: .ultra), 60_900)

        // 2K & 1080p H.265 scaling
        XCTAssertEqual(VideoToolboxEncoder.recommendedBitrateKbps(width: 2560, height: 1440, fps: 60, codec: .h265, qualityTier: .smooth), 14_400)
        XCTAssertEqual(VideoToolboxEncoder.recommendedBitrateKbps(width: 2560, height: 1440, fps: 60, codec: .h265, qualityTier: .ultra), 34_800)
        XCTAssertEqual(VideoToolboxEncoder.recommendedBitrateKbps(width: 1920, height: 1080, fps: 60, codec: .h265, qualityTier: .smooth), 9_600)
        XCTAssertEqual(VideoToolboxEncoder.recommendedBitrateKbps(width: 1920, height: 1080, fps: 60, codec: .h265, qualityTier: .ultra), 23_200)

        // Live hot-switching updateQuality on an active VideoToolboxEncoder session
        let collector = FrameCollector()
        let encoder = try VideoToolboxEncoder(
            width: 640,
            height: 360,
            fps: 60,
            codec: .h265,
            bitrateKbps: 9_600,
            quality: StreamQualityTier.smooth.encoderQuality
        ) { frame in
            collector.append(frame)
        }

        let pb1 = try makeTestNV12PixelBuffer(width: 640, height: 360, lumaFill: 80)
        let pb2 = try makeTestNV12PixelBuffer(width: 640, height: 360, lumaFill: 160)
        try encoder.encode(pixelBuffer: pb1, ptsMs: 0)
        encoder.updateQuality(bitrateKbps: 23_200, quality: StreamQualityTier.ultra.encoderQuality)
        encoder.requestKeyFrame()
        try encoder.encode(pixelBuffer: pb2, ptsMs: 16)
        encoder.flush()
        encoder.invalidate()

        let keyFrames = collector.allFrames.filter(\.isKeyFrame)
        XCTAssertEqual(keyFrames.count, 2, "Live quality hot-switch + requestKeyFrame must produce a clean second IDR without recreating session")
    }

    func testStreamConfigurationPreservesAspectRatioToggleAndDefault() {
        let defaultConfig = ScreenCaptureEngine.makeStreamConfiguration(
            width: 1920,
            height: 1080,
            fps: 60,
            scalesToFit: true
        )
        XCTAssertTrue(defaultConfig.preservesAspectRatio)

        let stretchConfig = ScreenCaptureEngine.makeStreamConfiguration(
            width: 1920,
            height: 1080,
            fps: 60,
            scalesToFit: true,
            preservesAspectRatio: false
        )
        XCTAssertFalse(stretchConfig.preservesAspectRatio)
    }

    func testWindowStreamConfigurationEnablesScalesToFitAnd48kHzStereoAudioFallback() {
        let cfg = ScreenCaptureEngine.makeStreamConfiguration(
            width: 1440,
            height: 900,
            fps: 60,
            scalesToFit: true,
            capturesAudio: true
        )
        XCTAssertEqual(cfg.width, 1440)
        XCTAssertEqual(cfg.height, 900)
        XCTAssertTrue(cfg.scalesToFit)
        XCTAssertTrue(cfg.capturesAudio)
        XCTAssertEqual(cfg.sampleRate, 48_000)
        XCTAssertEqual(cfg.channelCount, 2)
        XCTAssertEqual(cfg.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertTrue(cfg.showsCursor)
        XCTAssertEqual(cfg.queueDepth, 3)
    }

    func testPlanarFloat32AudioInterleavesToStereoInt16PCM() {
        let left: [Float] = [0.5, -1.0]
        let right: [Float] = [-0.5, 1.0]
        let pcm = ScreenCaptureEngine.interleavePlanarFloat32ToInt16PCM(channels: [left, right])
        let int16s: [Int16] = pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        XCTAssertEqual(int16s, [16383, -16383, -32767, 32767])
    }

    func testVideoToolboxEncoderDefensivelyAlignsOddAndSmallDimensions() throws {
        let collector = FrameCollector()
        let encoder = try VideoToolboxEncoder(
            width: 641,
            height: 361,
            fps: 60,
            codec: .h264,
            bitrateKbps: 2000
        ) { frame in
            collector.append(frame)
        }
        XCTAssertEqual(encoder.encodedWidth, 640)
        XCTAssertEqual(encoder.encodedHeight, 360)

        let pb = try makeTestNV12PixelBuffer(width: 640, height: 360, lumaFill: 90)
        try encoder.encode(pixelBuffer: pb, ptsMs: 0)
        encoder.flush()
        encoder.invalidate()
        XCTAssertFalse(collector.allFrames.isEmpty)

        let tinyEncoder = try VideoToolboxEncoder(
            width: 31,
            height: 17,
            fps: 60,
            codec: .h264,
            bitrateKbps: 1000
        ) { _ in }
        XCTAssertEqual(tinyEncoder.encodedWidth, 64)
        XCTAssertEqual(tinyEncoder.encodedHeight, 64)
        tinyEncoder.invalidate()
    }
}

private final class PollAttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

private final class FakeMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var currentNs: UInt64

    init(initialNanoseconds: UInt64) {
        self.currentNs = initialNanoseconds
    }

    var now: UInt64 {
        lock.withLock { currentNs }
    }

    func advance(milliseconds: UInt64) {
        lock.withLock { currentNs += milliseconds * 1_000_000 }
    }
}
