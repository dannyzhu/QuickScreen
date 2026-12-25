import AppKit
import AVFoundation
import CoreImage
import Observation
@testable import QuickScreenSystem
import XCTest

@MainActor
final class ReceiverWindowTests: XCTestCase {
    func testReceiverSleepProtection() {
        let both: ProcessInfo.ActivityOptions = [.idleDisplaySleepDisabled, .idleSystemSleepDisabled]
        for option in [false, true] {
            XCTAssertEqual(ReceiverWindow.sleepOptions(visible: true, fullscreen: true, keepScreenOn: option), both)
            XCTAssertEqual(ReceiverWindow.sleepOptions(visible: true, fullscreen: false, keepScreenOn: option), option ? both : [])
            XCTAssertEqual(ReceiverWindow.sleepOptions(visible: false, fullscreen: true, keepScreenOn: option), [])
        }
    }

    func testFullscreenCursorTracksInactivityAndCleansUp() async throws {
        var changes: [Bool] = []
        let cursor = ReceiverCursor(canHide: { true }, setHidden: { changes.append($0) })
        XCTAssertEqual(ReceiverCursor.delay, 5)
        cursor.arm()
        try await Task.sleep(for: .seconds(1))
        cursor.arm()
        try await Task.sleep(for: .milliseconds(4200))
        XCTAssertTrue(changes.isEmpty, "the first timeout must be superseded by pointer motion")
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(changes, [true])
        cursor.arm()
        XCTAssertEqual(changes, [true, false])
        cursor.cancel()

        let otherDisplay = ReceiverCursor(delay: 0.02, canHide: { false }, setHidden: { changes.append($0) })
        otherDisplay.arm()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(changes, [true, false], "never hide the cursor over another display")
        let short = ReceiverCursor(delay: 0.02, canHide: { true }, setHidden: { changes.append($0) })
        short.arm()
        try await Task.sleep(for: .milliseconds(100))
        short.cancel()
        short.cancel()
        XCTAssertEqual(changes, [true, false, true, false])
        short.arm()
        short.cancel()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(changes, [true, false, true, false])
    }

    func testFullscreenCursorTrackingFollowsWindowTransitions() throws {
        let output = ReceiverWindow(present: false)
        output.show(player: nil, fullscreen: false)
        let window = try XCTUnwrap(output.window)
        let entered = Notification(name: NSWindow.didEnterFullScreenNotification, object: window)
        output.windowDidEnterFullScreen(entered)
        XCTAssertTrue(window.acceptsMouseMovedEvents)
        output.standby(name: "Test", code: "", host: "", fullscreen: true, wallpaper: nil)
        XCTAssertTrue(window.acceptsMouseMovedEvents)
        output.windowWillExitFullScreen(Notification(name: NSWindow.willExitFullScreenNotification, object: window))
        XCTAssertFalse(window.acceptsMouseMovedEvents)
        output.windowDidEnterFullScreen(entered)
        output.hide()
        XCTAssertFalse(window.acceptsMouseMovedEvents)
    }

    func testEmptyImmersiveGalleryCyclesBundledPicturesAndRespectsCustomSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let screen = ReceiverWindow(present: false)
        let session = MacReceivingSession(directory: root, display: screen)
        defer { session.stop() }
        var settings = session.service.settings
        settings.showStandby = true
        try session.service.save(settings)
        try session.start(host: "127.0.0.1", port: 0)
        XCTAssertTrue(session.service.wallpaperURLs.isEmpty)
        let photos = screen.standbyWallpaperURLs
        XCTAssertEqual(photos.map(\.lastPathComponent), ["alpine.jpg", "coast.jpg", "dunes.jpg"])
        guard let first = photos.first else { return }
        func expect(_ url: URL) async throws {
            for _ in 0..<80 where screen.currentWallpaper != url { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(screen.currentWallpaper, url)
        }
        for url in photos {
            try await expect(url)
            screen.advanceWallpaper()
        }
        try await expect(first)
        let local = root.appendingPathComponent("local.jpg")
        try FileManager.default.copyItem(at: first, to: local)
        session.wallpaper = local
        try await expect(local)
        session.wallpaper = nil
        try await expect(first)
        settings.template = "classic"
        try session.service.save(settings)
        XCTAssertNil(screen.currentWallpaper)
    }

