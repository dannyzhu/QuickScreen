import Foundation

/// Monotonic session clock shared between video capture (`ScreenCaptureEngine`) and
/// audio capture (`SystemAudioTapEngine` / `CoreAudioProcessTapBackend`) so delayed
/// audio enablement stays aligned with video presentation timestamps.
public final class SessionMediaClock: @unchecked Sendable {
    private let lock = NSLock()
    private let nowProvider: @Sendable () -> UInt64
    private var originNanoseconds: UInt64

    public init(nowProvider: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.nowProvider = nowProvider
        self.originNanoseconds = nowProvider()
    }

    /// Resets the shared session origin to the current monotonic timestamp (or an explicit timestamp).
    @discardableResult
    public func reset(toNanoseconds explicitNow: UInt64? = nil) -> UInt64 {
        let now = explicitNow ?? nowProvider()
        lock.withLock {
            originNanoseconds = now
        }
        return now
    }

    public var currentOriginNanoseconds: UInt64 {
        lock.withLock { originNanoseconds }
    }

    /// ScreenCaptureKit and CoreAudio both supply host-clock timestamps.
    /// A callback timestamp is only a fallback. A PCM callback contains a
    /// completed buffer, so estimate its first sample, not the end of it.
    public func capturePTS(hostNanoseconds: UInt64?, audioFrames: UInt32 = 0) -> UInt32 {
        let now = nowProvider()
        let origin = currentOriginNanoseconds
        guard now >= origin else { return 0 }
        let elapsed: UInt64
        if let hostNanoseconds, hostNanoseconds >= origin, hostNanoseconds <= now {
            elapsed = hostNanoseconds - origin
        } else {
            let duration = UInt64(audioFrames) * 1_000_000_000 / 48_000
            elapsed = now - origin - min(duration, now - origin)
        }
        return UInt32(truncatingIfNeeded: elapsed / 1_000_000)
    }

    public func ptsMilliseconds(nowNanoseconds explicitNow: UInt64? = nil) -> UInt32 {
        let now = explicitNow ?? nowProvider()
        let origin = lock.withLock { originNanoseconds }
        guard now >= origin else { return 0 }
        let elapsedNs = now - origin
        return UInt32(truncatingIfNeeded: elapsedNs / 1_000_000)
    }
}
