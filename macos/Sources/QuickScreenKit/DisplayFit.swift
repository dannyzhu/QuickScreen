import Foundation

/// A receiver output in its current orientation. Never derive this from window bounds.
public struct DisplayTarget: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let width, height, logicalWidth, logicalHeight, hz: Int

    public init(id: String, width: Int, height: Int, logicalWidth: Int, logicalHeight: Int, hz: Int) {
        self.id = id
        self.width = width
        self.height = height
        self.logicalWidth = logicalWidth
        self.logicalHeight = logicalHeight
        self.hz = hz
    }

    public init?(hint: String) {
        let parts = hint.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, let hz = Int(parts[1]) else { return nil }
        let dims = parts[0].split(separator: "x", omittingEmptySubsequences: false)
        guard dims.count == 2, let w = Int(dims[0]), let h = Int(dims[1]) else { return nil }
        self.init(id: "", width: w, height: h, logicalWidth: w, logicalHeight: h, hz: hz)
        guard fit() != nil else { return nil }
    }

    // Bound untrusted monitor metadata independently of the peer's codec limits.
    public static let pixelLimit = DeviceResolutionSpec(width: 8192, height: 4320)

    public func fit(cap: DeviceResolutionSpec = Self.pixelLimit,
                    shortEdge: Int = 0, scalePercent: Int = 0) -> DesktopFit? {
        guard (240...32768).contains(width), (240...32768).contains(height),
              (1...1000).contains(hz), shortEdge == 0 || (240...4320).contains(shortEdge) else { return nil }
        let long = max(width, height), short = min(width, height)
        let maxLong = min(cap.width, shortEdge == 0 ? Self.pixelLimit.width : 3840)
        let maxShort = min(cap.height, shortEdge == 0 ? Self.pixelLimit.height : shortEdge)
        let scale = min(1, Double(maxLong) / Double(long), Double(maxShort) / Double(short))
        func even(_ size: Int) -> Int {
            min(Int((Double(size) * scale / 2).rounded()) * 2,
                min(size, size == long ? maxLong : maxShort) & ~1)
        }
        let w = even(width), h = even(height)
        guard min(w,h) >= 240 else { return nil }
        let auto = min(Double(w) / Double(max(1, logicalWidth)), Double(h) / Double(max(1, logicalHeight)))
        let requested = scalePercent == 0 ? auto : Double(scalePercent) / 100
        let factor = max(1, min(2, requested, Double(min(w,h)) / 540))
        return DesktopFit(width: w, height: h, hz: min(hz, cap.refreshRateHz, 60),
                          logicalWidth: Int((Double(w) / factor).rounded()),
                          logicalHeight: Int((Double(h) / factor).rounded()))
    }
}

public struct DisplayState: Codable, Hashable, Sendable {
    public let current: DisplayTarget?
    public let choices: [DisplayTarget]
    public init(current: DisplayTarget?, choices: [DisplayTarget] = []) {
        self.current = current
        self.choices = choices
    }
}

public struct DesktopFit: Sendable, Hashable {
    public let width, height, hz, logicalWidth, logicalHeight: Int
    public var preset: VirtualDisplayPreset { .matched(self) }
}