    func testStreamingWindowIndicatesLoadingUntilFirstPictureAndClearsOnStop() async throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.show(player: AVPlayer(), fullscreen: false)
        let view = try XCTUnwrap(output.window?.contentView)
        let label = try XCTUnwrap(view.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue.contains("正在加载") })
        XCTAssertFalse(label.isHidden)
        let preview = try XCTUnwrap(view.layer?.sublayers?.first { $0.name == "VideoStartupBackground" })
        let player = try XCTUnwrap(view.layer?.sublayers?.first { $0 is AVPlayerLayer })
        XCTAssertGreaterThan(preview.zPosition, player.zPosition)
        XCTAssertNil(preview.contents)
        let icon = try XCTUnwrap(preview.sublayers?.first { $0.name == "AirPlayIcon" })
        let spinner = try XCTUnwrap(preview.sublayers?.first { $0.name == "LoadingSpinner" })
        XCTAssertNotNil(spinner.animation(forKey: "spin"))
        XCTAssertEqual(spinner.sublayers?.count, 8)
        XCTAssertEqual(output.standbyStyle.loadingScalePct, 50)
        for percent in [50, 40, 63, 120] {
            output.standbyStyle.loadingScalePct = percent
            view.layoutSubtreeIfNeeded()
            let size = max(960, view.bounds.width) * 0.0186 * CGFloat(percent) / 100
            XCTAssertEqual(label.font!.pointSize, size, accuracy: 0.01)
            XCTAssertEqual(spinner.bounds.height, size, accuracy: 0.01)
            XCTAssertEqual(spinner.position.y, label.frame.midY, accuracy: 0.5)
            XCTAssertGreaterThan(icon.frame.minY, label.frame.maxY)
        }
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(preview.frame, view.bounds)
        output.hide()
        XCTAssertTrue(label.isHidden)
        XCTAssertNil(spinner.animation(forKey: "spin"))
        XCTAssertNil(preview.superlayer)
        XCTAssertNil(preview.contents)
        output.show(player: nil, fullscreen: false)
        let live = try XCTUnwrap(output.window?.contentView)
        let overlay = try XCTUnwrap(live.layer?.sublayers?.first { $0.name == "VideoStartupBackground" })
        let wheel = try XCTUnwrap(overlay.sublayers?.first { $0.name == "LoadingSpinner" })
        XCTAssertNotNil(wheel.animation(forKey: "spin"))
        XCTAssertTrue(labels(live).contains("正在加载视频…"))
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel), kCVReturnSuccess)
        XCTAssertTrue(output.display(try XCTUnwrap(pixel)))
        XCTAssertNil(overlay.superlayer)
        XCTAssertNil(wheel.animation(forKey: "spin"))
    }

    func testStreamingWindowNeverExposesStandbyPictureDuringLoading() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        try png(width: 240, height: 120).write(to: file)
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.standby(name: "Room A", code: "001-XYZ", host: "", fullscreen: false, wallpaper: file)
        for _ in 0..<80 where output.currentWallpaper == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(output.currentWallpaper, file)
        output.show(player: AVPlayer(), fullscreen: false)
        let view = try XCTUnwrap(output.window?.contentView)
        let background = try XCTUnwrap(view.layer?.sublayers?.first { $0.name == "VideoStartupBackground" })
        XCTAssertNil(background.contents)
        XCTAssertFalse(labels(view).contains("Room A"))
        output.pictureInPicture = true
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(background.frame, view.bounds)
        output.show(player: nil, fullscreen: false)
        XCTAssertNil(background.contents)
        XCTAssertNil(background.superlayer)
    }

    func testStreamingWindowReadsEmbeddedCoverFromCurrentAsset() async throws {
        let media = try LocalMedia()
        defer { media.finish() }
        let encoder = Process()
        encoder.currentDirectoryURL = media.directory
        encoder.executableURL = URL(fileURLWithPath: try XCTUnwrap(["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
            .first(where: FileManager.default.isExecutableFile)))
        try png(width: 640, height: 360).write(to: media.directory.appendingPathComponent("cover.png"))
        encoder.arguments = ["-v", "error", "-i", "media.m3u8", "-i", "cover.png", "-an",
                             "-map", "0:v", "-map", "1:v", "-c", "copy", "-disposition:v:1", "attached_pic", "movie.mp4"]
        try encoder.run()
        encoder.waitUntilExit()
        XCTAssertEqual(encoder.terminationStatus, 0)
        let asset = AVURLAsset(url: media.directory.appendingPathComponent("movie.mp4"))
        let artwork = await ReceiverMedia.artwork(in: asset)
        XCTAssertEqual(artwork?.width, 640)
        XCTAssertEqual(artwork?.height, 360)
    }

    /// Optional interactive smoke test. Only the synthetic receiver window is shown.
    func testNativeFullscreenPresentationKeepsOneSpace() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QS_RECEIVER_SPACE"] == "1")
        // Unattended runs wait for an idle desktop. Interactive runs are
        // explicitly requested by the person using this display.
        for event: CGEventType in [.keyDown, .mouseMoved, .leftMouseDown, .scrollWheel]
            where ProcessInfo.processInfo.environment["QS_RECEIVER_SPACE_INTERACTIVE"] != "1" {
            try XCTSkipUnless(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: event) > 60,
                              "Desktop is in use")
        }
        let output = ReceiverWindow()
        defer { output.hide() }
        func standby(_ fullscreen: Bool) {
            output.standby(name: "QuickScreen", code: "", host: "", fullscreen: fullscreen, wallpaper: nil)
        }
        standby(false)
        XCTAssertTrue(output.preventingSleep)
        output.standbyStyle.keepScreenOn = false
        XCTAssertFalse(output.preventingSleep)
        output.standbyStyle.keepScreenOn = true
        XCTAssertTrue(output.preventingSleep)
        let window = try XCTUnwrap(output.window)
        // SwiftPM runs XCTest without NSApplication.run(). Dispatch the
        // window-server events that complete AppKit's Space animations.
        let pump = Task { @MainActor in
            while !Task.isCancelled {
                while let event = NSApp.nextEvent(matching:.any, until:.distantPast, inMode:.default, dequeue:true) {
                    NSApp.sendEvent(event)
                }
                try? await Task.sleep(for:.milliseconds(10))
            }
        }
        defer { pump.cancel() }
        let entered = expectation(forNotification: NSWindow.didEnterFullScreenNotification, object: window)
        try clickSurface(window, count: 2)
        await fulfillment(of: [entered], timeout: 4)
        guard window.styleMask.contains(.fullScreen) else { return XCTFail("No native full-screen Space") }
        XCTAssertTrue(window.acceptsMouseMovedEvents)
        output.standbyStyle.keepScreenOn = false
        XCTAssertTrue(output.preventingSleep)
        output.show(player: nil, fullscreen: true)
        XCTAssertTrue(output.preventingSleep)
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel), kCVReturnSuccess)
        let image = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(image, [])
        memset(CVPixelBufferGetBaseAddress(image)!, 48, CVPixelBufferGetBytesPerRow(image) * 360)
        CVPixelBufferUnlockBaseAddress(image, [])
        output.display(image)
        output.debugText = ReceiverHUD.text(Array(repeating: "测试", count: 13))
        try await Task.sleep(for: .milliseconds(300))
        let content = try XCTUnwrap(window.contentView)
        let panel = try XCTUnwrap(content.subviews.compactMap { $0 as? ReceiverHUD }.first)
        XCTAssertFalse(panel.isHidden)
        XCTAssertTrue(content.bounds.contains(panel.frame))
        // The same 70% HUD scale applies in a native full-screen Space.
        let fit = min(max(0.75, min(content.bounds.width / 960, content.bounds.height / 540)),
                      content.bounds.width / 576, content.bounds.height / (panel.bounds.height + 32))
        XCTAssertGreaterThan(panel.bounds.height, 0)
        XCTAssertEqual(panel.frame.height, panel.bounds.height * fit * 0.70, accuracy: 0.5)
        XCTAssertTrue(output.window === window)
        XCTAssertTrue(window.styleMask.contains(.fullScreen))
        XCTAssertEqual(output.pictureSize?.width, 640)
        standby(true)
        XCTAssertTrue(panel.isHidden)
        XCTAssertTrue(output.debugText.isEmpty)
        XCTAssertTrue(window.styleMask.contains(.fullScreen))
        XCTAssertTrue(output.window === window)
        XCTAssertNil(output.pictureSize)
        let exited = expectation(forNotification: NSWindow.didExitFullScreenNotification, object: window)
        try clickSurface(window, count: 2)
        await fulfillment(of: [exited], timeout: 4)
        XCTAssertFalse(window.styleMask.contains(.fullScreen))
        XCTAssertFalse(window.acceptsMouseMovedEvents)
        XCTAssertFalse(output.preventingSleep)
        try await verifyMovieTransitions(output, window:window)
        output.hide()
        XCTAssertFalse(output.preventingSleep)
    }

    func testWindowLifecycleAndScreenLossNotifyMenuObservers() throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        let shown = expectation(description: "window created")
        let removed = expectation(description: "window closed")
        let lost = expectation(description: "screen detached")
        withObservationTracking { _ = output.window } onChange: { shown.fulfill() }
        output.show(player: nil, fullscreen: false)
        withObservationTracking { _ = output.window } onChange: { removed.fulfill() }
        withObservationTracking { _ = output.screenUnavailable } onChange: { lost.fulfill() }
        output.screenID = UInt32.max
        wait(for: [shown, removed, lost], timeout: 0.2)
    }

    private func labels(_ view: NSView) -> [String] {
        if let field = view as? NSTextField { return [field.stringValue] }
        return view.subviews.flatMap { labels($0) }
    }

    private func png(width: Int, height: Int, brightness: UInt8 = 144) throws -> Data {
        let image = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        memset(image.bitmapData!, Int32(brightness), image.bytesPerRow * height)
        return try XCTUnwrap(image.representation(using: .png, properties: [:]))
    }

    func testWallpaperHEICResizesAndToneMapsOnSettingsChange() async throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".heic")
        defer { try? FileManager.default.removeItem(at: url) }
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let color = try XCTUnwrap(CIColor(red: 2.0, green: 0.2, blue: 0.4, colorSpace: space))
        let image = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 4096, height: 256))
        let pq = try XCTUnwrap(CGColorSpace(name: CGColorSpace.itur_2100_PQ))
        do { try CIContext().writeHEIF10Representation(of: image, to: url, colorSpace: pq) }
        catch { throw XCTSkip("HEIF10 fixture encoding unavailable") }
        output.standby(name: "Room", code: "", host: "", fullscreen: false, wallpaper: url)
        let window = try XCTUnwrap(output.window)
        func picture() -> CGImage? {
            let contents = window.contentView?.layer?.sublayers?.first { $0.name == "WallpaperSurface" }?.sublayers?.last?.contents
            guard let contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return nil }
            return (contents as! CGImage)
        }
        for _ in 0..<150 where picture() == nil { try await Task.sleep(for: .milliseconds(20)) }
        let full = try XCTUnwrap(picture())
        XCTAssertEqual(full.width, 3840)
        if (window.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1 {
            XCTAssertGreaterThan(full.bitsPerComponent, 8)
            if #available(macOS 15, *) { XCTAssertGreaterThan(full.contentHeadroom, 1) }
        }
        output.wallpaper4K = false
        output.wallpaperHDR = false
        for _ in 0..<150 where picture()?.width != 1920 { try await Task.sleep(for: .milliseconds(20)) }
        let limited = try XCTUnwrap(picture())
        XCTAssertEqual(limited.width, 1920)
        if #available(macOS 15, *) { XCTAssertLessThanOrEqual(limited.contentHeadroom, 1) }
        XCTAssertEqual(output.currentWallpaper, url)
    }

    func testStandbyLogoClockDateAndGuideCanBeChangedIndependently() async throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        let logo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        try png(width: 128, height: 64).write(to: logo)
        defer { try? FileManager.default.removeItem(at: logo) }
        output.standbyTemplate = "meeting"
        output.standby(name: "Room", code: "003-XYZ", host: "", fullscreen: true, wallpaper: nil)
        let page = try XCTUnwrap(output.window?.contentView)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年MM月dd日 · EEEE"
        let date = formatter.string(from: Date())
        XCTAssertTrue(labels(page).contains(date))
        XCTAssertTrue(labels(page).contains("投屏到「Room」"))
        output.standbyClock = false
        output.standbyGuide = false
        XCTAssertFalse(labels(page).joined().contains(":"))
        XCTAssertFalse(labels(page).contains("投屏到「Room」"))
        XCTAssertTrue(labels(page).contains(date))
        output.standbyDate = false
        output.standbyClock = true
        XCTAssertFalse(labels(page).contains(date))
        XCTAssertTrue(labels(page).joined().contains(":"))
        output.standbyLogo = logo
        let image = try XCTUnwrap(page.subviews.compactMap { $0 as? NSImageView }.first)
        for _ in 0..<60 where image.image == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(image.image)
        output.standbyLogo = URL(string: "https://example.invalid/logo.png")
        XCTAssertNil(image.image)
        XCTAssertTrue(labels(page).contains("QuickScreen"))
    }

    func testSyntheticStandbyRendersInAllLayouts() async throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        var style = MacReceiver.Settings()
        style.companyName = "QuickScreen"
        style.welcomeNotice = "支持 iPhone 屏幕镜像或使用 QuickScreen 桌面端无线扩展副屏"
        style.oledPixelShift = false
        output.standbyStyle = style
        output.standbyAirPlay = true
        output.standbyManagementURL = URL(string: "http://192.168.1.22:9980/guide")
        output.standby(name: "杭州 · 会议室 01", code: "001-XYZ", host: "192.168.1.22:9870", fullscreen: false, wallpaper: nil)
        let window = try XCTUnwrap(output.window)
        window.setContentSize(NSSize(width: 960, height: 540))
        let page = try XCTUnwrap(window.contentView)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let fixture = try XCTUnwrap(CGContext(data: nil, width: 1280, height: 720, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let colors = [NSColor.systemIndigo, .systemTeal, .systemOrange].map { $0.cgColor }
        let gradient = try XCTUnwrap(CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil))
        fixture.drawLinearGradient(gradient, start: CGPoint(x: 640, y: 720), end: CGPoint(x: 640, y: 0), options: [])
        fixture.setFillColor(NSColor.white.withAlphaComponent(0.8).cgColor)
        fixture.fillEllipse(in: CGRect(x: 325, y: 235, width: 170, height: 170))
        for i in 0..<5 {
            fixture.setFillColor(NSColor.black.withAlphaComponent(0.33).cgColor)
            fixture.beginPath()
            fixture.move(to: .zero)
            for x in stride(from: 0, through: 1280, by: 4) {
                let y = 225 - 35 * CGFloat(i) + 72 * sin(CGFloat(x) / 160 + CGFloat(i))
                fixture.addLine(to: CGPoint(x: CGFloat(x), y: y))
            }
            fixture.addLine(to: CGPoint(x: 1280, y: 0))
            fixture.fillPath()
        }
        let art = NSBitmapImageRep(cgImage: try XCTUnwrap(fixture.makeImage()))
        try XCTUnwrap(art.representation(using: .png, properties: [:])).write(to: file)
        var layouts = ["split", "immersive", "guide", "split-poster", "immersive-poster"]
        if ProcessInfo.processInfo.environment["QS_RECEIVER_RENDER"] != nil {
            layouts += ReceiverMedia.landscapePhotos.map { "immersive-" + $0.deletingPathExtension().lastPathComponent + "-poster" }
        }
        for layout in layouts {
            output.standbyTemplate = String(layout.prefix { $0 != "-" })
            if layout.hasSuffix("-poster") {
                let asset = ReceiverMedia.landscapePhotos.first {
                    layout == "immersive-" + $0.deletingPathExtension().lastPathComponent + "-poster"
                } ?? file
                output.standbyWallpaperURLs = [asset]
                for _ in 0..<60 where output.currentWallpaper != asset { try await Task.sleep(for: .milliseconds(20)) }
                XCTAssertEqual(output.currentWallpaper, asset)
            }
            page.layoutSubtreeIfNeeded()
            page.displayIfNeeded()
            let poster = try XCTUnwrap(page.layer?.sublayers?.first { $0.name == "WallpaperSurface" })
            XCTAssertEqual(!poster.isHidden, layout.hasSuffix("-poster"))
            if !poster.isHidden { XCTAssertEqual(poster.frame == page.bounds, layout.hasPrefix("immersive")) }
            guard let directory = ProcessInfo.processInfo.environment["QS_RECEIVER_RENDER"] else { continue }
            let context = try XCTUnwrap(CGContext(data: nil, width: 1920, height: 1080, bitsPerComponent: 8,
                bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.scaleBy(x: 2, y: 2)
            page.layer?.render(in: context)
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            for child in page.subviews where !child.isHidden {
                context.saveGState()
                context.translateBy(x: child.frame.minX, y: child.frame.minY)
                child.displayIgnoringOpacity(child.bounds, in: graphics)
                context.restoreGState()
            }
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
            let bytes = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let url = URL(fileURLWithPath: directory).appendingPathComponent(layout + ".png")
            try bytes.write(to: url)
        }
    }

    func testOnlyThePublicReceiverGuideCanAppearAsQR() throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.standby(name: "Room", code: "001-XYZ", host: "192.168.1.22:9870", fullscreen: true, wallpaper: nil)
        let page = try XCTUnwrap(output.window?.contentView)
        let root = "http://192.168.1.22:9980"
        output.standbyManagementURL = URL(string: root + "/guide")
        XCTAssertTrue(labels(page).contains("手机扫码查看投屏指引"))
        let layer = try XCTUnwrap(page.layer?.sublayers?.first { $0.name == "GuideQR" })
        XCTAssertNotNil(layer.contents)
        XCTAssertFalse(layer.isHidden)
        XCTAssertEqual(layer.frame.width, 30, accuracy: 1)
        output.standbyStyle.qrShowText = false
        XCTAssertFalse(labels(page).contains("手机扫码查看投屏指引"))
        XCTAssertFalse(layer.isHidden)
        output.standbyStyle.hideStandbyQr = true
        XCTAssertTrue(layer.isHidden)
        output.standbyStyle.hideStandbyQr = false
        for unsafe in ["/", "/guide#secret", "/guide?token=secret", "/admin", "/guide/private"] {
            output.standbyManagementURL = URL(string: root + unsafe)
            XCTAssertTrue(layer.isHidden)
            XCTAssertNil(layer.contents)
            XCTAssertFalse(labels(page).joined().contains("secret"))
        }
    }

    func testAutoThemeUsesActiveWallpaperRightRegionAndHonorsForcedDark() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        try png(width: 120, height: 80, brightness: 255).write(to: file)
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.standbyStyle.template = "minimal"
        output.standbyStyle.cardTheme = "auto"
        output.standby(name: "Room", code: "", host: "", fullscreen: true, wallpaper: file)
        for _ in 0..<60 where output.currentWallpaper == nil { try await Task.sleep(for: .milliseconds(20)) }
        let screen = try XCTUnwrap(output.window?.contentView)
        let label = try XCTUnwrap(screen.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Room" })
        XCTAssertLessThan(try XCTUnwrap(label.textColor?.usingColorSpace(.sRGB)).redComponent, 0.15)
        output.standbyStyle.cardTheme = "dark"
        XCTAssertGreaterThan(try XCTUnwrap(label.textColor?.usingColorSpace(.sRGB)).redComponent, 0.90)
    }

    func testUploadedWallpaperOrderAndContainModeOverrideFolder() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = ["z", "a", "m"].map { dir.appendingPathComponent($0 + ".png") }
        for file in files { try png(width: 128, height: 64).write(to: file) }
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.standbyStyle.fitMode = "contain"
        output.standbyWallpaperURLs = [files[0], files[2]]
        output.standby(name: "Room", code: "", host: "", fullscreen: true, wallpaper: dir)
        let view = try XCTUnwrap(output.window?.contentView)
        for expected in [files[0], files[2], files[0]] {
            for _ in 0..<60 where output.currentWallpaper != expected { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertEqual(output.currentWallpaper, expected)
            let frame = try XCTUnwrap(view.layer?.sublayers?.first { $0.name == "WallpaperSurface" })
            XCTAssertEqual(frame.sublayers?.last?.contentsGravity, .resizeAspect)
            output.advanceWallpaper()
        }
        output.standbyWallpaperURLs = []
        for _ in 0..<60 where output.currentWallpaper?.lastPathComponent != files[1].lastPathComponent { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(output.currentWallpaper?.lastPathComponent, files[1].lastPathComponent)
    }

    func testAndroidTVGuideAndBrandCardMatchConfiguredMetricsAndPrivacy() throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        var style = MacReceiver.Settings()
        style.companyName = "QuickScreen"
        style.panelWidthPct = 38
        style.panelMarginLeftDp = 24
        style.panelMarginTopDp = 32
        style.panelMarginBottomDp = 32
        style.panelMarginRightDp = 32
        style.cardTheme = "light"
        style.infoAlign = "center"
        style.clock24h = false
        style.showWifiHint = false
        style.wifiSsid = "network-private"
        style.wifiPassword = "never-expose"
        style.welcomeNotice = "欢迎使用会议室"
        output.standbyStyle = style
        output.standbyAirPlay = true
        output.standby(name: "杭州 · 会议室 01", code: "001-XYZ", host: "192.168.1.22:9870", fullscreen: true, wallpaper: nil)
        let view = try XCTUnwrap(output.window?.contentView)
        view.layoutSubtreeIfNeeded()
        let text = labels(view).joined(separator: " | ")
        for item in ["快速投屏指引", "连接到「杭州 · 会议室 01」", "电脑快连码  001-XYZ",
                     "IP 地址  192.168.1.22:9870", "TV", "欢迎使用会议室", "AirPlay", "Direct:9870"] {
            XCTAssertTrue(text.contains(item), item)
        }
        for item in ["never-expose", "network-private", "扫码配置大屏"] { XCTAssertFalse(text.contains(item)) }
        let panel = try XCTUnwrap(view.layer?.sublayers?.first { $0.name == "BrandInfoPanel" })
        let unit = min(view.bounds.width / 960, view.bounds.height / 540)
        XCTAssertEqual(panel.frame.width, view.bounds.width * 0.38 - 56 * unit, accuracy: 1)
        XCTAssertEqual(panel.frame.height, view.bounds.height - 64 * unit, accuracy: 1)
        XCTAssertEqual(panel.cornerRadius, 24 * unit, accuracy: 0.5)
        let label = try XCTUnwrap(view.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "QuickScreen" })
        XCTAssertEqual(label.alignment, .center)
        XCTAssertLessThan(try XCTUnwrap(label.textColor?.usingColorSpace(.sRGB)).redComponent, 0.15)
        style.showQuickCode = false
        output.standbyStyle = style
        XCTAssertFalse(labels(view).joined().contains("001-XYZ"))
    }

    func testStandbyFooterUsesScreenModeAcrossResizesAndOnlyListsActiveServices() throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.standby(name: "Lab", code: "123-XYZ", host: "127.0.0.1:9912", fullscreen: false, wallpaper: nil)
        let window = try XCTUnwrap(output.window)
        let page = try XCTUnwrap(window.contentView)
        func field(_ key: String) throws -> String {
            page.layoutSubtreeIfNeeded()
            return try XCTUnwrap(page.subviews.compactMap { $0 as? NSTextField }.first {
                $0.identifier?.rawValue == key && !$0.isHidden
            }).stringValue
        }
        let summary = try field("display")
        let mode = ReceiverSystemMetrics().lines(window: window, host: "")[0].components(separatedBy: " (UI ")[0]
        XCTAssertTrue(summary.hasPrefix(mode + " · "), summary)
        XCTAssertTrue(summary.contains("Hz"))
        XCTAssertFalse(summary.contains("127.0.0.1"))
        XCTAssertTrue(try field("engine").hasSuffix(" · Direct:9912"))
        XCTAssertFalse(try field("engine").contains("AirPlay"))
        window.setContentSize(NSSize(width: 688, height: 410))
        XCTAssertEqual(try field("display"), summary)
        output.standbyAirPlay = true
        XCTAssertTrue(try field("engine").hasSuffix(" · AirPlay · Direct:9912"))
        output.standby(name: "Lab", code: "", host: "", fullscreen: false, wallpaper: nil)
        XCTAssertTrue(try field("display").hasSuffix(" · 网络未连接"))
        XCTAssertFalse(try field("engine").contains("Direct:"))
    }

    func testCompactPanelKeepsRoomCodePINAndVersionWithinBounds() async throws {
        let logo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: logo) }
        try png(width: 128, height: 64).write(to: logo)
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        var style = MacReceiver.Settings()
        style.panelMarginTopDp = 96
        style.panelMarginBottomDp = 96
        style.panelWidthPct = 24
        style.logoHeightDp = 160
        style.titleFontSizeSp = 64
        style.timeFontSizeSp = 96
        style.dateFontSizeSp = 32
        style.roomFontSizeSp = 48
        style.companyName = "QuickScreen"
        output.standbyStyle = style
        output.standbyLogo = logo
        output.standbyPIN = "5123"
        output.standby(name: "Room", code: "001-ABC", host: "192.168.1.22:9870", fullscreen: false, wallpaper: nil)
        let page = try XCTUnwrap(output.window?.contentView)
        let badge = try XCTUnwrap(page.subviews.compactMap { $0 as? NSImageView }.first)
        for _ in 0..<50 where badge.image == nil { try await Task.sleep(for: .milliseconds(20)) }
        page.layoutSubtreeIfNeeded()
        let panel = try XCTUnwrap(page.layer?.sublayers?.first { $0.name == "BrandInfoPanel" })
        var previous = panel.frame.maxY
        for key in ["discoveryName", "quick", "address", "pin", "display", "engine"] {
            let field = try XCTUnwrap(page.subviews.first { $0.identifier?.rawValue == key && !$0.isHidden }, key)
            XCTAssertTrue(panel.frame.contains(field.frame), key)
            XCTAssertLessThanOrEqual(field.frame.maxY, previous + 1, key)
            previous = field.frame.minY
        }
    }

    func testAndroidTemplatesChangeInPlaceAndGuideOnlyOffersEnabledRoutes() throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.standby(name: "Room A", code: "001-XYZ", host: "192.168.0.2", fullscreen: true, wallpaper: nil)
        let window = try XCTUnwrap(output.window)
        let page = try XCTUnwrap(window.contentView)
        func room() throws -> NSRect {
            page.layoutSubtreeIfNeeded()
            return try XCTUnwrap(page.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Room A" }).frame
        }
        output.standbyTemplate = "split"
        let classic = try room()
        XCTAssertGreaterThan(classic.minX, page.bounds.width * 0.60)
        output.standbyTemplate = "immersive"
        XCTAssertEqual(try room().minX, classic.minX)
        output.standbyTemplate = "guide"
        output.standbyAirPlay = true
        XCTAssertTrue(labels(page).joined().contains("屏幕镜像"))
        output.standbyAirPlay = false
        XCTAssertFalse(labels(page).joined().contains("屏幕镜像中选择"))
        XCTAssertTrue(labels(page).joined().contains("快连码"))
        output.standbyTemplate = "unknown"
        XCTAssertEqual(try room(), classic)
        XCTAssertTrue(output.window === window)
        XCTAssertTrue(window.contentView === page)
    }

    func testSilentModeCreatesNoWindowAndStandbyOnlyPresentsReceiverDetails() throws {
        let output = ReceiverWindow(present: false)
        XCTAssertNil(output.window)
        output.debugText = "previous-session"
        output.standby(name: "Room A", code: "001-XYZ", host: "192.168.0.2", fullscreen: false, wallpaper: nil)
        let window = try XCTUnwrap(output.window)
        XCTAssertFalse(window.isVisible)
        let text = labels(try XCTUnwrap(window.contentView)).joined(separator: " ")
        XCTAssertTrue(text.contains("Room A"))
        XCTAssertTrue(text.contains("001-XYZ"))
        XCTAssertTrue(text.contains("192.168.0.2"))
        XCTAssertFalse(text.contains("previous-session"))
        XCTAssertTrue(text.contains(":"))
        output.hide()
        XCTAssertNil(output.window)
    }

    func testDynamicPINRotatesOnStandbyOnlyAndClearsOnDismissal() throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.standbyPIN = "0283"
        output.standby(name: "Room A", code: "001-XYZ", host: "192.168.0.2", fullscreen: true, wallpaper: nil)
        let page = try XCTUnwrap(output.window?.contentView)
        XCTAssertTrue(labels(page).joined().contains("0283"))
        output.standbyPIN = "unsafe"
        XCTAssertFalse(labels(page).joined().contains("unsafe"))
        XCTAssertFalse(labels(page).joined().contains("0283"))
        output.standbyPIN = "5713"
        XCTAssertTrue(labels(page).joined().contains("5713"))
        output.show(player: AVPlayer(), fullscreen: true)
        XCTAssertFalse(labels(page).joined().contains("5713"))
        XCTAssertFalse(labels(try XCTUnwrap(output.window?.contentView)).joined().contains("5713"))
        output.standbyPIN = nil
        output.standby(name: "Room A", code: "", host: "", fullscreen: true, wallpaper: nil)
        XCTAssertFalse(labels(try XCTUnwrap(output.window?.contentView)).joined().contains("PIN"))
    }

    func testStandbyAndVideoShareOneNativeWindowWithoutStalePixelsOrHUD() throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.standby(name: "Room A", code: "001-XYZ", host: "", fullscreen: true, wallpaper: nil)
        let first = try XCTUnwrap(output.window)
        XCTAssertTrue(first.collectionBehavior.contains(.fullScreenPrimary))
        output.show(player: AVPlayer(), fullscreen: true)
        output.debugText = "1920×1080 · H.264"
        XCTAssertTrue(output.window === first)
        let playback = try XCTUnwrap(first.contentView)
        XCTAssertTrue(labels(playback).contains("1920×1080 · H.264"))
        XCTAssertFalse(labels(playback).contains("Room A"))
        output.standby(name: "Room A", code: "001-XYZ", host: "", fullscreen: true, wallpaper: nil)
        XCTAssertTrue(output.window === first)
        XCTAssertFalse(playback === first.contentView)
        XCTAssertFalse(labels(try XCTUnwrap(first.contentView)).contains("1920×1080 · H.264"))
    }

    func testDirectPixelsOnlyAcceptedWhileShowingAndAreReleasedOnHide() throws {
        let output = ReceiverWindow(present: false)
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_32BGRA,
                                          [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pixel)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer)!, 0, CVPixelBufferGetBytesPerRow(buffer) * 360)
        CVPixelBufferUnlockBaseAddress(buffer, [])
        output.show(player: nil, fullscreen: false)
        output.display(buffer)
        XCTAssertEqual(output.pictureSize, NSSize(width: 640, height: 360))
        output.hide()
        output.display(buffer)
        XCTAssertNil(output.pictureSize)
        XCTAssertNil(output.window)
    }

    func testMiniWindowCanRestoreWithoutEndingCastAndUserCloseStopsOnce() throws {
        let output = ReceiverWindow(present: false)
        var stops = 0
        output.onStop = { stops += 1 }
        output.show(player: nil, fullscreen: false)
        let first = try XCTUnwrap(output.window)
        let size = first.frame.size
        output.aspect = "stretch"
        output.pictureInPicture = true
        XCTAssertLessThan(first.frame.width, size.width)
        XCTAssertTrue(first.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertEqual(first.level, .normal)
        output.alwaysOnTop = true
        XCTAssertEqual(first.level, .floating)
        output.pictureInPicture = false
        XCTAssertEqual(first.frame.size, size)
        XCTAssertTrue(first === output.window)
        XCTAssertEqual(stops, 0)
        first.performClose(nil)
        output.hide()
        XCTAssertEqual(stops, 1)
    }

    func testLostPresentationScreenBlanksInsteadOfMovingToMainDisplay() throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        var losses = 0
        output.onScreenUnavailable = { losses += 1 }
        output.show(player: nil, fullscreen: false)
        output.screenID = UInt32.max
        XCTAssertNil(output.window)
        XCTAssertTrue(output.screenUnavailable)
        XCTAssertEqual(losses, 1)
        output.standby(name: "A", code: "", host: "", fullscreen: false, wallpaper: nil)
        XCTAssertNil(output.window)
        output.screenID = nil
        output.show(player: nil, fullscreen: false)
        XCTAssertNotNil(output.window)
        XCTAssertFalse(output.screenUnavailable)
    }

    func testRightClickControlsAndShortcutOnlyActOnCurrentPresentation() throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        var controls = 0
        output.onControls = { controls += 1 }
        output.show(player: nil, fullscreen: false)
        let window = try XCTUnwrap(output.window)
        let menu = try XCTUnwrap(window.contentView?.menu)
        XCTAssertTrue(menu.items.map(\.title).contains("结束接收"))
        menu.performActionForItem(at: menu.indexOfItem(withTitle: "播放控制"))
        XCTAssertEqual(controls, 1)
        let shortcut = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "k", charactersIgnoringModifiers: "k",
            isARepeat: false, keyCode: 40))
        XCTAssertTrue(window.performKeyEquivalent(with: shortcut))
        XCTAssertEqual(controls, 2)
        output.hide()
        XCTAssertFalse(window.performKeyEquivalent(with: shortcut))
    }

    func testSlideshowSkipsInvalidFilesAndStopsOnIncomingVideo() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bad = folder.appendingPathComponent("00.png")
        let first = folder.appendingPathComponent("01.png")
        let second = folder.appendingPathComponent("02.png")
        try Data([1, 2, 3]).write(to: bad)
        let png = try png(width: 64, height: 64)
        try png.write(to: first)
        try png.write(to: second)
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.standby(name: "A", code: "", host: "", fullscreen: false, wallpaper: folder)
        for _ in 0..<50 where output.currentWallpaper == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(output.currentWallpaper?.lastPathComponent, "01.png")
        output.advanceWallpaper()
        for _ in 0..<50 where output.currentWallpaper?.lastPathComponent != "02.png" { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(output.currentWallpaper?.lastPathComponent, "02.png")
        output.advanceWallpaper()
        output.show(player: nil, fullscreen: false)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(output.currentWallpaper)
    }

    func testPanAndBreathingContinueUntilCrossfadeCompletesAndCanBeDisabled() async throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try png(width: 128, height: 64).write(to: folder.appendingPathComponent("01.png"))
        try png(width: 64, height: 128).write(to: folder.appendingPathComponent("02.png"))
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.wallpaperMotion = "pan"
        output.standby(name: "Room", code: "", host: "", fullscreen: false, wallpaper: folder)
        let canvas = try XCTUnwrap(output.window?.contentView?.layer)
        func imageLayer() throws -> CALayer {
            try XCTUnwrap(canvas.sublayers?.first { $0.name == "WallpaperSurface" }?.sublayers?.last)
        }
        for _ in 0..<60 where output.currentWallpaper == nil { try await Task.sleep(for: .milliseconds(20)) }
        let old = try imageLayer()
        XCTAssertNotNil(old.animation(forKey: "transform.translation.x"))
        XCTAssertNil(old.animation(forKey: "transform.scale"))
        output.advanceWallpaper()
        for _ in 0..<60 where output.currentWallpaper?.lastPathComponent != "02.png" {
            try await Task.sleep(for: .milliseconds(20))
        }
        let new = try imageLayer()
        XCTAssertFalse(new === old)
        XCTAssertNotNil(new.animation(forKey: "transform.translation.y"))
        XCTAssertNotNil(new.animation(forKey: "crossfade"))
        XCTAssertNotNil(old.animation(forKey: "transform.translation.x"))
        output.wallpaperMotion = "breathe"
        XCTAssertNotNil(new.animation(forKey: "transform.scale"))
        XCTAssertNil(new.animation(forKey: "transform.translation.y"))
        output.wallpaperMotion = "none"
        XCTAssertNil(new.animation(forKey: "transform.scale"))
        XCTAssertTrue(CATransform3DIsIdentity(new.transform))
    }

    func testRefreshingStandbySettingsKeepsWallpaperAndClearsRemovedSource() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: file) }
        try png(width: 128, height: 64).write(to: file)
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.standby(name: "Room", code: "", host: "", fullscreen: true, wallpaper: file)
        for _ in 0..<60 where output.currentWallpaper == nil { try await Task.sleep(for: .milliseconds(20)) }
        let page = try XCTUnwrap(output.window?.contentView)
        let layer = try XCTUnwrap(page.layer?.sublayers?.first { $0.name == "WallpaperSurface" })
        output.standbyTemplate = "minimal"
        output.standby(name: "Room B", code: "123", host: "", fullscreen: true, wallpaper: file)
        XCTAssertTrue(output.window?.contentView === page)
        XCTAssertTrue(labels(page).contains("Room B"))
        XCTAssertTrue(labels(page).joined().contains("123"))
        XCTAssertEqual(output.currentWallpaper, file)
        XCTAssertTrue(page.layer?.sublayers?.contains(layer) == true)
        output.standby(name: "Room B", code: "123", host: "", fullscreen: true, wallpaper: nil)
        XCTAssertNil(output.currentWallpaper)
        XCTAssertFalse(output.window?.contentView?.layer?.sublayers?.contains(layer) == true)
    }
}

