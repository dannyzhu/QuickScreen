import XCTest
@testable import QuickScreenKit
@testable import QuickScreenSystem

final class ShareableWindowEnumeratorTests: XCTestCase {
    func testFilterExcludesSystemChromeNonZeroLayersTinyOverlaysAndSelfApp() {
        let candidates: [WindowFilterCandidate] = [
            // Valid normal app windows
            WindowFilterCandidate(
                id: 101,
                title: "Slides.key",
                appName: "Keynote",
                bundleIdentifier: "com.apple.iWork.Keynote",
                owningPID: 1001,
                width: 1440,
                height: 900,
                windowLayer: 0,
                isOnScreen: true
            ),
            WindowFilterCandidate(
                id: 102,
                title: "Documentation",
                appName: "Safari",
                bundleIdentifier: "com.apple.Safari",
                owningPID: 1002,
                width: 1280,
                height: 800,
                windowLayer: 0,
                isOnScreen: true
            ),
            // Excluded: non-zero window layer (floating HUD / menu)
            WindowFilterCandidate(
                id: 201,
                title: "Floating Palette",
                appName: "Keynote",
                bundleIdentifier: "com.apple.iWork.Keynote",
                owningPID: 1001,
                width: 400,
                height: 300,
                windowLayer: 3,
                isOnScreen: true
            ),
            // Excluded: tiny overlay (< 120x90)
            WindowFilterCandidate(
                id: 202,
                title: "Tooltip",
                appName: "Safari",
                bundleIdentifier: "com.apple.Safari",
                owningPID: 1002,
                width: 119,
                height: 200,
                windowLayer: 0,
                isOnScreen: true
            ),
            WindowFilterCandidate(
                id: 203,
                title: "Status Bar",
                appName: "Safari",
                bundleIdentifier: "com.apple.Safari",
                owningPID: 1002,
                width: 300,
                height: 89,
                windowLayer: 0,
                isOnScreen: true
            ),
            // Excluded: system chrome bundles
            WindowFilterCandidate(id: 301, title: "Dock", appName: "Dock", bundleIdentifier: "com.apple.dock", owningPID: 50, width: 1440, height: 100, windowLayer: 0, isOnScreen: true),
            WindowFilterCandidate(id: 302, title: "Wallpaper", appName: "WindowServer", bundleIdentifier: "com.apple.WindowServer", owningPID: 51, width: 1920, height: 1080, windowLayer: 0, isOnScreen: true),
            WindowFilterCandidate(id: 303, title: "Control Center", appName: "Control Center", bundleIdentifier: "com.apple.controlcenter", owningPID: 52, width: 320, height: 420, windowLayer: 0, isOnScreen: true),
            WindowFilterCandidate(id: 304, title: "Notifications", appName: "Notification Center", bundleIdentifier: "com.apple.notificationcenterui", owningPID: 53, width: 360, height: 500, windowLayer: 0, isOnScreen: true),
            WindowFilterCandidate(id: 305, title: "Menu Extra", appName: "SystemUIServer", bundleIdentifier: "com.apple.systemuiserver", owningPID: 54, width: 300, height: 200, windowLayer: 0, isOnScreen: true),
            // Excluded: QuickScreen itself
            WindowFilterCandidate(id: 306, title: "QuickScreen", appName: "QuickScreen", bundleIdentifier: "com.quickscreen.macos", owningPID: 999, width: 760, height: 520, windowLayer: 0, isOnScreen: true),
            WindowFilterCandidate(id: 307, title: "QuickScreen", appName: "QuickScreen Debug", bundleIdentifier: "com.quickscreen.macos.debug", owningPID: 998, width: 760, height: 520, windowLayer: 0, isOnScreen: true)
        ]

        let filtered = ShareableWindowEnumerator.filterShareableWindows(candidates)
        XCTAssertEqual(filtered.map(\.id), [101, 102])
        XCTAssertEqual(filtered[0].appName, "Keynote")
        XCTAssertEqual(filtered[0].owningPID, 1001)
        XCTAssertEqual(filtered[1].appName, "Safari")
        XCTAssertEqual(filtered[1].owningPID, 1002)
    }

    func testThumbnailConfigurationUsesCrisp320x180ScalesToFit() {
        let cfg = WindowThumbnailCapturer.makeThumbnailConfiguration()
        XCTAssertEqual(cfg.width, 320)
        XCTAssertEqual(cfg.height, 180)
        XCTAssertTrue(cfg.scalesToFit)
        XCTAssertFalse(cfg.showsCursor)
    }
}
