import AppKit
import CryptoKit
import IOKit.graphics
import QuickScreenKit

/// Monitor names and AppKit handles stay local. Only the anonymous mode crosses Direct.
public struct ReceiverMonitor: Identifiable, Equatable {
    let number: CGDirectDisplayID
    public let name: String
    let frame: CGRect
    public let target: DisplayTarget
    public var id: String { target.id }

    static func bestOverlap(_ window: CGRect?, in monitors: [Self]) -> Self? {
        guard let window else { return nil }
        var result: Self?
        var largest: CGFloat = 0
        for monitor in monitors {
            let rect = monitor.frame.intersection(window)
            if rect.width * rect.height > largest {
                largest = rect.width * rect.height
                result = monitor
            }
        }
        return result
    }
}

struct ReceiverDisplayRoute {
    var casting = false { didSet { if !casting { remote = nil } } }
    var preference = "auto" { didSet { if oldValue != preference { remote = nil } } }
    var allowed = false { didSet { if !allowed { remote = nil } } }
    var lastAuto: String?
    private(set) var remote: String?
    private(set) var current: ReceiverMonitor?
    private(set) var monitors: [ReceiverMonitor] = []
    var state: DisplayState {
        DisplayState(current: current?.target, choices: allowed ? monitors.prefix(32).map(\.target) : [])
    }

    mutating func select(_ id: String) -> Bool {
        guard casting, allowed, let screen = monitors.prefix(32).first(where: { $0.id == id }) else { return false }
        remote = id
        current = screen
        return true
    }

    mutating func update(_ monitors: [ReceiverMonitor], window: CGRect?, enteredFullscreen: Bool = false) {
        self.monitors = monitors
        let selected = remote ?? preference
        switch selected {
        case "primary":
            current = monitors.first
        case "auto":
            let previous = monitors.first { $0.id == lastAuto }
            if casting && lastAuto != nil && !enteredFullscreen {
                current = previous
            } else {
                current = ReceiverMonitor.bestOverlap(window, in: monitors) ?? previous ?? monitors.first
                if let current { lastAuto = current.id }
            }
        default:
            current = monitors.first { $0.id == selected }
        }
    }
}

extension ReceiverMonitor {
    @MainActor static func connected() -> [Self] {
        let screens = NSScreen.screens
        let keys = screens.compactMap { screen -> (NSScreen, CGDirectDisplayID, String)? in
            guard let number = (screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value,
                  CGDisplayVendorNumber(number) != VirtualDisplayConfiguration.defaultVendorID,
                  let ref = CGDisplayCreateUUIDFromDisplayID(number) else { return nil }
            let uuid = CFUUIDCreateString(nil, ref.takeRetainedValue()) as String
            return (screen, number, uuid)
        }
        return keys.compactMap { screen, number, uuid in
            // Do not expose EDID, serial numbers, names or system display UUIDs.
            // Ambiguous duplicate devices must be reselected when handles change.
            let duplicate = keys.contains { $0.1 != number && $0.2 == uuid }
            let key = "QuickScreen.output." + uuid + (duplicate ? ".\(number)" : "")
            let id = SHA256.hash(data: Data(key.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
            let logical = screen.frame.size
            let mode = CGDisplayCopyDisplayMode(number)
            let fallback = screen.convertRectToBacking(screen.frame).size
            var width = mode?.pixelWidth ?? Int(fallback.width)
            var height = mode?.pixelHeight ?? Int(fallback.height)
            // Scaled Retina modes may render a larger framebuffer than the panel.
            // Prefer the native timing for these, but preserve explicit 1:1 output modes.
            if width > Int(logical.width), let mode, mode.ioFlags & UInt32(kDisplayModeNativeFlag) == 0 {
                let options = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
                if let modes = CGDisplayCopyAllDisplayModes(number, options) as? [CGDisplayMode],
                   let native = modes.first(where: { $0.ioFlags & UInt32(kDisplayModeNativeFlag) != 0 }) {
                    width = native.pixelWidth
                    height = native.pixelHeight
                }
            }
            if (logical.width < logical.height) != (width < height) { swap(&width, &height) }
            let refresh = Int((mode?.refreshRate ?? 0).rounded())
            let hz = refresh > 0 ? refresh : max(1, screen.maximumFramesPerSecond)
            guard width > 0, height > 0, logical.width > 0, logical.height > 0 else { return nil }
            return Self(number: number, name: screen.localizedName, frame: screen.frame,
                        target: DisplayTarget(id: id, width: width, height: height, logicalWidth: Int(logical.width),
                                              logicalHeight: Int(logical.height), hz: hz))
        }
    }
}