extension ReceiverWindowTests {
    func testCastingHUDRemainsVisibleAboveDirectAndPlayerVideo() throws {
        let output = ReceiverWindow(present:false)
        defer { output.hide() }
        for player in [nil, AVPlayer()] {
            output.show(player:player, fullscreen:false)
            let view = try XCTUnwrap(output.window?.contentView)
            let title = "QuickScreen 性能与链路调试"
            output.debugText = title
            view.layoutSubtreeIfNeeded()
            let labels = view.subviews.compactMap { $0 as? NSTextField }
            let hud = try XCTUnwrap(labels.first { $0.stringValue == title })
            XCTAssertFalse(hud.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(view.bounds.contains(hud.frame))
            XCTAssertLessThan(hud.frame.minX,32)
            let video = try XCTUnwrap(view.layer?.sublayers?.first { $0 is AVPlayerLayer || $0 is AVSampleBufferDisplayLayer })
            XCTAssertGreaterThan(try XCTUnwrap(hud.layer).zPosition,video.zPosition)
            output.debugText = ""
            XCTAssertTrue(hud.isHidden || hud.stringValue.isEmpty)
        }
    }
}

extension ReceiverWindowTests {
    func testCastingHUDFitsAllAndroidRowsAndRendersWithNativeVideo() throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.show(player: AVPlayer(), fullscreen: false, continuousVideo: true)
        let view = try XCTUnwrap(output.window?.contentView)
        output.debugText = """
        QuickScreen 性能与链路调试
        TV分辨: 3840×2160 @ 60 Hz · 窗口 1920×1080 @ 2×
        设备型号: Apple Mac mini · Mac16,10
        系统版本: macOS 15.5 · arm64
        网络与IP: Wi-Fi 5 GHz · 192.0.2.2 · -55 dBm · 866 Mbps
        CPU信息: Apple M4 · 10 核 · 系统 16% · 应用 4% · 热状态正常
        内存信息: 已用 9.5 / 16 GB · 59% · 应用 320 MB
        硬件解码: H.265 · H.264 · VP9 · AV1
        投屏状态: AirPlay 视频直投 · HLS · 播放中
        传入流: VP9 3840×2160 1× | 输出 59.9 fps | 丢帧 +0 / 累计 1 | 缓冲 12.0s
        源→可用: H.264 1080p→1080p · VP9 2160p→2160p
        码率带宽: 码率 18.4 Mbps | 带宽 85.0 Mbps
        质量延迟: 质量 优秀 | RTT — | 抖动 — | 帧处理偏移 —
        传输统计: 请求 12 | 停顿 0 | 接收 42.1 MB
        """
        for (width, fit) in [(384, CGFloat(2) / 3), (960, 1), (1920, 2)] {
            output.window?.setContentSize(NSSize(width: width, height: width*9/16))
            view.layoutSubtreeIfNeeded()
            let hud = try XCTUnwrap(view.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == output.debugText })
            XCTAssertTrue(view.bounds.contains(hud.frame), "\(hud.frame) in \(view.bounds)")
            // Scale the complete panel, including text and row spacing, once
            // after fitting the original layout into the available space.
            XCTAssertEqual(hud.frame.width, 380.8 * fit, accuracy: 0.5)
            XCTAssertEqual(hud.frame.height, hud.bounds.height * fit * 0.70, accuracy: 0.5)
            XCTAssertEqual(hud.convert(NSSize(width: 10, height: 10), to: view).height, 7 * fit, accuracy: 0.02)
            XCTAssertNil(hud.hitTest(NSPoint(x:hud.frame.midX, y:hud.frame.midY)))
            let bitmap = try XCTUnwrap(hud.bitmapImageRepForCachingDisplay(in: hud.bounds))
            hud.cacheDisplay(in: hud.bounds, to: bitmap)
            var brightBands = Set<Int>()
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 2) {
                for x in stride(from: 4, to: bitmap.pixelsWide - 4, by: 3) {
                    if let color = bitmap.colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB),
                       color.alphaComponent > 0.8 && color.greenComponent > 0.65 {
                        brightBands.insert(y * 5 / bitmap.pixelsHigh)
                        break
                    }
                }
            }
            XCTAssertEqual(brightBands.count, 5)
            if width == 960, let file = ProcessInfo.processInfo.environment["QS_HUD_PREVIEW"] {
                try bitmap.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:file))
            }
        }
        output.debugText = ""
        XCTAssertFalse(view.subviews.contains { ($0 as? NSTextField)?.stringValue == "" && !$0.isHidden })
    }
}

