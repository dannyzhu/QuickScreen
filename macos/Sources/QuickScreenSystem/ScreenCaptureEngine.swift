import CoreAudio
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import QuickScreenKit
import ScreenCaptureKit
import VideoToolbox

public enum ScreenCaptureError: Error, Sendable, LocalizedError {
    case displayNotFound(UInt32)
    case windowNotFound(UInt32)
    case permissionDenied

    public var errorDescription: String? {
        switch self {
        case .displayNotFound(let id):
            return "未找到目标显示器（Display ID: \(id)）。"
        case .windowNotFound(let id):
            return "未找到目标应用窗口（Window ID: \(id)），请刷新窗口列表后重试。"
        case .permissionDenied:
            return "未授予 macOS 屏幕录制权限，请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中启用 QuickScreen。"
        }
    }
}

public final class ScreenCaptureEngine: NSObject, ScreenCapturing, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public func supportsHardwareHEVC(width: Int, height: Int, fps: Int) -> Bool {
        let spec = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(max(64, width / 2 * 2)),
            height: Int32(max(64, height / 2 * 2)),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: spec,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session
        )
        guard status == noErr, let session else { return false }
        defer { VTCompressionSessionInvalidate(session) }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        return VTCompressionSessionPrepareToEncodeFrames(session) == noErr
    }

    private let sampleQueue = DispatchQueue(label: "com.quickscreen.capture.video", qos: .userInteractive)
    private let audioSampleQueue = DispatchQueue(label: "com.quickscreen.capture.audio", qos: .userInteractive)
    private let lock = NSLock()
    private let sessionClock: SessionMediaClock
    private var streamGeneration: UInt64 = 0
    private var stream: SCStream?
    private var encoder: CaptureEncoder?
    private weak var sendQueue: MediaSendQueue?

    public func bindSendQueue(_ queue: MediaSendQueue) {
        lock.withLock { sendQueue = queue }
    }
    private var windowClosedHandler: (@Sendable () -> Void)?
    private var fallbackAudioHandler: (@Sendable (EncodedAudioPacket) -> Void)?

    private let automatic: @Sendable () -> Bool
    private let fixedFPS: @Sendable () -> Int

    public init(
        sessionClock: SessionMediaClock = SessionMediaClock(),
        automatic: @escaping @Sendable () -> Bool = { UserDefaults.standard.bool(forKey: "autoReduceResolution") },
        fixedFPS: @escaping @Sendable () -> Int = { UserDefaults.standard.integer(forKey: "softwareFixedFPS") }
    ) {
        self.automatic = automatic
        self.fixedFPS = fixedFPS
        self.sessionClock = sessionClock
        super.init()
    }

    private func isGenerationCurrent(_ gen: UInt64) -> Bool {
        lock.withLock { streamGeneration == gen }
    }

    public func currentPTSMilliseconds() -> UInt32 {
        sessionClock.ptsMilliseconds()
    }

    func capturePTS(_ time: CMTime, audioFrames: UInt32 = 0) -> UInt32 {
        let nanos = time.isNumeric ? time.convertScale(1_000_000_000, method: .default).value : -1
        return sessionClock.capturePTS(hostNanoseconds: UInt64(exactly: nanos), audioFrames: audioFrames)
    }

    public static func resolveTargetDisplay<Display>(
        displayID: UInt32,
        pollInterval: Duration = .milliseconds(50),
        timeout: Duration = .milliseconds(1500),
        fetchDisplayIDs: @escaping () async throws -> [Display],
        extractID: (Display) -> UInt32
    ) async throws -> Display {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout

        while true {
            let displays = try await fetchDisplayIDs()
            if let matched = displays.first(where: { extractID($0) == displayID }) {
                return matched
            }
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else {
                throw ScreenCaptureError.displayNotFound(displayID)
            }
            try await Task.sleep(for: min(pollInterval, remaining))
        }
    }

    public static func makeStreamConfiguration(
        width: Int,
        height: Int,
        fps: Int = 60,
        scalesToFit: Bool = false,
        preservesAspectRatio: Bool = true,
        capturesAudio: Bool = false
    ) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange // NV12
        config.showsCursor = true
        config.queueDepth = 3
        config.scalesToFit = scalesToFit
        config.preservesAspectRatio = preservesAspectRatio
        config.captureResolution = .best
        if capturesAudio {
            config.capturesAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
            config.excludesCurrentProcessAudio = true
        }
        return config
    }

    public static func interleavePlanarFloat32ToInt16PCM(channels: [[Float]]) -> Data {
        guard let first = channels.first, !first.isEmpty else { return Data() }
        let frameCount = channels.map(\.count).min() ?? 0
        guard frameCount > 0 else { return Data() }

        let left = first
        let right = channels.count >= 2 ? channels[1] : first
        var interleaved = [Float](repeating: 0, count: frameCount * 2)
        for idx in 0..<frameCount {
            interleaved[idx * 2] = left[idx]
            interleaved[idx * 2 + 1] = right[idx]
        }
        return SystemAudioTapEngine.convertFloat32ToInt16PCM(samples: interleaved)
    }

    public func startCapture(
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

    public func startCapture(
        target: CaptureTarget,
        width: Int,
        height: Int,
        fps: Int,
        codec: VideoCodec,
        qualityTier: StreamQualityTier,
        onFrame: @escaping @Sendable (EncodedVideoFrame) -> Void,
        onFallbackAudioPacket: (@Sendable (EncodedAudioPacket) -> Void)?
    ) async throws {
        // Atomically claim a new stream generation and detach any prior stream/encoder
        // so concurrent startCapture/stopCapture calls cannot overwrite each other.
        let (myGen, previousStream, previousEncoder) = lock.withLock { () -> (UInt64, SCStream?, CaptureEncoder?) in
            streamGeneration &+= 1
            let gen = streamGeneration
            let s = stream
            let e = encoder
            stream = nil
            encoder = nil
            windowClosedHandler = nil
            fallbackAudioHandler = nil
            return (gen, s, e)
        }

        if let previousStream {
            try? await previousStream.stopCapture()
        }
        previousEncoder?.invalidate()

        guard isGenerationCurrent(myGen) else { return }

        let filter: SCContentFilter
        let config: SCStreamConfiguration
        let closedHandler: (@Sendable () -> Void)?
        let fallbackAudio: (@Sendable (EncodedAudioPacket) -> Void)?

        switch target {
        case .display(let displayID, let preservesAspectRatio):
            let scDisplay = try await Self.resolveTargetDisplay(
                displayID: displayID,
                pollInterval: .milliseconds(50),
                timeout: .milliseconds(5000),
                fetchDisplayIDs: { [weak self] in
                    guard let self, self.isGenerationCurrent(myGen) else {
                        throw CancellationError()
                    }
                    do {
                        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                        return content.displays
                    } catch {
                        if !CGPreflightScreenCaptureAccess() {
                            throw ScreenCaptureError.permissionDenied
                        }
                        return []
                    }
                },
                extractID: { $0.displayID }
            )

            guard isGenerationCurrent(myGen) else { return }

            filter = SCContentFilter(display: scDisplay, excludingWindows: [])
            config = Self.makeStreamConfiguration(
                width: width,
                height: height,
                fps: fps,
                scalesToFit: true,
                preservesAspectRatio: preservesAspectRatio,
                capturesAudio: false
            )
            closedHandler = nil
            fallbackAudio = nil

        case .window(let windowID, let onClosed):
            let content: SCShareableContent
            do {
                content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            } catch {
                guard isGenerationCurrent(myGen) else { return }
                throw ScreenCaptureError.permissionDenied
            }

            guard isGenerationCurrent(myGen) else { return }

            guard let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
                throw ScreenCaptureError.windowNotFound(windowID)
            }

            filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let wantAudio = (onFallbackAudioPacket != nil)
            config = Self.makeStreamConfiguration(
                width: width,
                height: height,
                fps: fps,
                scalesToFit: true,
                capturesAudio: wantAudio
            )
            closedHandler = onClosed
            fallbackAudio = onFallbackAudioPacket
        }

        guard isGenerationCurrent(myGen) else { return }

        let vtEncoder = try CaptureEncoder(
            width: width,
            height: height,
            fps: fps,
            codec: codec,
            bitrateKbps: VideoToolboxEncoder.recommendedBitrateKbps(
                width: width,
                height: height,
                fps: fps,
                codec: codec,
                qualityTier: qualityTier
            ),
            quality: qualityTier.encoderQuality,
            onFrame: onFrame,
            automatic: automatic,
            fixedFPS: fixedFPS,
            sendQueue: lock.withLock { sendQueue }
        )

        let scStream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            if fallbackAudio != nil {
                try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioSampleQueue)
            }
        } catch {
            vtEncoder.invalidate()
            throw error
        }

        let installed = lock.withLock { () -> Bool in
            guard streamGeneration == myGen else { return false }
            self.encoder = vtEncoder
            self.stream = scStream
            self.windowClosedHandler = closedHandler
            self.fallbackAudioHandler = fallbackAudio
            return true
        }
        guard installed else {
            vtEncoder.invalidate()
            return
        }

        do {
            try await scStream.startCapture()
        } catch {
            lock.withLock {
                if self.stream === scStream {
                    self.stream = nil
                    self.encoder = nil
                    self.windowClosedHandler = nil
                    self.fallbackAudioHandler = nil
                }
            }
            vtEncoder.invalidate()
            guard isGenerationCurrent(myGen) else { return }
            throw error
        }

        let stillCurrent = lock.withLock { () -> Bool in
            guard streamGeneration == myGen, self.stream === scStream else {
                if self.stream === scStream {
                    self.stream = nil
                    self.encoder = nil
                    self.windowClosedHandler = nil
                    self.fallbackAudioHandler = nil
                }
                return false
            }
            return true
        }
        if !stillCurrent {
            try? await scStream.stopCapture()
            vtEncoder.invalidate()
        }
    }

    public func updateEncodingQuality(bitrateKbps: Int, quality: Float) {
        let activeEncoder = lock.withLock { encoder }
        activeEncoder?.updateQuality(bitrateKbps: bitrateKbps, quality: quality)
    }

    public func requestKeyFrame() {
        let activeEncoder = lock.withLock { encoder }
        activeEncoder?.requestKeyFrame()
    }

    public func stopCapture() async {
        let (activeStream, activeEncoder) = lock.withLock { () -> (SCStream?, CaptureEncoder?) in
            streamGeneration &+= 1
            let s = stream
            let e = encoder
            stream = nil
            encoder = nil
            windowClosedHandler = nil
            fallbackAudioHandler = nil
            return (s, e)
        }

        if let activeStream {
            try? await activeStream.stopCapture()
        }
        activeEncoder?.invalidate()
    }

    // MARK: - SCStreamOutput

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }

        switch type {
        case .screen:
            let captureStart = DispatchTime.now().uptimeNanoseconds
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let activeEncoder: CaptureEncoder? = lock.withLock {
                guard self.stream === stream else { return nil }
                return encoder
            }
            guard let activeEncoder else { return }
            let ptsMs = capturePTS(sampleBuffer.presentationTimeStamp)
            activeEncoder.submit(pixelBuffer: pixelBuffer, ptsMs: ptsMs, captureStartNs: captureStart)

        case .audio:
            let handler: (@Sendable (EncodedAudioPacket) -> Void)? = lock.withLock {
                guard self.stream === stream else { return nil }
                return fallbackAudioHandler
            }
            guard let handler else { return }
            guard let pcmData = Self.extractInt16StereoPCM(from: sampleBuffer), !pcmData.isEmpty else { return }
            let ptsMs = capturePTS(sampleBuffer.presentationTimeStamp, audioFrames: UInt32(pcmData.count / 4))
            handler(EncodedAudioPacket(ptsMs: ptsMs, sampleRate: 48_000, channels: 2, payload: pcmData))

        default:
            break
        }
    }

    // MARK: - SCStreamDelegate

    public func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let closedHandler: (@Sendable () -> Void)? = lock.withLock {
            guard self.stream === stream else { return nil }
            let handler = self.windowClosedHandler
            self.windowClosedHandler = nil
            self.fallbackAudioHandler = nil
            self.stream = nil
            return handler
        }
        closedHandler?()
    }

    // MARK: - Audio Sample Extraction

    private static func extractInt16StereoPCM(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee

        var requiredSize: Int = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &requiredSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard requiredSize > 0 else { return nil }

        let rawABL = UnsafeMutableRawPointer.allocate(
            byteCount: requiredSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawABL.deallocate() }

        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: requiredSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        if isFloat {
            if isNonInterleaved {
                var channels: [[Float]] = []
                channels.reserveCapacity(buffers.count)
                for buf in buffers {
                    guard let ptr = buf.mData, buf.mDataByteSize > 0 else { continue }
                    let count = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
                    let floatPtr = ptr.assumingMemoryBound(to: Float.self)
                    channels.append(Array(UnsafeBufferPointer(start: floatPtr, count: count)))
                }
                return interleavePlanarFloat32ToInt16PCM(channels: channels)
            } else if let first = buffers.first, let ptr = first.mData, first.mDataByteSize > 0 {
                let count = Int(first.mDataByteSize) / MemoryLayout<Float>.size
                let floatPtr = ptr.assumingMemoryBound(to: Float.self)
                let samples = Array(UnsafeBufferPointer(start: floatPtr, count: count))
                if asbd.mChannelsPerFrame == 1 {
                    return interleavePlanarFloat32ToInt16PCM(channels: [samples])
                }
                return SystemAudioTapEngine.convertFloat32ToInt16PCM(samples: samples)
            }
        } else if asbd.mBitsPerChannel == 16,
                  let first = buffers.first,
                  let ptr = first.mData,
                  first.mDataByteSize > 0 {
            return Data(bytes: ptr, count: Int(first.mDataByteSize))
        }

        return nil
    }
}
