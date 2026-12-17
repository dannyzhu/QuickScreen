import CoreMedia
import CoreVideo
import Foundation
import QuickScreenKit
import VideoToolbox

public enum VideoEncoderError: Error, Sendable, LocalizedError {
    case sessionCreationFailed(OSStatus)
    case encodingFailed(OSStatus)
    case invalidated

    public var errorDescription: String? {
        switch self {
        case .sessionCreationFailed(let status):
            return "VideoToolbox session creation failed (OSStatus \(status))."
        case .encodingFailed(let status):
            return "VideoToolbox frame encoding failed (OSStatus \(status))."
        case .invalidated:
            return "VideoToolbox encoder has been invalidated."
        }
    }
}

public final class VideoToolboxEncoder: @unchecked Sendable {
    private static let annexBStartCode = Data([0x00, 0x00, 0x00, 0x01])

    public let encodedWidth: Int
    public let encodedHeight: Int

    private let codec: VideoCodec
    private let onFrame: @Sendable (EncodedVideoFrame) -> Void
    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var forceNextKeyFrame: Bool = true
    private var frameCounter: UInt32 = 0
    private var isInvalidated = false

    public static func recommendedBitrateKbps(
        width: Int,
        height: Int,
        fps: Int = 60,
        codec: VideoCodec = .h265,
        qualityTier: StreamQualityTier = .high
    ) -> Int {
        StreamQualityTier.recommendedBitrateKbps(
            width: width,
            height: height,
            codec: codec,
            qualityTier: qualityTier
        )
    }