extension ReceiverWindowTests {
    func testAirPlayContextMenuTracksCurrentMovieWithoutOpeningController() async throws {
        let clip = try LocalMedia()
        defer { clip.finish() }
        let display = ReceiverWindow(present:false)
        let player = ReceiverPlayer(allowLoopback:true)
        defer { display.hide(); player.stop() }
        player.onStart = { [unowned player] in
            display.showMedia(player, fullscreen:false)
        }
        display.onControls = { XCTFail("Do not open the controller during a movie") }
        let body = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=320x180\nmedia.m3u8\n"
        try Data(body.utf8).write(to:clip.directory.appendingPathComponent("master.m3u8"))
        let port = UInt16(try XCTUnwrap(clip.url.port))
        let url = try XCTUnwrap(URL(string:"http://localhost:\(port)/master.m3u8"))
        XCTAssertTrue(player.playAirPlayPlaylist(url, port:port))
        let window = try XCTUnwrap(display.window)
        let view = try XCTUnwrap(window.contentView)
        let movie = try XCTUnwrap(player.player.currentItem)
        display.debugText = ReceiverHUD.text([])
        window.setFrameOrigin(NSPoint(x:-50000,y:-50000))
        window.orderBack(nil)
        view.layoutSubtreeIfNeeded()
        for _ in 0..<80 where player.heights.isEmpty || player.position < 0.1 || player.mediaMetrics.jitterMS == nil {
            try await Task.sleep(for:.milliseconds(50))
        }
        let event = try XCTUnwrap(NSEvent.mouseEvent(with:.rightMouseDown, location:.zero, modifierFlags:[],
            timestamp:0, windowNumber:window.windowNumber, context:nil, eventNumber:1, clickCount:1, pressure:1))
        let menu = try XCTUnwrap(view.menu(for:event))
        menu.update()
        XCTAssertNil(menu.item(withTitle:"播放控制"))
        XCTAssertNotNil(menu.item(withTitle:"字幕")?.submenu)
        let speeds = try XCTUnwrap(menu.item(withTitle:"播放速度")?.submenu)
        let tracks = try XCTUnwrap(menu.item(withTitle:"视频轨道")?.submenu)
        let chosen = try XCTUnwrap(tracks.item(withTitle:"180p"),"\(player.heights) \(tracks.items.map(\.title))")
        tracks.performActionForItem(at:tracks.index(of:chosen))
        XCTAssertEqual(player.selectedHeight,180)
        let hud = player.mediaHUD(source:"AirPlay")
        XCTAssertTrue(hud[2].contains("手动 180p"),hud[2])
        XCTAssertEqual(display.pictureSize?.height,180)
        XCTAssertNotNil(player.mediaMetrics.jitterMS)
        XCTAssertFalse(hud[4].contains("帧处理偏移 —"),hud[4])
        let overlay = try XCTUnwrap(view.subviews.compactMap { $0 as? ReceiverHUD }.first)
        let surface = try XCTUnwrap(view.layer?.sublayers?.first { $0 is AVSampleBufferDisplayLayer })
        XCTAssertGreaterThan(try XCTUnwrap(overlay.layer).zPosition,surface.zPosition)
        let speed = try XCTUnwrap(speeds.item(withTitle:"1.5×"))
        speeds.performActionForItem(at:speeds.index(of:speed))
        XCTAssertEqual(player.rate,1.5)
        XCTAssertTrue(view.menu(for:event) === menu)
        XCTAssertEqual(menu.item(withTitle:"播放速度")?.submenu?.item(withTitle:"1.5×")?.state,.on)
        XCTAssertTrue(display.window === window && window.contentView === view)
        XCTAssertTrue(player.player.currentItem === movie)
        display.hide()
        XCTAssertTrue(display.debugText.isEmpty)
        XCTAssertTrue(menu.items.isEmpty)
    }
}

