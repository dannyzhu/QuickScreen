import CoreBridge
import CoreVideo
import Foundation
import QuickScreenKit
import VideoToolbox

/// ScreenCaptureKit already delivers NV12. Keep only the latest pending surface
/// while the encoder is busy. A scheduled drain also delivers the last static update.
final class CaptureEncoder: @unchecked Sendable {
    private struct Input {
        let pixel: CVPixelBuffer
        let pts: UInt32
        let start: UInt64
        let submitted: UInt64
    }

    private let queue = DispatchQueue(label: "com.quickscreen.capture.encode", qos: .userInteractive)
    private let lock = NSLock()
    private var next: Input?
    private var scheduled = false
    private var stopped = false
    private var skipped: UInt64 = 0
    private let sourceWidth: Int
    private let sourceHeight: Int
    private let codec: VideoCodec
    private weak var sendQueue: MediaSendQueue?
    private let feedback: Feedback
    private let automatic: @Sendable () -> Bool
    private let fixedFPS: @Sendable () -> Int
    private let software: Bool

    // Only the serial encode queue touches these after initialization.
    private var encoder: VideoToolboxEncoder
    private var scaler: NV12Scaler?
    private var quality: Float
    private var deadline: UInt64 = 0
    private var appliedFPS = 0
    private var appliedRate = 0
    private var appliedGOP = 0
    private var controls = VideoToolboxEncoder.Controls()

    init(width: Int, height: Int, fps: Int, codec: VideoCodec, bitrateKbps: Int,
         quality: Float, onFrame: @escaping @Sendable (EncodedVideoFrame) -> Void,
         automatic: @escaping @Sendable () -> Bool = { UserDefaults.standard.bool(forKey: "autoReduceResolution") },
         fixedFPS: @escaping @Sendable () -> Int = { UserDefaults.standard.integer(forKey: "softwareFixedFPS") },
         sendQueue: MediaSendQueue? = nil, allowHardware: Bool = true) throws {
        self.codec = codec
        self.quality = quality
        self.sendQueue = sendQueue
        self.fixedFPS = fixedFPS
        self.automatic = automatic
        sourceWidth = width
        sourceHeight = height
        let monitor = Feedback(handler: onFrame, fps: fps, bitrate: bitrateKbps,
                               high: max(width,height) > 1920 || min(width,height) > 1080)
        feedback = monitor
        encoder = try VideoToolboxEncoder(width: width, height: height, fps: fps, codec: codec,
                                          bitrateKbps: bitrateKbps, quality: quality, allowHardware: allowHardware, onFrame: monitor.receive)
        // Unknown remains labelled as such in the trace. Only a confirmed
        // hardware session may skip the software load limits.
        software = encoder.encoderKind != .hardware
        monitor.enable(software: software)
    }

    func submit(pixelBuffer: CVPixelBuffer, ptsMs: UInt32, captureStartNs: UInt64) {
        let start = lock.withLock {
            guard !stopped else { return false }
            if next != nil { skipped &+= 1 }
            next = Input(pixel: pixelBuffer, pts: ptsMs, start: captureStartNs,
                         submitted: DispatchTime.now().uptimeNanoseconds)
            if scheduled { return false }
            scheduled = true
            return true
        }
        if start { queue.async { [weak self] in self?.drain() } }
    }

    // Keep the original phase across small timer overruns. After an idle gap
    // or a slow frame, rebase rather than trying to catch up in a burst.
    static func nextDeadline(now: UInt64, previous: UInt64, fps: Int) -> UInt64 {
        let period = 1_000_000_000 / UInt64(max(fps, 1))
        let late = now - min(previous, now)
        return now + period - (late <= period / 8 ? late : 0)
    }

    private func drain() {
        let now = DispatchTime.now().uptimeNanoseconds
        if lock.withLock({ stopped }) { return }
        if sendQueue?.videoBacklogged == true {
            queue.asyncAfter(deadline: .now() + .milliseconds(5)) { [weak self] in self?.drain() }
            return
        }
        if software && now < deadline {
            queue.asyncAfter(deadline: .init(uptimeNanoseconds: deadline)) { [weak self] in self?.drain() }
            return
        }
        let (pending, skips) = lock.withLock {
            defer { next = nil; scheduled = false }
            return (next, skipped)
        }
        guard let pending else { return }
        var stages = VideoFrameTiming()
        stages.captureUs = (pending.submitted - pending.start) / 1000
        stages.pipelineWaitUs = (max(now, pending.submitted) - pending.submitted) / 1000
        stages.replacedInputs = skips
        stages.pipelineSkips = skips
        var pixel = pending.pixel
        if software {
            let rate = fixedFPS()
            let plan = feedback.plan(automatic: automatic(), fixed: rate)
            stages.fixedFPS = UInt32(clamping: rate)
            let target = max(deadline, pending.submitted)
            stages.schedulerLateUs = (now - min(target, now)) / 1000
            deadline = Self.nextDeadline(now: now, previous: deadline, fps: plan.fps)
            if plan.reduced != (scaler != nil) {
                // Prepare everything before draining the old session. A failed
                // replacement leaves the original encoder and surface valid.
                do {
                    let ratio = plan.reduced ? min(1, min(1920.0 / Double(max(sourceWidth, sourceHeight)),
                                                         1080.0 / Double(min(sourceWidth, sourceHeight)))) : 1
                    let w = max(64, Int(Double(sourceWidth) * ratio) / 2 * 2)
                    let h = max(64, Int(Double(sourceHeight) * ratio) / 2 * 2)
                    let scale = plan.reduced ? try NV12Scaler(width: w, height: h) : nil
                    let replacement = try VideoToolboxEncoder(width: w, height: h, fps: plan.fps, codec: codec,
                                                              bitrateKbps: plan.bitrate, quality: quality,
                                                              allowHardware: false, onFrame: feedback.receive)
                    encoder.invalidate()
                    encoder = replacement
                    scaler = scale
                    appliedFPS = 0
                } catch {
                    feedback.cancelResize()
                }
            }
            if let scaler {
                let start = DispatchTime.now().uptimeNanoseconds
                guard let scaled = scaler.scale(pixel) else { feedback.cancelResize(); return }
                pixel = scaled
                stages.scaleUs = (DispatchTime.now().uptimeNanoseconds - start) / 1000
            }
            if appliedFPS != plan.fps || appliedRate != plan.bitrate || appliedGOP != plan.gop {
                controls = encoder.configureSoftware(fps: plan.fps, bitrate: plan.bitrate,
                                                     burst: plan.burst, gop: plan.gop > 2 * plan.fps ? 12 * plan.fps : plan.gop, minQP: plan.minQP,
                                                     quality: quality)
                appliedGOP = plan.gop
                appliedFPS = plan.fps
                appliedRate = plan.bitrate
            }
            if feedback.refreshDue { stages.refreshRequest = 3 }
            stages.fps = UInt32(plan.fps)
            stages.burstBytes = UInt32(plan.burst)
            stages.gopFrames = UInt32(plan.gop)
            stages.minQP = UInt32(plan.minQP)
            stages.controlsRequested = controls.requested
            stages.controlsAccepted = controls.accepted
            stages.controlsVerified = controls.verified
        }
        stages.targetKbps = UInt32(clamping: software ? appliedRate : feedback.bitrate)
        do {
            try encoder.encode(pixelBuffer: pixel, ptsMs: pending.pts, captureStartNs: pending.start, stages: stages)
            // Some software sessions ignore MaxFrameDelayCount and buffer
            // over a dozen frames. Drain on this queue, never on ScreenCaptureKit's.
            if software { encoder.flush() }
        } catch { encoder.requestKeyFrame() }
    }

