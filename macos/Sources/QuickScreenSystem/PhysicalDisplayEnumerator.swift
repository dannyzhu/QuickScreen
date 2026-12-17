import AppKit
import CoreGraphics
import Foundation
import QuickScreenKit

public enum PhysicalDisplayEnumerator {
    public static func isQuickScreenVirtualDisplay(vendorID: UInt32, productID: UInt32) -> Bool {
        vendorID == VirtualDisplayConfiguration.defaultVendorID &&
        productID == VirtualDisplayConfiguration.defaultProductID
    }

    public static func activeDisplays() -> [PhysicalDisplayInfo] {
        var displayCount: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return []
        }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetOnlineDisplayList(displayCount, &displayIDs, &displayCount) == .success else {
            return []
        }

        let mainID = CGMainDisplayID()
        let screensByID: [CGDirectDisplayID: String] = MainActor.assumeIsolatedIfPossible {
            var map: [CGDirectDisplayID: String] = [:]
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    map[num.uint32Value] = screen.localizedName
                }
            }
            return map
        }

        let physicalDisplayIDs = displayIDs.prefix(Int(displayCount)).filter { id in
            CGDisplayIsOnline(id) != 0 &&
            !isQuickScreenVirtualDisplay(
                vendorID: CGDisplayVendorNumber(id),
                productID: CGDisplayModelNumber(id)
            )
        }

        return physicalDisplayIDs.enumerated().map { idx, id in
            let width = CGDisplayPixelsWide(id)
            let height = CGDisplayPixelsHigh(id)
            let mode = CGDisplayCopyDisplayMode(id)
            let pixelWidth = mode.map { max(width, $0.pixelWidth) } ?? width
            let pixelHeight = mode.map { max(height, $0.pixelHeight) } ?? height
            let isMain = (id == mainID)
                || (CGDisplayMirrorsDisplay(id) == mainID)
                || (CGDisplayIsBuiltin(id) != 0 && physicalDisplayIDs.count == 1)
            let fallbackName = isMain ? "主显示器" : "外接显示器 \(idx + 1)"
            return PhysicalDisplayInfo(
                id: id,
                name: screensByID[id] ?? fallbackName,
                width: width,
                height: height,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                isMain: isMain
            )
        }
    }
}

public enum SystemPermissionHelper {
    public static func hasScreenCaptureAccess() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestScreenCaptureAccess() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    public static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    public static func openAudioCaptureSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}

private extension MainActor {
    static func assumeIsolatedIfPossible<T: Sendable>(_ operation: @MainActor () -> T) -> T {
        if Thread.isMainThread {
            return MainActor.assumeIsolated(operation)
        } else {
            return DispatchQueue.main.sync {
                MainActor.assumeIsolated(operation)
            }
        }
    }
}