extension ReceiverWindowTests {
    func testExitFailureFollowedByDidExitPreservesRequestedPresentation() throws {
        let display = ReceiverWindow(present: false)
        defer { display.hide() }
        display.standby(name: "Test", code: "", host: "", fullscreen: true, wallpaper: nil)
        let window = try XCTUnwrap(display.window)
        let original = window.frame
        // AppKit can report failure and then successful exit when switching from another Space.
        display.windowWillExitFullScreen(Notification(name: NSWindow.willExitFullScreenNotification, object: window))
        display.select(.pip)
        display.windowDidFailToExitFullScreen(window)
        display.windowDidExitFullScreen(Notification(name: NSWindow.didExitFullScreenNotification, object: window))
        XCTAssertTrue(display.pictureInPicture)
        XCTAssertFalse(window.styleMask.contains(.titled))
        XCTAssertEqual(window.frame.size, NSSize(width: 400, height: 225))
        display.select(.window)
        XCTAssertEqual(window.frame, original)
        XCTAssertTrue(window.styleMask.contains(.titled))
    }

    func testDisplayModesUseOneMenuSelectionAndRestoreTheTitledWindow() throws {
        let display = ReceiverWindow(present: false)
        defer { display.hide() }
        for player in [nil, AVPlayer()] {
            display.show(player:player, fullscreen:false)
            let window = try XCTUnwrap(display.window)
            let view = try XCTUnwrap(window.contentView)
            let original = window.frame
            let modes = ["画中画", "窗口", "全屏"]
            func menu() throws -> NSMenu {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with:.rightMouseDown, location:.zero, modifierFlags:[],
                    timestamp:0, windowNumber:window.windowNumber, context:nil, eventNumber:1, clickCount:1, pressure:1))
                return try XCTUnwrap(view.menu(for:event))
            }
            func check(_ title: String) throws {
                let entries = try menu().items.filter { modes.contains($0.title) }
                XCTAssertEqual(entries.map(\.title),modes)
                XCTAssertEqual(entries.filter { $0.state == .on }.map(\.title),[title])
            }
            func choose(_ name: String) throws {
                let m = try menu()
                let item = try XCTUnwrap(m.item(withTitle:name))
                m.performActionForItem(at:m.index(of:item))
                try check(name)
                XCTAssertTrue(display.window === window && window.contentView === view)
            }
            try check("窗口")
            try choose("画中画")
            XCTAssertFalse(window.styleMask.contains(.titled))
            XCTAssertTrue(window.styleMask.contains(.resizable))
            XCTAssertTrue(window.canBecomeKey)
            XCTAssertEqual(window.frame.size, view.bounds.size)
            try choose("画中画")
            try choose("窗口")
            XCTAssertEqual(window.frame,original)
            XCTAssertEqual(window.title,"QuickScreen")
            XCTAssertTrue(window.styleMask.contains([.titled,.closable,.miniaturizable,.resizable]))
            try choose("全屏")
            try choose("窗口")
            XCTAssertEqual(window.frame,original)
            var stops = 0
            display.onStop = { stops += 1 }
            try choose("画中画")
            let active = try menu()
            let end = try XCTUnwrap(active.item(withTitle:"结束接收"))
            active.performActionForItem(at:active.index(of:end))
            XCTAssertEqual(stops,1)
            XCTAssertNil(display.window)
            display.pictureInPicture = false
        }
    }
}

