import XCTest
import SwiftUI
import QuickScreenKit
import QuickScreenSystem
@testable import QuickScreenApp

@MainActor final class DesktopReceiverTests: XCTestCase {
    func testActivationRechecksScreenPermissionWithoutRequestingAccess() async {
        let app = AppContainer()
        let delegate = QuickScreenAppDelegate()
        delegate.container = app
        let current = SystemPermissionHelper.hasScreenCaptureAccess()
        app.hasScreenRecordingPermission = !current
        delegate.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        XCTAssertEqual(app.hasScreenRecordingPermission, current)
    }

    func testPhysicalResolutionAnd4KCompatibilityOptionInMenuAndMainWindow() async throws {
        let app = AppContainer()
        var device = DiscoveredDevice(id:"mini", roomName:"Screen", host:"localhost", displayPixels:"5120x2880@60",
            maxResolution:"5120x2880@60", codecCapabilities:"h265:8192x4320@60,h264:3840x2160@60")
        for (hint, badge) in [("5120x2880@60","5K"), ("6016x3384@60","6K")] {
            device.displayPixels = hint
            let target = try XCTUnwrap(device.displayHint)
            XCTAssertEqual(device.screenSpec.tierBadge, badge)
            for compact in [true,false] {
                let controls = DesktopFitControls(controller:app.castController, device:device, target:target,compact:compact)
                let native = try XCTUnwrap(controls.resolutions.first)
                await controls.select(native)
                XCTAssertEqual(controls.activeFit?.width, target.width)
                XCTAssertTrue(controls.resolutions.contains { $0.title.contains(badge + " HiDPI") })
                let uhd = try XCTUnwrap(controls.resolutions.first { $0.shortEdge == 2160 })
                await controls.select(uhd)
                XCTAssertEqual(controls.activeFit?.width, 3840)
                XCTAssertEqual(controls.selection, uhd.id)
            }
        }
    }

