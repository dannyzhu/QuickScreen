import CoreBridge
import Foundation

/// Decodes the authorized preflight's synthetic 720p AVC stream on an independent
/// session. There is deliberately no connection to the receiver window or audio.
@MainActor
public final class ReceiverDiagnosticDecoder {
    private weak var receiver: RustDirectReceiver?
    private let playback = DirectPlayback()
    private var polling: Task<Void, Never>?
    private var runID: UInt64?
    private var samples: UInt32 = 0
    private var submitted = [UInt32: UInt64]()
    private var decoded: UInt32 = 0
    private var totalUS: UInt64 = 0
    private var draining = false

    public init() {}

    isolated deinit { polling?.cancel() }

    public func start(_ receiver: RustDirectReceiver) {
        guard self.receiver !== receiver else { return }
        stop()
        self.receiver = receiver
        playback.onDecoded = { [weak self] pts, timing, hardware in
            let end = timing.finishedNS
            guard let self, let id = self.runID,
                  let start = self.submitted.removeValue(forKey: pts), end >= start else { return }
            self.decoded += 1
            self.totalUS += (end - start) / 1_000
            self.receiver?.reportDiagnosticDecode(id: id, frames: self.decoded, us: self.totalUS, hardware: hardware)
        }
        polling = Task { [weak self] in
            while !Task.isCancelled, let interval = self?.poll() {
                do { try await Task.sleep(for: interval) } catch { return }
                // A probe has a finite set of samples and cannot request another
                // keyframe. Leave them queued until the decoder can accept one.
                await self?.playback.waitForInputSlot()
            }
        }
    }

    public func stop() {
        polling?.cancel()
        polling = nil
        receiver = nil
        reset()
    }

    private func reset() {
        // stop() also invalidates pending output from a previous probe.
        playback.stop()
        runID = nil
        submitted.removeAll()
        samples = 0
        decoded = 0
        totalUS = 0
        draining = false
    }

    private func poll() -> Duration? {
        guard let receiver else { reset(); return nil }
        let (size, id, payload) = receiver.pollDiagnosticFrame()
        switch size {
        case -1, -2:
            if runID != nil { reset() }
            return .milliseconds(100)
        case -3:
            if id == runID, !draining {
                draining = true
                playback.finishDelayedFrames()
            }
            return .milliseconds(50)
        case 1...:
            if runID != id {
                reset()
                runID = id
            }
            // Same 30 fps timeline as the sender. Codec headers and IDR flags
            // are carried in-band. Only actual decoded pictures are counted.
            let pts = samples * 1_000 / 30
            samples += 1
            submitted[pts] = DispatchTime.now().uptimeNanoseconds
            playback.video(payload, codec: .h264, key: false, config: false, ptsMs: pts)
            return .milliseconds(3)
        default:
            return .milliseconds(10)
        }
    }
}