extension ReceiverWindowTests {
    private func verifyMovieTransitions(_ output: ReceiverWindow, window: NSWindow) async throws {
        let media = try LocalMedia(color:"navy")
        defer { media.finish() }
        let player = ReceiverPlayer(allowLoopback:true)
        player.muted = true
        player.play(media.url)
        defer { player.stop() }
        output.showMedia(player, fullscreen:false)
        let movie = try XCTUnwrap(player.player.currentItem)
        let view = try XCTUnwrap(window.contentView)
        for _ in 0..<60 where player.position < 0.1 { try await Task.sleep(for:.milliseconds(50)) }
        let start = player.position
        XCTAssertGreaterThan(start,0)
        let normal = window.frame
        func choose(_ title: String) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with:.rightMouseDown, location:.zero, modifierFlags:[],
                timestamp:0, windowNumber:window.windowNumber, context:nil, eventNumber:1, clickCount:1, pressure:1))
            let menu = try XCTUnwrap(view.menu(for:event))
            let item = try XCTUnwrap(menu.item(withTitle:title))
            menu.performActionForItem(at:menu.index(of:item))
        }
        func transition(_ entering: Bool, action: () throws -> Void) async throws {
            let name = entering ? NSWindow.didEnterFullScreenNotification : NSWindow.didExitFullScreenNotification
            let changed = expectation(forNotification:name, object:window)
            try action()
            await fulfillment(of:[changed],timeout:3)
            XCTAssertEqual(window.styleMask.contains(.fullScreen),entering)
            XCTAssertTrue(window.contentView === view && output.window === window)
            XCTAssertTrue(player.player.currentItem === movie)
        }
        try await transition(true) { try clickSurface(window,count:2) }
        try await transition(false) { try choose("画中画") }
        XCTAssertFalse(window.styleMask.contains(.titled))
        XCTAssertTrue(output.pictureInPicture)
        let mini = window.frame
        XCTAssertEqual(mini.size,view.bounds.size)
        try await transition(true) { try clickSurface(window,count:2) }
        try await transition(false) { try clickSurface(window,count:2) }
        XCTAssertFalse(output.pictureInPicture)
        XCTAssertTrue(window.styleMask.contains(.titled))
        XCTAssertEqual(window.frame,normal)
        XCTAssertGreaterThan(player.position,start+0.5)
        XCTAssertTrue(player.isPlaying)
    }

    private func clickSurface(_ window: NSWindow, count: Int, modifiers: NSEvent.ModifierFlags = []) throws {
        let view = try XCTUnwrap(window.contentView)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with:.leftMouseDown,
            location:view.convert(NSPoint(x:view.bounds.midX,y:view.bounds.midY), to:nil),
            modifierFlags:modifiers, timestamp:0, windowNumber:window.windowNumber, context:nil,
            eventNumber:1, clickCount:count, pressure:1))
        if window.isVisible { window.sendEvent(event) } else { view.mouseDown(with:event) }
    }

    func testReceiverFullscreenAcrossVideoStopAndRestartWithoutStandby() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let display = ReceiverWindow(present: false)
        let session = MacReceivingSession(directory: root, display: display)
        try session.start(host: "127.0.0.1", port: 0)
        defer { session.stop() }
        session.service.onStart?()
        try clickSurface(try XCTUnwrap(display.window), count: 2)
        XCTAssertEqual(display.presentation, .fullscreen)
        session.service.onClear?()
        XCTAssertNil(display.window)
        session.service.onStart?()
        XCTAssertEqual(display.presentation, .fullscreen, "reconnected after sender closed video")
    }

    func testDoubleClickFullscreenSurvivesContentChangesUntilWindowCloses() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let display = ReceiverWindow(present: false)
        let session = MacReceivingSession(directory: root, display: display)
        var config = session.service.settings
        config.showStandby = true
        config.preferredDisplayMode = .window
        try session.service.save(config)
        try session.start(host: "127.0.0.1", port: 0)
        defer { session.stop() }
        let window = try XCTUnwrap(display.window)
        session.service.onStart?()
        display.show(player: nil, fullscreen: false)
        try clickSurface(window, count: 2)
        XCTAssertEqual(display.presentation, .fullscreen)
        session.service.onClear?()
        XCTAssertTrue(display.showingStandby)
        XCTAssertEqual(display.presentation, .fullscreen)
        config.debug = true
        try session.service.save(config)
        XCTAssertEqual(display.presentation, .fullscreen)
        session.service.onStart?()
        XCTAssertEqual(display.presentation, .fullscreen)
        session.service.onClear?()
        XCTAssertTrue(display.window === window)
        display.hide()
        session.refresh()
        XCTAssertNotNil(display.window)
        XCTAssertFalse(display.window === window)
        XCTAssertEqual(display.presentation, .window)
    }

    func testStandbyDoubleClickEntersFullscreenFromWindowOrPiPAndExitsToWindow() throws {
        let output = ReceiverWindow(present: false)
        defer { output.hide() }
        output.standby(name: "Test", code: "", host: "", fullscreen: false, wallpaper: nil)
        let window = try XCTUnwrap(output.window)
        let view = try XCTUnwrap(window.contentView)
        let normal = window.frame
        for start in [MacReceiver.DisplayMode.window, .pip] {
            output.select(start)
            try clickSurface(window, count: 1)
            XCTAssertEqual(output.presentation, start)
            try clickSurface(window, count: 2)
            XCTAssertEqual(output.presentation, .fullscreen)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            XCTAssertEqual(view.menu(for: event)?.item(withTitle: "全屏")?.state, .on)
            try clickSurface(window, count: 2)
            XCTAssertEqual(output.presentation, .window)
            XCTAssertTrue(window.styleMask.contains(.titled))
            XCTAssertEqual(window.frame, normal)
            XCTAssertTrue(window.contentView === view)
        }
    }

    func testVideoDoubleClickExitsToWindowAndRemembersMiniFrameForExplicitPiP() throws {
        let output = ReceiverWindow(present:false)
        defer { output.hide() }
        output.show(player:AVPlayer(), fullscreen:false)
        let window = try XCTUnwrap(output.window)
        let view = try XCTUnwrap(window.contentView)
        let original = window.frame
        func selected() throws -> String? {
            let e = try XCTUnwrap(NSEvent.mouseEvent(with:.rightMouseDown, location:.zero, modifierFlags:[],
                timestamp:0, windowNumber:window.windowNumber, context:nil, eventNumber:1, clickCount:1, pressure:1))
            return view.menu(for:e)?.items.first { $0.state == .on }?.title
        }
        try clickSurface(window,count:1)
        XCTAssertEqual(try selected(),"窗口")
        try clickSurface(window,count:2)
        XCTAssertEqual(try selected(),"全屏")
        try clickSurface(window,count:2)
        XCTAssertEqual(try selected(),"窗口")
        output.pictureInPicture = true
        window.setContentSize(NSSize(width:512,height:288))
        window.setFrameOrigin(NSPoint(x:original.minX+20,y:original.minY+20))
        let mini = window.frame
        try clickSurface(window,count:2)
        XCTAssertEqual(try selected(),"全屏")
        XCTAssertTrue(window.styleMask.contains(.titled))
        try clickSurface(window,count:2)
        XCTAssertEqual(try selected(),"窗口")
        XCTAssertTrue(window.styleMask.contains(.titled))
        XCTAssertEqual(window.frame,original)
        XCTAssertTrue(window.contentView === view)
        output.pictureInPicture = true
        XCTAssertEqual(window.frame,mini)
        window.cancelOperation(nil)
        XCTAssertEqual(try selected(),"窗口")
        XCTAssertEqual(window.frame,original)
    }
}