    func testMatchedResolutionMenuIncludesBothHiDPIModesAndNative() async throws {
        let app = AppContainer()
        let device = DiscoveredDevice(id: "mini", roomName: "Screen", host: "localhost", displayPixels: "5120x2880@60")
        let target = try XCTUnwrap(device.displayHint)
        for compact in [false, true] {
            let controls = DesktopFitControls(controller: app.castController, device: device, target: target,
                                             compact: compact)
            let width: CGFloat = compact ? 302 : 390
            let host = NSHostingView(rootView: controls.frame(width: width).background(Color(nsColor: .windowBackgroundColor)))
            XCTAssertEqual(host.fittingSize.width, width, accuracy: 1)
            XCTAssertGreaterThan(host.fittingSize.height, 20)
            if let path = ProcessInfo.processInfo.environment["QS_DESKTOP_FIT_PREVIEW"] {
                host.frame.size = host.fittingSize
                host.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: path + (compact ? "-menu.png" : "-main.png")))
            }
            let labels = controls.resolutions.map(\.title)
            XCTAssertTrue(labels.contains { $0.contains("HiDPI") && $0.contains("1920×1080") }, "\(labels)")
            XCTAssertTrue(labels.contains { $0.contains("HiDPI") && $0.contains("2560×1440") })
            XCTAssertTrue(labels.contains { $0.contains("原生") && $0.contains("3840×2160") })
            XCTAssertTrue(labels.contains { $0.contains("低延迟") })
            XCTAssertTrue(labels.contains { $0.contains("均衡") })
            XCTAssertFalse(labels.contains { $0.contains(",") })
            let retina = try XCTUnwrap(controls.resolutions.first { $0.title.contains("HiDPI") && $0.scale == 200 })
            await controls.select(retina)
            XCTAssertEqual(app.castController.desktopScale, 200)
            XCTAssertEqual(controls.activeFit?.logicalWidth, 1920)
            XCTAssertEqual(controls.selection, retina.id)
            let balanced = try XCTUnwrap(controls.resolutions.first { $0.shortEdge == 1440 })
            await controls.select(balanced)
            XCTAssertEqual(app.castController.desktopFit(for: device)?.height, 1440)
            XCTAssertEqual(app.castController.desktopScale, 200)
            await controls.select(retina)
            XCTAssertEqual(app.castController.desktopFit(for: device)?.height, 2160)
        }
    }

    func testHiDPIMenuFollowsUltrawidePortraitAndDecoderLimit() throws {
        let app = AppContainer()
        for (hint, cap, expected) in [("5120x2160@60", "3840x2160@60", "1920×810"),
                                      ("2160x3840@60", "3840x2160@60", "1080×1920"),
                                      ("5120x2880@60", "1920x1080@60", "960×540")] {
            let screen = DiscoveredDevice(id: "screen", roomName: "Screen", host: "localhost",
                                          displayPixels: hint, maxResolution: cap)
            let controls = DesktopFitControls(controller: app.castController, device: screen,
                                             target: try XCTUnwrap(screen.displayHint), compact: false)
            let retina = try XCTUnwrap(controls.resolutions.first { $0.scale == 200 })
            XCTAssertTrue(retina.title.contains(expected))
            if cap == "1920x1080@60" {
                XCTAssertFalse(controls.resolutions.contains { $0.title.contains("4K") || $0.shortEdge == 1440 })
            }
        }
    }

    func testDirectAudioQualityPickerFitsMenuAndExplainsEquivalentRate() {
        _ = NSApplication.shared
        var heights: [DirectAudioQuality: CGFloat] = [:]
        for quality in DirectAudioQuality.allCases {
            let host = NSHostingView(rootView: DirectAudioQualityPicker(selection: .constant(quality)).frame(width: 302))
            let size = host.fittingSize
            XCTAssertEqual(size.width, 302, accuracy: 1)
            XCTAssertGreaterThan(size.height, 10)
            heights[quality] = size.height
        }
        XCTAssertGreaterThan(heights[.khz32] ?? 0, heights[.khz24] ?? 0)
        XCTAssertEqual(heights[.khz16], heights[.khz48])
    }

    func testDeviceCardShowsDifferentMacNameSuffixesAtSidebarWidth() throws {
        func render(_ name: String, pin: Bool) throws -> Data {
            let device = DiscoveredDevice(id: "demo", roomName: name, organizationName: "QuickScreen",
                                          host: "192.168.8.57", requiresPin: pin)
            let row = DeviceCardRow(device: device, isSelected: true, isFavorite: false,
                                    isActiveTarget: false, onSelect: {}, onToggleFavorite: {})
            let renderer = ImageRenderer(content: row.frame(width: 312))
            renderer.scale = 2
            let bitmap = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            if let path = ProcessInfo.processInfo.environment["QS_CARD_PREVIEW"], name == "QuickScreen MacMini" {
                try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            }
            return data
        }
        for pin in [false, true] {
            XCTAssertNotEqual(try render("QuickScreen MacMini", pin: pin), try render("QuickScreen MacMina", pin: pin))
        }
    }

    func testMuteCheckboxTracksPlaybackWithoutReopeningControls() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = MacReceivingSession(directory: folder)
        defer { session.stop() }
        // Read what the toggle actually renders, not just its binding's current getter.
        struct Probe: ToggleStyle {
            let read: (Binding<Bool>, Bool) -> Void
            func makeBody(configuration: Configuration) -> some View {
                let _ = self.read(configuration.$isOn, configuration.isOn)
                Text(configuration.isOn ? "on" : "off")
            }
        }
        var binding: Binding<Bool>?
        var checked: Bool?
        let host = NSHostingView(rootView: ReceiverMediaControls(session: session)
            .toggleStyle(Probe { binding = $0; checked = $1 }))
        host.frame = NSRect(x: 0, y: 0, width: 540, height: 64)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -50000, y: -50000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(checked, false)
        try XCTUnwrap(binding).wrappedValue = true
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(session.player.player.isMuted)
        XCTAssertTrue(session.playback.muted)
        XCTAssertEqual(checked, true)
        try XCTUnwrap(binding).wrappedValue = false
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(session.player.player.isMuted)
        XCTAssertFalse(session.playback.muted)
        XCTAssertEqual(checked, false)
        session.playback.muted = true
        try await Task.sleep(for: .milliseconds(100))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(checked, true)
    }

    func testReselectingSavedModeEndsTemporaryPresentation() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = DesktopReceiver(directory: folder)
        defer { app.session.stop() }
        app.showStandby = true
        try app.session.start(host: "127.0.0.1", port: 0)
        let display = app.session.display
        let window = try XCTUnwrap(display.window)
        let normal = window.frame
        display.pictureInPicture = true
        XCTAssertFalse(window.styleMask.contains(.titled))
        let view = DesktopReceiverView(receiver: app)
        XCTAssertEqual(view.$receiver.preferredDisplayMode.wrappedValue, .pip)
        XCTAssertEqual(app.session.service.settings.preferredDisplayMode, .window)
        view.$receiver.preferredDisplayMode.wrappedValue = .window
        XCTAssertFalse(display.pictureInPicture)
        XCTAssertEqual(window.frame, normal)
        XCTAssertTrue(window.styleMask.contains(.titled))
    }

    func testMainWindowCloseHandlerLeavesReceiverDelegateIntact() async throws {
        let display = ReceiverWindow(present: false)
        defer { display.hide() }
        display.standby(name: "Test", code: "", host: "", fullscreen: false, wallpaper: nil)
        let standby = try XCTUnwrap(display.window)
        let main = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        main.identifier = NSUserInterfaceItemIdentifier("main")
        main.title = standby.title
        let delegate = QuickScreenAppDelegate()
        delegate.attachCloseInterceptionToMainWindow()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertTrue(main.delegate === delegate)
        XCTAssertTrue(standby.delegate === display)
    }

    private func pumpWindowEvents() -> Task<Void, Never> {
        // XCTest does not run NSApplication.run(). Pump the events used by
        // AppKit to complete the native Space transition.
        Task { @MainActor in
            while !Task.isCancelled {
                while let event = NSApp.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    func testReturnToSettingsAfterStandbyEnteredItsOwnSpace() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QS_RECEIVER_SPACE_INTERACTIVE"] == "1")
        let pump = pumpWindowEvents()
        defer { pump.cancel() }
        for target in [MacReceiver.DisplayMode.window, .pip] {
            try await switchStandbyFromAnotherSpace(to: target)
        }
    }

    private func switchStandbyFromAnotherSpace(to target: MacReceiver.DisplayMode) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = DesktopReceiver(directory: folder)
        defer { app.session.stop() }
        let view = DesktopReceiverView(receiver: app)
        view.$receiver.alwaysOnTop.wrappedValue = true
        view.$receiver.showStandby.wrappedValue = true
        app.debug = true
        let controls = NSWindow(contentRect: .init(x: 200, y: 200, width: 780, height: 605),
                                styleMask: [.titled, .closable], backing: .buffered, defer: false)
        controls.identifier = NSUserInterfaceItemIdentifier("main")
        controls.title = "QuickScreen"
        controls.contentView = NSHostingView(rootView: view)
        controls.makeKeyAndOrderFront(nil)
        defer { controls.orderOut(nil) }
        app.preferredDisplayMode = .fullscreen
        try app.session.start(host: "127.0.0.1", port: 0)
        let window = try XCTUnwrap(app.session.display.window)
        let delegate = QuickScreenAppDelegate()
        delegate.attachCloseInterceptionToMainWindow()
        defer { withExtendedLifetime(delegate) {} }
        let standby = try XCTUnwrap(window.contentView)
        try await Task.sleep(for: .milliseconds(1300))
        XCTAssertTrue(window.styleMask.contains(.fullScreen))
        XCTAssertTrue(window.delegate === app.session.display)
        controls.collectionBehavior = [.fullScreenPrimary]
        controls.toggleFullScreen(nil)
        try await Task.sleep(for: .milliseconds(1050))
        XCTAssertTrue(controls.isOnActiveSpace)
        XCTAssertFalse(window.isOnActiveSpace)
        func segments(_ node: NSView) -> NSSegmentedControl? {
            if let control = node as? NSSegmentedControl, control.segmentCount == 3 { return control }
            for child in node.subviews {
                if let control = segments(child) { return control }
            }
            return nil
        }
        let picker = try XCTUnwrap(segments(try XCTUnwrap(controls.contentView)))
        XCTAssertEqual(picker.selectedSegment, 1)
        picker.selectedSegment = target == .window ? 0 : 2
        XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
        try await Task.sleep(for: .milliseconds(1600))
        XCTAssertEqual(app.preferredDisplayMode, target)
        XCTAssertFalse(window.styleMask.contains(.fullScreen))
        XCTAssertTrue(window.isVisible && window.contentView === standby)
        XCTAssertEqual(window.styleMask.contains(.titled), target == .window)
        XCTAssertEqual(window.frame.width, target == .pip ? 400 : 960, accuracy: 1)
        if target == .pip { XCTAssertEqual(window.frame.height, 225, accuracy: 1) }
        XCTAssertEqual(window.level, .floating)
        controls.toggleFullScreen(nil)
        try await Task.sleep(for: .milliseconds(950))
        if target == .window {
            window.toggleFullScreen(nil)
            try await Task.sleep(for: .milliseconds(1100))
            XCTAssertTrue(window.styleMask.contains(.fullScreen))
            XCTAssertEqual(picker.selectedSegment, 1)
            picker.selectedSegment = 0
            XCTAssertTrue(picker.sendAction(picker.action, to: picker.target))
            try await Task.sleep(for: .milliseconds(1100))
            XCTAssertFalse(window.styleMask.contains(.fullScreen))
            XCTAssertEqual(window.frame.width, 960, accuracy: 1)
        }
    }

    func testStandbyPickerRestoresRealWindowAndMiniFromSpace() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["QS_RECEIVER_SPACE_INTERACTIVE"] == "1")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = DesktopReceiver(directory: folder)
        defer { app.session.stop() }
        let view = DesktopReceiverView(receiver: app)
        view.$receiver.alwaysOnTop.wrappedValue = true
        view.$receiver.showStandby.wrappedValue = true
        let picker = view.$receiver.preferredDisplayMode
        picker.wrappedValue = .fullscreen
        try app.session.start(host: "127.0.0.1", port: 0)
        let window = try XCTUnwrap(app.session.display.window)
        let pump = pumpWindowEvents()
        defer { pump.cancel() }
        let standby = try XCTUnwrap(window.contentView)
        for target in [MacReceiver.DisplayMode.window, .pip] {
            if target == .pip { picker.wrappedValue = .fullscreen }
            // Change the preference *during* entry, as on a second display.
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertTrue(window.styleMask.contains(.fullScreen))
            let exited = expectation(forNotification: NSWindow.didExitFullScreenNotification, object: window)
            picker.wrappedValue = target
            await fulfillment(of: [exited], timeout: 4)
            XCTAssertEqual(picker.wrappedValue, target)
            XCTAssertTrue(window === app.session.display.window && window.contentView === standby)
            XCTAssertFalse(window.styleMask.contains(.fullScreen))
            XCTAssertEqual(window.styleMask.contains(.titled), target == .window)
            XCTAssertEqual(window.frame.width, target == .pip ? 400 : 960, accuracy: 1)
            XCTAssertEqual(window.level, .floating)
            try await Task.sleep(for: .milliseconds(120))
        }
        picker.wrappedValue = .window
        XCTAssertTrue(window.styleMask.contains(.titled))
        XCTAssertEqual(window.frame.width, 960, accuracy: 1)

        app.session.stop()
        picker.wrappedValue = .pip
        let relaunched = DesktopReceiver(directory: folder)
        defer { relaunched.session.stop() }
        try relaunched.session.start(host: "127.0.0.1", port: 0)
        let mini = try XCTUnwrap(relaunched.session.display.window)
        XCTAssertFalse(mini.styleMask.contains(.fullScreen))
        XCTAssertFalse(mini.styleMask.contains(.titled))
        XCTAssertEqual(mini.frame.size, NSSize(width: 400, height: 225))
    }

    func testReceiverQuickPanelExpandsInlineWithoutStartingService() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let receiver = DesktopReceiver(directory: folder)
        defer { receiver.session.stop() }
        var didOpen = false
        let host = NSHostingView(rootView: ReceiverQuickPanel(receiver: receiver) { didOpen = true }
            .frame(width: 302).background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -50000, y: -50000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func layout() async throws -> CGFloat {
            try await Task.sleep(for: .milliseconds(150))
            window.setContentSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.bounds.width, 302, accuracy: 1)
            if let path = ProcessInfo.processInfo.environment["QS_PANEL_PREVIEW"] {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try png.write(to: URL(fileURLWithPath: path + "-\(receiver.enabled ? "on" : "off")-\(Int(host.bounds.height)).png"))
            }
            return host.bounds.height
        }
        let collapsed = try await layout()
        XCTAssertLessThan(collapsed, 52)
        func click(x: CGFloat, fromTop: CGFloat) throws {
            let point = NSPoint(x: x, y: host.bounds.height - fromTop)
            for type: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                window.sendEvent(event)
            }
        }
        try click(x: 58, fromTop: collapsed / 2)
        let expanded = try await layout()
        XCTAssertGreaterThan(expanded, collapsed + 70)
        XCTAssertLessThan(expanded, 185)
        // The right third of the mode selector should be clickable to its trailing edge.
        try click(x: 260, fromTop: 57)
        _ = try await layout()
        XCTAssertEqual(receiver.preferredDisplayMode, .pip)
        try click(x: 148, fromTop: 57)
        XCTAssertEqual(receiver.preferredDisplayMode, .fullscreen)
        try click(x: 50, fromTop: 57)
        XCTAssertEqual(receiver.preferredDisplayMode, .window)
        try click(x: 54, fromTop: 94)
        try click(x: 253, fromTop: 94)
        _ = try await layout()
        XCTAssertTrue(receiver.showStandby)
        XCTAssertTrue(receiver.alwaysOnTop)
        XCTAssertFalse(didOpen)
        try click(x: 44, fromTop: expanded - 17)
        XCTAssertTrue(didOpen)
        XCTAssertFalse(receiver.requested)
        receiver.showStandby = false
        try receiver.session.start(host: "127.0.0.1", port: 0)
        window.appearance = NSAppearance(named: .darkAqua)
        let running = try await layout()
        XCTAssertEqual(running, expanded, accuracy: 1)
        try click(x: 58, fromTop: collapsed / 2)
        let restored = try await layout()
        XCTAssertEqual(restored, collapsed, accuracy: 1)
        XCTAssertTrue(receiver.enabled)
    }

    func testReceiverQuickPanelShowsAllControlsEvenWithAShortInitialHeight() {
        _ = NSApplication.shared
        func height(for senderHeight: CGFloat) -> CGFloat {
            let host = NSHostingController(rootView: MenuBarSections {
                Color.clear.frame(height: 175)
                Color.clear.frame(height: senderHeight)
                Divider()
                Color.clear.frame(height: 20)
            })
            // A short initial proposal from MenuBarExtra must not turn the sender into a viewport.
            let size = host.sizeThatFits(in: CGSize(width: 330, height: 250))
            XCTAssertEqual(size.width, 330, accuracy: 1)
            XCTAssertGreaterThanOrEqual(size.height, 175 + senderHeight + 20)
            return size.height
        }
        let short = height(for: 220)
        XCTAssertEqual(height(for: 540) - short, 320, accuracy: 1)
    }

    func testClosingStandbyUnchecksMainAndMenuWithoutStoppingReception() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let receiver = DesktopReceiver(directory: folder)
        defer { receiver.session.stop() }
        let main = DesktopReceiverView(receiver: receiver)
        let panel = ReceiverQuickPanel(receiver: receiver, openSettings: {})
        main.$receiver.showStandby.wrappedValue = true
        receiver.alwaysOnTop = true
        try receiver.session.start(host: "127.0.0.1", port: 0)
        let endpoint = try XCTUnwrap(receiver.session.service.endpoint)
        for mode in [MacReceiver.DisplayMode.window, .pip] {
            receiver.preferredDisplayMode = mode
            let window = try XCTUnwrap(receiver.session.display.window)
            XCTAssertTrue(panel.$receiver.showStandby.wrappedValue)
            window.performClose(nil)
            XCTAssertNil(receiver.session.display.window)
            XCTAssertFalse(main.$receiver.showStandby.wrappedValue)
            XCTAssertFalse(panel.$receiver.showStandby.wrappedValue)
            XCTAssertTrue(panel.$receiver.requested.wrappedValue)
            XCTAssertEqual(receiver.session.service.endpoint?.port, endpoint.port)
            let saved = DesktopReceiver(directory: folder)
            XCTAssertFalse(saved.showStandby)
            XCTAssertEqual(saved.preferredDisplayMode, mode)
            XCTAssertTrue(saved.alwaysOnTop)
            receiver.refresh()
            XCTAssertNil(receiver.session.display.window)
            let toggle = mode == .window ? panel.$receiver.showStandby : main.$receiver.showStandby
            toggle.wrappedValue = true
            XCTAssertTrue(panel.$receiver.showStandby.wrappedValue)
            XCTAssertNotNil(receiver.session.display.window)
            XCTAssertTrue(main.$receiver.showStandby.wrappedValue)
        }
        receiver.session.pauseForLock()
        XCTAssertNil(receiver.session.display.window)
        XCTAssertTrue(panel.$receiver.showStandby.wrappedValue)
    }

    func testClosingStandbyWithUnwritableSettingsStillHidesUntilReenabled() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let receiver = DesktopReceiver(directory: folder)
        defer { receiver.session.stop() }
        receiver.showStandby = true
        try receiver.session.start(host: "127.0.0.1", port: 0)
        let file = folder.appendingPathComponent("settings.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try XCTUnwrap(receiver.session.display.window).performClose(nil)
        receiver.refresh()
        XCTAssertTrue(receiver.enabled)
        XCTAssertFalse(receiver.showStandby)
        XCTAssertNil(receiver.session.display.window)
        XCTAssertNotNil(receiver.errorMessage)
        try FileManager.default.removeItem(at: file)
        receiver.showStandby = true
        XCTAssertNotNil(receiver.session.display.window)
        XCTAssertNil(receiver.errorMessage)
    }

    func testReceiverQuickPanelSharesDisplaySettingsAndServiceState() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let receiver = DesktopReceiver(directory: folder)
        defer { receiver.session.stop() }
        let main = DesktopReceiverView(receiver: receiver)
        let panel = ReceiverQuickPanel(receiver: receiver, openSettings: {})
        XCTAssertFalse(panel.$receiver.requested.wrappedValue)
        panel.$receiver.showStandby.wrappedValue = true
        panel.$receiver.alwaysOnTop.wrappedValue = true
        for mode in MacReceiver.DisplayMode.allCases {
            panel.$receiver.preferredDisplayMode.wrappedValue = mode
            XCTAssertEqual(main.$receiver.preferredDisplayMode.wrappedValue, mode)
        }
        XCTAssertTrue(main.$receiver.showStandby.wrappedValue)
        XCTAssertTrue(main.$receiver.alwaysOnTop.wrappedValue)
        XCTAssertFalse(receiver.requested)
        XCTAssertNil(receiver.session.display.window)
        main.$receiver.showStandby.wrappedValue = false
        main.$receiver.alwaysOnTop.wrappedValue = false
        main.$receiver.preferredDisplayMode.wrappedValue = .window
        XCTAssertFalse(panel.$receiver.showStandby.wrappedValue)
        XCTAssertFalse(panel.$receiver.alwaysOnTop.wrappedValue)
        XCTAssertEqual(panel.$receiver.preferredDisplayMode.wrappedValue, .window)
        try receiver.session.start(host: "127.0.0.1", port: 0)
        XCTAssertTrue(panel.$receiver.requested.wrappedValue)
        panel.$receiver.requested.wrappedValue = true
        XCTAssertTrue(receiver.enabled)
        panel.$receiver.requested.wrappedValue = false
        XCTAssertFalse(main.$receiver.requested.wrappedValue)
        XCTAssertFalse(DesktopReceiver(directory: folder).requested)
    }

    func testDisplayPreview() async throws {
        guard let path = ProcessInfo.processInfo.environment["QS_DESKTOP_PREVIEW"], !path.isEmpty else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = DesktopReceiver(directory: folder)
        defer { app.session.stop() }
        app.showStandby = true
        app.preferredDisplayMode = .fullscreen
        app.debug = true
        let host = NSHostingView(rootView: DesktopReceiverView(receiver: app)
            .frame(width: 780, height: 605)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.frame = NSRect(x: 0, y: 0, width: 780, height: 605)
        host.layoutSubtreeIfNeeded()
        XCTAssertNil(host.window)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    func testDisplayControlsFitNarrowAndDesktopWidthsWithoutPresentingAWindow() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = DesktopReceiver(directory: folder)
        let host = NSHostingController(rootView: DesktopReceiverView(receiver: app))
        for width: CGFloat in [320, 360, 620, 780] {
            let size = host.sizeThatFits(in: CGSize(width: width, height: 580))
            XCTAssertGreaterThan(size.width, 0)
            XCTAssertLessThanOrEqual(size.width, width)
            XCTAssertGreaterThan(size.height, 0)
        }
        XCTAssertNil(host.view.window)
        XCTAssertFalse(app.requested)
    }

    func testDisplayAddressUsesLiteralPortForBothCopyAndDisplay() async throws {
        var endpoint = DiscoveredDevice(id: "test", roomName: "Test", host: "192.0.2.2", port: 9870)
        XCTAssertEqual(DesktopReceiver.address(endpoint), "192.0.2.2:9870")
        endpoint.port = 65535
        XCTAssertEqual(DesktopReceiver.address(endpoint), "192.0.2.2:65535")
    }

    func testDisplayControlsPersistWhileDisabledAndUseCurrentWebSettings() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = DesktopReceiver(directory: folder)
        XCTAssertFalse(app.showStandby)
        XCTAssertEqual(app.preferredDisplayMode, .window)
        app.showStandby = true
        XCTAssertTrue(app.session.service.settings.showStandby)
        app.preferredDisplayMode = .fullscreen
        XCTAssertTrue(app.showStandby)
        app.showStandby = false
        XCTAssertEqual(app.preferredDisplayMode, .fullscreen)

        // A Web save between two UI interactions must survive the next toggle.
        var web = app.session.service.settings
        web.preferredDisplayMode = .pip
        web.companyName = "Test"
        web.pin = "1453"
        web.wifiPassword = "test"
        try app.session.service.save(web)
        XCTAssertEqual(app.preferredDisplayMode, .pip)
        app.alwaysOnTop = true
        app.debug = true
        XCTAssertFalse(app.session.service.settings.diagnostics)
        XCTAssertNil(app.errorMessage)
        XCTAssertFalse(app.requested)
        XCTAssertNil(app.session.display.window)

        let restored = DesktopReceiver(directory: folder)
        web.alwaysOnTop = true
        web.debug = true
        XCTAssertEqual(restored.session.service.settings, web)
        XCTAssertFalse(restored.requested)
        XCTAssertTrue(restored.debug)
        XCTAssertTrue(restored.alwaysOnTop)
        restored.preferredDisplayMode = .window
        XCTAssertFalse(restored.showStandby)
        XCTAssertEqual(restored.session.service.settings.preferredDisplayMode, .window)
    }

    func testDisplayBindingsProtectCorruptConfigurationAndRecoverAfterRepair() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("settings.json")
        let invalid = Data("{".utf8)
        try invalid.write(to: file)
        let app = DesktopReceiver(directory: folder)
        let view = DesktopReceiverView(receiver: app)
        XCTAssertTrue(app.session.service.configurationInvalid)
        view.$receiver.showStandby.wrappedValue = true
        view.$receiver.preferredDisplayMode.wrappedValue = .pip
        view.$receiver.debug.wrappedValue = true
        view.$receiver.alwaysOnTop.wrappedValue = true
        XCTAssertEqual(try Data(contentsOf: file), invalid)
        XCTAssertNotNil(app.errorMessage)
        XCTAssertFalse(app.requested)
        try app.session.service.save(MacReceiver.Settings())
        view.$receiver.debug.wrappedValue = true
        XCTAssertTrue(app.session.service.settings.debug)
        XCTAssertNil(app.errorMessage)
    }

    func testDisplayBindingReflectsPersistedValueAfterSaveError() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = DesktopReceiver(directory: folder)
        let view = DesktopReceiverView(receiver: app)
        try Data("blocked".utf8).write(to: folder)
        view.$receiver.showStandby.wrappedValue = true
        XCTAssertFalse(view.$receiver.showStandby.wrappedValue)
        XCTAssertNotNil(app.errorMessage)
        try FileManager.default.removeItem(at: folder)
        view.$receiver.showStandby.wrappedValue = true
        XCTAssertTrue(view.$receiver.showStandby.wrappedValue)
        XCTAssertNil(app.errorMessage)
        XCTAssertFalse(app.requested)
    }

    func testStartupIsPrivateAndShutdownCancelsDelayedWake() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = DesktopReceiver(directory: folder)
        XCTAssertFalse(app.enabled)
        XCTAssertFalse(app.needsShutdown)
        try app.session.start(host: "127.0.0.1", port: 0)
        XCTAssertTrue(app.enabled)
        app.sleep()
        XCTAssertFalse(app.enabled)
        app.wake()
        XCTAssertTrue(app.enabled)
        let accepted = await app.prepareToSend()
        XCTAssertTrue(accepted)
        XCTAssertTrue(app.session.service.sending)
        app.sleep()
        await app.shutdown()
        app.wake()
        XCTAssertFalse(app.enabled)
        XCTAssertFalse(app.needsShutdown)
        XCTAssertFalse(DesktopReceiver(directory: folder).enabled)
    }
}