    func requestKeyFrame() { queue.async { self.encoder.requestKeyFrame() } }

    func updateQuality(bitrateKbps: Int, quality: Float) {
        queue.async {
            self.quality = quality
            self.feedback.updateRate(bitrateKbps)
            self.encoder.updateQuality(bitrateKbps: bitrateKbps, quality: quality)
            self.appliedRate = 0
        }
    }

    func invalidate() {
        lock.withLock { stopped = true; next = nil }
        queue.sync { encoder.invalidate() }
    }

    // VideoToolbox callbacks may arrive on another queue. Never wait for the
    // encoding queue here, especially while it is draining an old session.
    private final class Feedback: @unchecked Sendable {
        let handler: @Sendable (EncodedVideoFrame) -> Void
        let fps: Int
        let high: Bool
        private let lock = NSLock()
        private var state = SoftwareVideoPolicy()
        private var enabled = false
        private var fixed = 0
        private var auto = false
        private var distance: UInt32 = 0
        var refreshDue: Bool { lock.withLock { state.refreshDue(distance: distance) } }
        private var frameID: UInt32 = 0
        private(set) var bitrate: Int

        init(handler: @escaping @Sendable (EncodedVideoFrame) -> Void, fps: Int, bitrate: Int, high: Bool) {
            self.handler = handler
            self.fps = fps
            self.high = high
            self.bitrate = bitrate
        }

        func enable(software: Bool) { lock.withLock { enabled = software } }
        func updateRate(_ kbps: Int) { lock.withLock { bitrate = kbps } }
        func cancelResize() { lock.withLock { state = SoftwareVideoPolicy() } }

        func plan(automatic: Bool, fixed: Int) -> SoftwareVideoPolicy {
            lock.withLock {
                self.fixed = fixed
                auto = automatic
                state.step(fps: fps, bitrate: bitrate, aboveHD: high, automatic: auto, fixedFPS: fixed)
                return state
            }
        }

        func receive(_ frame: EncodedVideoFrame) {
            let id = lock.withLock {
                defer { frameID &+= 1 }
                if enabled && !frame.isCodecConfig {
                    distance = frame.isKeyFrame ? 1 : (distance == UInt32.max ? distance : distance + 1)
                    let t = frame.timing
                    state.step(fps: fps, bitrate: bitrate, aboveHD: high, automatic: auto,
                               workUs: max(t.captureUs + t.scaleUs, t.encodeUs),
                               keyframeBytes: frame.isKeyFrame ? frame.annexBData.count : 0, fixedFPS: fixed)
                }
                return frameID
            }
            var output = EncodedVideoFrame(frameID: id, ptsMs: frame.ptsMs, isKeyFrame: frame.isKeyFrame,
                                           isCodecConfig: frame.isCodecConfig, encoder: frame.encoder,
                                           codec: frame.codec, annexBData: frame.annexBData)
            output.timing = frame.timing
            handler(output)
        }
    }
}

final class NV12Scaler {
    private let session: VTPixelTransferSession
    private let pool: CVPixelBufferPool

    init(width: Int, height: Int) throws {
        var transfer: VTPixelTransferSession?
        var pool: CVPixelBufferPool?
        let attrs: [CFString: Any] = [
            kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:]
        ]
        let status = VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        guard status == noErr, let transfer else { throw VideoEncoderError.sessionCreationFailed(status) }
        let result = CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        guard result == kCVReturnSuccess, let pool else { throw VideoEncoderError.sessionCreationFailed(result) }
        self.pool = pool
        session = transfer
    }

    func scale(_ pixel: CVPixelBuffer) -> CVPixelBuffer? {
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output,
              VTPixelTransferSessionTransferImage(session, from: pixel, to: output) == noErr else { return nil }
        return output
    }
}
