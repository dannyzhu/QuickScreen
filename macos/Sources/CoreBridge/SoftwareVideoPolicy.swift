internal import CQuickScreenCore

/// Swift access to the same by-value rate controller used by Windows.
public struct SoftwareVideoPolicy: Sendable {
    private var state = QsVideoPolicy()
    public init() {}
    public var fps: Int { Int(state.fps) }
    public var reduced: Bool { state.reduced != 0 }
    public var bitrate: Int { Int(state.bitrate_kbps) }
    public var burst: Int { Int(state.burst_bytes) }
    public var gop: Int { Int(state.gop_frames) }
    public var minQP: Int { Int(qs_video_min_qp(state)) }

    public func refreshDue(distance: UInt32) -> Bool {
        qs_video_refresh_due(distance, state.gop_frames)
    }

    public mutating func step(fps: Int, bitrate: Int, aboveHD: Bool, automatic: Bool,
                              workUs: UInt64 = 0, keyframeBytes: Int = 0, fixedFPS: Int = 0) {
        state = qs_video_policy_step_with_rate(state, UInt32(clamping: fps), UInt32(clamping: bitrate),
                                     aboveHD ? 1 : 0, automatic ? 1 : 0, workUs, UInt32(clamping: keyframeBytes), UInt32(clamping: fixedFPS))
    }
}
