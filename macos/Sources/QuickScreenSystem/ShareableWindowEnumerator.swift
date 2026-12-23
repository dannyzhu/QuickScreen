import AppKit
import CoreGraphics
import Foundation
import QuickScreenKit
import ScreenCaptureKit

public struct WindowFilterCandidate: Sendable, Equatable {
    public let id: UInt32
    public let title: String
    public let appName: String
    public let bundleIdentifier: String
    public let owningPID: Int32
    public let width: Int
    public let height: Int
    public let windowLayer: Int
    public let isOnScreen: Bool

    public init(
        id: UInt32,
        title: String,
        appName: String,
        bundleIdentifier: String,
        owningPID: Int32,
        width: Int,
        height: Int,
        windowLayer: Int,
        isOnScreen: Bool
    ) {
        self.id = id
        self.title = title
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.owningPID = owningPID
        self.width = width
        self.height = height
        self.windowLayer = windowLayer
        self.isOnScreen = isOnScreen
    }
}

public enum ShareableWindowEnumerator {
    public static let minimumWindowWidth: Int = 120
    public static let minimumWindowHeight: Int = 90

    public static let excludedBundleIdentifiers: Set<String> = [
        "com.apple.dock",
        "com.apple.WindowServer",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver",
        "com.quickscreen.macos",
        "com.quickscreen.macos.debug"
    ]

    public static func filterShareableWindows(_ candidates: [WindowFilterCandidate]) -> [ShareableWindowInfo] {
        candidates
            .filter { candidate in
                guard candidate.windowLayer == 0 else { return false }
                guard candidate.width >= minimumWindowWidth && candidate.height >= minimumWindowHeight else { return false }
                guard !excludedBundleIdentifiers.contains(candidate.bundleIdentifier) else { return false }
                let hasName = !candidate.appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || !candidate.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                return hasName
            }
            .map { candidate in
                ShareableWindowInfo(
                    id: candidate.id,
                    title: candidate.title,
                    appName: candidate.appName,
                    bundleIdentifier: candidate.bundleIdentifier,
                    owningPID: candidate.owningPID,
                    width: candidate.width,
                    height: candidate.height,
                    isOnScreen: candidate.isOnScreen
                )
            }
            .sorted { lhs, rhs in
                if lhs.isOnScreen != rhs.isOnScreen {
                    return lhs.isOnScreen && !rhs.isOnScreen
                }
                let appOrder = lhs.appName.localizedStandardCompare(rhs.appName)
                if appOrder != .orderedSame {
                    return appOrder == .orderedAscending
                }
                let titleOrder = lhs.displayTitle.localizedStandardCompare(rhs.displayTitle)
                if titleOrder != .orderedSame {
                    return titleOrder == .orderedAscending
                }
                return lhs.id < rhs.id
            }
    }

    public static func activeWindows() async -> [ShareableWindowInfo] {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let candidates: [WindowFilterCandidate] = content.windows.map { window in
                let app = window.owningApplication
                return WindowFilterCandidate(
                    id: window.windowID,
                    title: window.title ?? "",
                    appName: app?.applicationName ?? "",
                    bundleIdentifier: app?.bundleIdentifier ?? "",
                    owningPID: app?.processID ?? 0,
                    width: Int(window.frame.width.rounded()),
                    height: Int(window.frame.height.rounded()),
                    windowLayer: window.windowLayer,
                    isOnScreen: window.isOnScreen
                )
            }
            return filterShareableWindows(candidates)
        } catch {
            return []
        }
    }

    @MainActor
    public static func appIcon(forPID pid: Int32) -> NSImage? {
        guard pid > 0 else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.icon
    }
}

public enum WindowThumbnailCapturer {
    public static func makeThumbnailConfiguration(width: Int = 320, height: Int = 180) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.scalesToFit = true
        config.showsCursor = false
        return config
    }

    public static func captureThumbnails(
        for windowIDs: [UInt32],
        width: Int = 320,
        height: Int = 180
    ) async -> [UInt32: CGImage] {
        guard !windowIDs.isEmpty else { return [:] }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else {
            return [:]
        }

        var windowsByID: [UInt32: SCWindow] = [:]
        windowsByID.reserveCapacity(content.windows.count)
        for window in content.windows {
            windowsByID[window.windowID] = window
        }

        let config = makeThumbnailConfiguration(width: width, height: height)
        var results: [UInt32: CGImage] = [:]
        for id in windowIDs {
            guard let scWindow = windowsByID[id] else { continue }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) {
                results[id] = image
            }
        }
        return results
    }

    public static func captureThumbnail(
        windowID: UInt32,
        width: Int = 320,
        height: Int = 180
    ) async -> CGImage? {
        let map = await captureThumbnails(for: [windowID], width: width, height: height)
        return map[windowID]
    }
}