extension ReceiverWindowTests {
    func testEndCastRestoresCurrentPosterOnFirstLayoutWithoutGuideOrFade() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:dir) }
        let files = ["one.png","two.png"].map { dir.appendingPathComponent($0) }
        for file in files { try png(width:160,height:90).write(to:file) }
        let output = ReceiverWindow(present:false)
        defer { output.hide() }
        output.wallpaperInterval = 0
        output.standbyWallpaperURLs = files
        func standby() {
            output.standby(name:"Room",code:"",host:"",fullscreen:false,wallpaper:nil)
            output.window?.contentView?.layoutSubtreeIfNeeded()
        }
        func layer(_ name: String) throws -> CALayer {
            try XCTUnwrap(output.window?.contentView?.layer?.sublayers?.first { $0.name == name })
        }
        standby()
        XCTAssertTrue(try layer("CastGuideCard").isHidden)
        for _ in 0..<50 where output.currentWallpaper == nil { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertEqual(output.currentWallpaper,files[0])
        XCTAssertNil(try layer("WallpaperSurface").sublayers?.last?.animation(forKey:"crossfade"))
        output.advanceWallpaper()
        for _ in 0..<50 where output.currentWallpaper != files[1] { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertEqual(output.currentWallpaper,files[1])
        for player in [AVPlayer(),nil] {
            output.show(player:player,fullscreen:false)
            output.debugText = "old cast"
            standby()
            XCTAssertEqual(output.currentWallpaper,files[1])
            XCTAssertTrue(try layer("CastGuideCard").isHidden)
            let poster = try layer("WallpaperSurface")
            XCTAssertFalse(poster.isHidden)
            XCTAssertNotNil(poster.sublayers?.last?.contents)
            XCTAssertNil(poster.sublayers?.last?.animation(forKey:"crossfade"))
            XCTAssertTrue(output.debugText.isEmpty)
        }
        output.show(player:nil,fullscreen:false)
        output.standbyWallpaperURLs = []
        standby()
        XCTAssertNil(output.currentWallpaper)
        XCTAssertFalse(try layer("CastGuideCard").isHidden)
    }
}