    public init(
        width: Int,
        height: Int,
        fps: Int = 60,
        codec: VideoCodec = .h265,
        bitrateKbps: Int = 0,
        quality: Float = StreamQualityTier.high.encoderQuality,
        onFrame: @escaping @Sendable (EncodedVideoFrame) -> Void
    ) throws {
        let safeWidth = max(64, (width / 2) * 2)
        let safeHeight = max(64, (height / 2) * 2)
        self.encodedWidth = safeWidth
        self.encodedHeight = safeHeight
        self.codec = codec
        self.onFrame = onFrame

        let effectiveBitrateKbps = bitrateKbps > 0
            ? bitrateKbps
            : Self.recommendedBitrateKbps(width: safeWidth, height: safeHeight, fps: fps, codec: codec)

        let codecType: CMVideoCodecType = (codec == .h265) ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
        var createdSession: VTCompressionSession?
        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]

        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(safeWidth),
            height: Int32(safeHeight),
            codecType: codecType,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &createdSession
        )

        guard status == noErr, let vtSession = createdSession else {
            throw VideoEncoderError.sessionCreationFailed(status)
        }

        // Low-latency zero-B-frame real-time encoding configuration
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        Self.applyBitrateProperties(kbps: effectiveBitrateKbps, to: vtSession)
        let clampedQuality = max(0.2, min(1.0, quality))
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: clampedQuality))
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

        if codec == .h265 {
            VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }

        VTCompressionSessionPrepareToEncodeFrames(vtSession)
        self.session = vtSession
    }

    public func requestKeyFrame() {
        lock.lock()
        forceNextKeyFrame = true
        lock.unlock()
    }

    public func updateBitrate(kbps: Int) {
        lock.lock()
        let vtSession = session
        lock.unlock()
        guard let vtSession else { return }
        Self.applyBitrateProperties(kbps: max(500, kbps), to: vtSession)
    }

    public func updateQuality(bitrateKbps: Int, quality: Float) {
        lock.lock()
        let vtSession = session
        lock.unlock()
        guard let vtSession else { return }
        Self.applyBitrateProperties(kbps: max(500, bitrateKbps), to: vtSession)
        let clampedQuality = max(0.2, min(1.0, quality))
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_Quality, value: NSNumber(value: clampedQuality))
    }

    private static func applyBitrateProperties(kbps: Int, to vtSession: VTCompressionSession) {
        let clampedKbps = max(500, kbps)
        let bitsPerSec = clampedKbps * 1000
        let bytesPerSec = Double(bitsPerSec) / 8.0
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitsPerSec))
        let dataRateLimits: [NSNumber] = [
            NSNumber(value: Int((bytesPerSec * 1.5).rounded())),
            NSNumber(value: 1.0)
        ]
        VTSessionSetProperty(vtSession, key: kVTCompressionPropertyKey_DataRateLimits, value: dataRateLimits as CFArray)
    }

    public func encode(pixelBuffer: CVPixelBuffer, ptsMs: UInt32) throws {
        lock.lock()
        guard !isInvalidated, let vtSession = session else {
            lock.unlock()
            throw VideoEncoderError.invalidated
        }
        let shouldForceKeyFrame = forceNextKeyFrame
        forceNextKeyFrame = false
        lock.unlock()

        var frameProperties: CFDictionary?
        if shouldForceKeyFrame {
            let props: [CFString: Any] = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!]
            frameProperties = props as CFDictionary
        }

        let pts = CMTime(value: CMTimeValue(ptsMs), timescale: 1000)
        let codecCopy = codec
        let handler = onFrame

        let status = VTCompressionSessionEncodeFrame(
            vtSession,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: pts,
            duration: .invalid,
            frameProperties: frameProperties,
            infoFlagsOut: nil
        ) { [weak self] encodeStatus, _, sampleBuffer in
            guard let self, encodeStatus == noErr, let sampleBuffer else { return }
            let emitted = Self.extractAnnexBFrames(
                from: sampleBuffer,
                ptsMs: ptsMs,
                codec: codecCopy,
                allocateFrameID: { self.nextFrameID() }
            )
            for frame in emitted {
                handler(frame)
            }
        }

        guard status == noErr else {
            throw VideoEncoderError.encodingFailed(status)
        }
    }

    private func nextFrameID() -> UInt32 {
        lock.withLock {
            let id = frameCounter
            frameCounter &+= 1
            return id
        }
    }

    public func flush() {
        lock.lock()
        let vtSession = session
        lock.unlock()
        guard let vtSession else { return }
        VTCompressionSessionCompleteFrames(vtSession, untilPresentationTimeStamp: .invalid)
    }

    public func invalidate() {
        lock.lock()
        guard !isInvalidated else {
            lock.unlock()
            return
        }
        isInvalidated = true
        let vtSession = session
        session = nil
        lock.unlock()

        if let vtSession {
            VTCompressionSessionCompleteFrames(vtSession, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(vtSession)
        }
    }

    deinit {
        invalidate()
    }

    // MARK: - Annex-B Conversion

    private static func extractAnnexBFrames(
        from sampleBuffer: CMSampleBuffer,
        ptsMs: UInt32,
        codec: VideoCodec,
        allocateFrameID: () -> UInt32
    ) -> [EncodedVideoFrame] {
        let isKeyFrame = isSampleBufferKeyFrame(sampleBuffer)

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return []
        }

        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let basePtr = dataPointer else {
            return []
        }

        var sliceAnnexB = Data()
        var offset = 0
        let lengthHeaderSize = 4
        while offset + lengthHeaderSize <= totalLength {
            var bigEndianLength: UInt32 = 0
            memcpy(&bigEndianLength, basePtr.advanced(by: offset), lengthHeaderSize)
            let nalLength = Int(UInt32(bigEndian: bigEndianLength))
            offset += lengthHeaderSize
            guard nalLength > 0, offset + nalLength <= totalLength else { break }

            sliceAnnexB.append(annexBStartCode)
            sliceAnnexB.append(UnsafeBufferPointer(
                start: UnsafeRawPointer(basePtr.advanced(by: offset)).assumingMemoryBound(to: UInt8.self),
                count: nalLength
            ))
            offset += nalLength
        }

        guard !sliceAnnexB.isEmpty else { return [] }

        var frames: [EncodedVideoFrame] = []
        if isKeyFrame, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var csdAnnexB = Data()
            appendParameterSets(from: formatDesc, codec: codec, into: &csdAnnexB)
            if !csdAnnexB.isEmpty {
                frames.append(EncodedVideoFrame(
                    frameID: allocateFrameID(),
                    ptsMs: ptsMs,
                    isKeyFrame: false,
                    isCodecConfig: true,
                    codec: codec,
                    annexBData: csdAnnexB
                ))
            }
        }

        frames.append(EncodedVideoFrame(
            frameID: allocateFrameID(),
            ptsMs: ptsMs,
            isKeyFrame: isKeyFrame,
            isCodecConfig: false,
            codec: codec,
            annexBData: sliceAnnexB
        ))
        return frames
    }

    private static func isSampleBufferKeyFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else {
            return true
        }
        let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        return !notSync
    }

    private static func appendParameterSets(from formatDesc: CMFormatDescription, codec: VideoCodec, into output: inout Data) {
        switch codec {
        case .h264:
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            )
            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                ) == noErr, let ptr, size > 0 {
                    output.append(annexBStartCode)
                    output.append(ptr, count: size)
                }
            }
        case .h265:
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            )
            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                ) == noErr, let ptr, size > 0 {
                    output.append(annexBStartCode)
                    output.append(ptr, count: size)
                }
            }
        }
    }
}