extension ReceiverWindowTests {
    func testStandbyHUDTracksDebugSwitchAndOnlyShowsReceiverMetrics() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let display = ReceiverWindow(present: false)
        let session = MacReceivingSession(directory: root, display: display)
        defer { session.stop() }
        var settings = session.service.settings
        settings.showStandby = true
        settings.debug = true
        try session.service.save(settings)
        try session.start(host: "127.0.0.1", port: 0)
        let view = try XCTUnwrap(display.window?.contentView)
        view.layoutSubtreeIfNeeded()
        let hud = try XCTUnwrap(view.subviews.compactMap { $0 as? ReceiverHUD }.first)
        XCTAssertFalse(hud.isHidden)
        XCTAssertTrue(view.bounds.contains(hud.frame) && hud.frame.width > 0)
        XCTAssertTrue(hud.stringValue.contains("CPU信息:"))
        XCTAssertTrue(hud.stringValue.contains("投屏状态: 等待投屏"))
        XCTAssertFalse(hud.stringValue.contains("传入流:"))
        let menu = try XCTUnwrap(view.menu)
        let item = try XCTUnwrap(menu.item(withTitle: "显示调试信息"))
        menu.performActionForItem(at: menu.index(of: item))
        XCTAssertTrue(hud.isHidden)
        XCTAssertEqual(item.state, .off)
        try session.service.save(settings)
        XCTAssertFalse(hud.isHidden)
        session.pauseForLock()
        XCTAssertNil(display.window)
        XCTAssertTrue(display.debugText.isEmpty)
        try session.resumeAfterLock()
        XCTAssertTrue(display.debugText.contains("等待投屏"))
        settings.showStandby = false
        try session.service.save(settings)
        XCTAssertNil(display.window)
        XCTAssertTrue(display.debugText.isEmpty)
    }

    func testDirectStartsWithSavedSoundAndDoesNotInheritPreviousTemporaryMute() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = MacReceivingSession(directory: root, display: ReceiverWindow(present: false))
        defer { session.stop() }
        try session.start(host: "127.0.0.1", port: 0)
        var config = session.service.settings
        config.volume = 73
        try session.service.save(config)
        session.playback.muted = true
        session.playback.volume = 0
        session.service.onResume?()
        XCTAssertTrue(session.controls.muted)
        XCTAssertEqual(session.controls.volume, 0)
        session.service.onStart?()
        XCTAssertFalse(session.controls.muted)
        XCTAssertEqual(session.controls.volume, 0.73)
        config.muted = true
        try session.service.save(config)
        session.playback.muted = false
        session.service.onStart?()
        XCTAssertTrue(session.controls.muted)
    }

    func testVideoDebugMenuPersistsAndFollowsSettingsWithoutResettingSound() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let display = ReceiverWindow(present: false)
        let session = MacReceivingSession(directory: root, display: display)
        defer { session.stop() }
        try session.start(host: "127.0.0.1", port: 0)
        session.service.onStart?()
        display.show(player: nil, fullscreen: false)
        let window = try XCTUnwrap(display.window)
        let view = try XCTUnwrap(window.contentView)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        func debugItem() throws -> NSMenuItem {
            try XCTUnwrap(view.menu(for: event)?.item(withTitle: "显示调试信息"))
        }
        session.playback.muted = true
        session.playback.volume = 0.37
        for enabled in [true, false] {
            let item = try debugItem()
            XCTAssertEqual(item.state, enabled ? .off : .on)
            let menu = try XCTUnwrap(item.menu)
            menu.performActionForItem(at: menu.index(of: item))
            XCTAssertEqual(session.service.settings.debug, enabled)
            XCTAssertEqual(MacReceiver(directory: root).settings.debug, enabled)
            XCTAssertEqual(try debugItem().state, enabled ? .on : .off)
            XCTAssertEqual(!display.debugText.isEmpty, enabled)
            XCTAssertTrue(window.contentView === view)
            XCTAssertTrue(session.controls.muted)
            XCTAssertEqual(session.controls.volume, 0.37)
        }
        var web = session.service.settings
        web.debug = true
        try session.service.save(web)
        XCTAssertEqual(try debugItem().state, .on)
    }

    func testLiveDisplayPreferencesAndBothWaysToEndCastKeepPiP() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root, withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let file = root.appendingPathComponent("background.png")
        try png(width:160,height:90).write(to:file)
        let display = ReceiverWindow(present:false)
        let session = MacReceivingSession(directory:root,display:display)
        defer { session.stop() }
        session.wallpaper = file
        var config = session.service.settings
        config.showStandby = true
        config.preferredDisplayMode = .window
        try session.service.save(config)
        XCTAssertNil(display.window)
        try session.start(host:"127.0.0.1",port:0)
        let surface = try XCTUnwrap(display.window)
        for _ in 0..<50 where display.currentWallpaper == nil { try await Task.sleep(for:.milliseconds(20)) }
        var image: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil,320,180,kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,&image),kCVReturnSuccess)
        let frame = try XCTUnwrap(image)
        func checked(_ title:String) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with:.rightMouseDown, location:.zero, modifierFlags:[],
                timestamp:0, windowNumber:surface.windowNumber, context:nil, eventNumber:1, clickCount:1, pressure:1))
            return try XCTUnwrap(surface.contentView?.menu(for:event)?.item(withTitle:title)).state == .on
        }
        XCTAssertTrue(try checked("窗口"))
        for local in [false,true] {
            session.service.onStart?()
            session.playback.onFrame?(frame)
            if local { XCTAssertTrue(try checked("画中画"), "Reconnecting must retain PiP") }
            let video = try XCTUnwrap(surface.contentView)
            config.preferredDisplayMode = .pip
            config.alwaysOnTop = true
            config.debug = true
            try session.service.save(config)
            XCTAssertTrue(try checked("画中画"))
            XCTAssertEqual(surface.level,.floating)
            XCTAssertFalse(surface.styleMask.contains(.titled))
            XCTAssertFalse(display.debugText.isEmpty)
            config.preferredDisplayMode = .window
            try session.service.save(config)
            XCTAssertTrue(try checked("窗口"))
            XCTAssertTrue(surface.contentView === video)
            display.pictureInPicture = true
            display.alwaysOnTop = false
            let miniFrame = surface.frame
            if local { surface.performClose(nil) } else { session.service.onClear?() }
            XCTAssertTrue(surface === display.window)
            XCTAssertTrue(try checked("画中画"))
            XCTAssertFalse(surface.styleMask.contains(.titled))
            XCTAssertEqual(surface.frame, miniFrame)
            XCTAssertEqual(surface.level,.floating)
            XCTAssertEqual(display.currentWallpaper,file)
            XCTAssertTrue(display.debugText.contains("等待投屏"))
            XCTAssertFalse(display.debugText.contains("QuickScreen Direct"))
        }
        config.showStandby = false
        config.preferredDisplayMode = .pip
        try session.service.save(config)
        XCTAssertTrue(session.enabled)
        XCTAssertNil(display.window)
        session.service.onStart?()
        session.playback.onFrame?(frame)
        XCTAssertTrue(display.pictureInPicture)
        XCTAssertNotNil(display.window)
        session.service.onClear?()
        XCTAssertNil(display.window)
        XCTAssertTrue(session.enabled)
    }
}

extension ReceiverWindowTests {
    func testGuideFallbackWaitsForInvalidPosterAndHonorsMeetingTemplate() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at:file) }
        let output = ReceiverWindow(present:false)
        defer { output.hide() }
        func standby() throws -> CALayer {
            output.standby(name:"Room",code:"",host:"",fullscreen:false,wallpaper:file)
            let view = try XCTUnwrap(output.window?.contentView)
            view.layoutSubtreeIfNeeded()
            return try XCTUnwrap(view.layer?.sublayers?.first { $0.name == "CastGuideCard" })
        }
        try png(width:96,height:54).write(to:file)
        _ = try standby()
        for _ in 0..<50 where output.currentWallpaper == nil { try await Task.sleep(for:.milliseconds(20)) }
        output.show(player:nil,fullscreen:false)
        output.standbyTemplate = "meeting"
        XCTAssertFalse(try standby().isHidden)
        output.show(player:nil,fullscreen:false)
        output.standbyTemplate = "classic"
        try Data("damaged".utf8).write(to:file, options:.atomic)
        let guide = try standby()
        XCTAssertTrue(guide.isHidden)
        for _ in 0..<50 where guide.isHidden { try await Task.sleep(for:.milliseconds(20)) }
        XCTAssertFalse(guide.isHidden)
        XCTAssertNil(output.currentWallpaper)
        output.standbyGuide = false
        XCTAssertTrue(guide.isHidden)
    }
}
